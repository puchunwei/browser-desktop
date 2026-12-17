#!/bin/bash
set -euo pipefail

session_file=/run/browser-desktop/session
browser_pid_file=/run/browser-desktop/browser.pid
browser_executable=/usr/bin/google-chrome-stable
# publish-session runs inside the xrdp session, which does not inherit the container
# environment; every value used there must have a default or come from the session.
export DESKTOP_USER="${DESKTOP_USER:-browser}"
# Remember whether the deployer chose a password file before applying the default.
password_file_set="${RDP_PASSWORD_FILE:+1}"
export RDP_PASSWORD_FILE="${RDP_PASSWORD_FILE:-${RDP_STATE_DIR:-/data/rdp}/password}"
export WHISTLE_DATA_DIR="${WHISTLE_DATA_DIR:-/data/whistle}"
export WHISTLE_BIND_ADDRESS="${WHISTLE_BIND_ADDRESS:-127.0.0.1}"
export WHISTLE_PORT="${WHISTLE_PORT:-8899}"

fail() { echo "browser-desktop: $*" >&2; exit 1; }
warn() { echo "browser-desktop: WARNING: $*" >&2; }
# Wildcard listeners are probed through loopback.
probe_host() { if [[ "$1" == 0.0.0.0 ]]; then echo 127.0.0.1; else echo "$1"; fi; }

cdp_internal_port() {
    local bind="${CDP_BIND_ADDRESS:-127.0.0.1}" port="${CDP_PORT:-9222}"
    if [[ "$bind" == "127.0.0.1" ]]; then
        echo "$port"
    elif [[ "$port" == "9223" ]]; then
        echo 9224
    else
        echo 9223
    fi
}

drop_privs_exec() {
    local uid gid home
    uid="$(id -u "$DESKTOP_USER")"
    gid="$(id -g "$DESKTOP_USER")"
    home="$(getent passwd "$DESKTOP_USER" | cut -d: -f6)"
    exec /usr/bin/setpriv --reuid="$uid" --regid="$gid" --init-groups \
        /usr/bin/env "HOME=${home}" "USER=${DESKTOP_USER}" "LOGNAME=${DESKTOP_USER}" "$@"
}

clean_stale_chrome_locks() {
    if ! pgrep -u "$DESKTOP_USER" -x chrome >/dev/null 2>&1; then
        rm -f "$BROWSER_PROFILE_DIR/SingletonLock" "$BROWSER_PROFILE_DIR/SingletonCookie" "$BROWSER_PROFILE_DIR/SingletonSocket"
    fi
}

wait_for_browser_exit() {
    local max_tenths=$(( ${1:-18} * 10 )) i bpid comm
    for ((i = 0; i < max_tenths; i++)); do
        [[ -f "$browser_pid_file" && ! -L "$browser_pid_file" ]] || return 0
        bpid="$(tr -cd '0-9' < "$browser_pid_file" 2>/dev/null || true)"
        [[ -n "$bpid" ]] || return 0
        comm="$(cat "/proc/$bpid/comm" 2>/dev/null || true)"
        [[ "$comm" == chrome ]] || return 0
        sleep 0.1
    done
}

parse_session_file() {
    local file=$1 expected_user=${2:-$DESKTOP_USER}
    [[ -f "$file" && ! -L "$file" ]] || return 1
    local line disp="" xauth="" xauth_user
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        case "$line" in
            DISPLAY=*)
                [[ -z "$disp" ]] || return 1
                disp="${line#DISPLAY=}"
                ;;
            XAUTHORITY=*)
                [[ -z "$xauth" ]] || return 1
                xauth="${line#XAUTHORITY=}"
                ;;
            *)
                return 1
                ;;
        esac
    done < "$file"
    [[ "$disp" =~ ^:[0-9]+(\.[0-9]+)?$ ]] || return 1
    if [[ -n "$xauth" ]]; then
        [[ ! "$xauth" =~ [[:space:][:cntrl:]] ]] || return 1
        case "$xauth" in
            */../*|*/..|../*|..) return 1 ;;
        esac
        [[ "$xauth" =~ ^(/home/[a-z_][a-z0-9_-]{0,30}/|/run/browser-desktop/) ]] || return 1
        if [[ "$xauth" == /home/* ]]; then
            xauth_user="${xauth#/home/}"
            xauth_user="${xauth_user%%/*}"
            [[ "$xauth_user" == "$expected_user" ]] || return 1
        fi
        [[ ! -L "$xauth" ]] || return 1
    fi
    export DISPLAY="$disp" XAUTHORITY="$xauth"
}

# Succeeds when the session's screen accepts X clients; exports its DISPLAY/XAUTHORITY.
load_display() {
    parse_session_file "$session_file" "$DESKTOP_USER" || return 1
    xdpyinfo >/dev/null 2>&1
}

check_rdp_listening() {
    local port=${1:-${RDP_PORT:-3389}}
    shift || true
    if [[ $# -eq 0 ]]; then
        set -- /proc/net/tcp /proc/net/tcp6
    fi
    python3 -I - "$port" "$@" <<'PY'
import sys
target_hex = f'{int(sys.argv[1]):04X}'
for path in sys.argv[2:]:
    try:
        with open(path, 'r', encoding='utf-8') as f:
            next(f, None)
            for line in f:
                fields = line.split()
                if len(fields) >= 4 and fields[3] == '0A':
                    local = fields[1].rsplit(':', 1)
                    if len(local) == 2 and local[1].upper() == target_hex:
                        raise SystemExit(0)
    except OSError:
        pass
raise SystemExit(1)
PY
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
# Openbox invokes this only after both IBus and the window manager are ready.
# Publishing earlier lets Chrome miss its startup maximize request.
if [[ "${1:-}" == "publish-session" ]]; then
    umask 022
    xhost +SI:localuser:"$(id -un)" >/dev/null
    printf 'DISPLAY=%s\nXAUTHORITY=%s\n' "$DISPLAY" "${XAUTHORITY:-$HOME/.Xauthority}" > "$session_file.tmp"
    mv -f "$session_file.tmp" "$session_file"
    exit 0
fi

# The browser waits for the xrdp session, which may be recreated at any time.
if [[ "${1:-}" == "wait-display" ]]; then
    shift
    until load_display; do sleep 0.5; done
    exec "$@"
fi

# The density controller owns xsettingsd as the desktop user, never as root.
if [[ "${1:-}" == "display-scale" ]]; then
    drop_privs_exec /usr/local/bin/display-scale.py serve
fi

if [[ "${1:-}" == "memory-guard" ]]; then
    export CDP_INTERNAL_PORT="$(cdp_internal_port)"
    drop_privs_exec /usr/local/bin/memory-guard.py serve
fi

# Whistle runs unconfigured as the desktop user; its rules and certificates persist in WHISTLE_DATA_DIR.
if [[ "${1:-}" == "whistle" ]]; then
    if [[ "$(id -u)" -eq 0 ]]; then
        export PATH="/usr/local/bin:/usr/bin:/bin${PATH:+:$PATH}"
        drop_privs_exec /entrypoint.sh whistle
    fi
    export PATH="/usr/local/bin:/usr/bin:/bin${PATH:+:$PATH}"
    export WHISTLE_PATH="$WHISTLE_DATA_DIR"
    exec /usr/local/bin/node /usr/local/lib/node_modules/whistle/bin/whistle.js run \
        -H "$WHISTLE_BIND_ADDRESS" -p "$WHISTLE_PORT"
fi

if [[ "${1:-}" == "sesman" ]]; then
    /usr/sbin/xrdp-sesman --nodaemon &
    sesman_pid=$!
    stop_sesman() {
        trap '' TERM INT
        wait_for_browser_exit 18
        kill -TERM "$sesman_pid" 2>/dev/null || true
        wait "$sesman_pid" || true
        exit 0
    }
    trap stop_sesman TERM INT
    wait "$sesman_pid"
    exit $?
fi

# One persistent session for the configured desktop user.
if [[ "${1:-}" == "session" ]]; then
    stop_session=0
    session_sleep_pid=""
    on_session_stop() {
        stop_session=1
        [[ -z "$session_sleep_pid" ]] || kill "$session_sleep_pid" 2>/dev/null || true
    }
    trap on_session_stop TERM INT
    while [[ "$stop_session" == 0 ]]; do
        if ! load_display; then
            rm -f "$session_file"
            xrdp-sesrun -t Xorg -g "$SESSION_GEOMETRY" -F 3 "$DESKTOP_USER" 3<"$RDP_PASSWORD_FILE" \
                || echo "xrdp-sesrun failed, retrying" >&2
            for ((i=0; i<40 && stop_session == 0; i++)); do
                load_display && break
                sleep 0.5 &
                session_sleep_pid=$!
                wait "$session_sleep_pid" 2>/dev/null || true
                session_sleep_pid=""
            done
        fi
        [[ "$stop_session" == 0 ]] || break
        sleep 5 &
        session_sleep_pid=$!
        wait "$session_sleep_pid" 2>/dev/null || true
        session_sleep_pid=""
    done
    wait_for_browser_exit 18
    exit 0
fi

if [[ "${1:-}" == "cdp" ]]; then
    if [[ "${CDP_BIND_ADDRESS:-127.0.0.1}" == "127.0.0.1" ]]; then
        if [[ "$(id -u)" -eq 0 ]]; then
            drop_privs_exec /entrypoint.sh cdp
        fi
        cdp_sleep_pid=""
        cdp_stop=0
        on_cdp_stop() {
            cdp_stop=1
            [[ -z "$cdp_sleep_pid" ]] || kill "$cdp_sleep_pid" 2>/dev/null || true
        }
        trap on_cdp_stop TERM INT
        while [[ "$cdp_stop" == 0 ]]; do
            sleep 60 &
            cdp_sleep_pid=$!
            wait "$cdp_sleep_pid" 2>/dev/null || true
            cdp_sleep_pid=""
        done
        exit 0
    fi
    target_port="$(cdp_internal_port)"
    drop_privs_exec /usr/bin/socat \
        "TCP-LISTEN:${CDP_PORT},bind=${CDP_BIND_ADDRESS},fork,reuseaddr,max-children=64" \
        "TCP:127.0.0.1:${target_port}"
fi

if [[ "${1:-}" == "health" ]]; then
    curl --connect-timeout 2 --max-time 3 -fsS "http://$(probe_host "$CDP_BIND_ADDRESS"):${CDP_PORT}/json/version" >/dev/null
    load_display
    /usr/local/bin/display-scale.py status >/dev/null
    pgrep -x xrdp >/dev/null
    pgrep -x xrdp-sesman >/dev/null
    pgrep -u "$DESKTOP_USER" -x ibus-daemon >/dev/null
    pgrep -u "$DESKTOP_USER" -x xrdp-chansrv >/dev/null
    check_rdp_listening "$RDP_PORT"
    curl --connect-timeout 2 --max-time 3 -fsS "http://$(probe_host "$WHISTLE_BIND_ADDRESS"):${WHISTLE_PORT}/cgi-bin/init" >/dev/null
    exit 0
fi

# SIGTERM alone does not reliably flush Chrome's cookie database. Ask CDP
# to close the browser normally before Supervisor stops the session.
if [[ "${1:-}" == "browser" ]]; then
    shift
    if [[ "$(id -u)" -eq 0 ]]; then
        drop_privs_exec /entrypoint.sh browser "$@"
    fi
    trap 'exit 0' TERM INT
    # Chrome must see the initial XSettings owner before creating its UI.
    until /usr/local/bin/display-scale.py status >/dev/null; do
        sleep 0.5
    done
    clean_stale_chrome_locks
    chrome_dbus_sock=/run/browser-desktop/chrome-dbus.sock
    rm -f "$chrome_dbus_sock"
    dbus_pid=""
    if command -v dbus-daemon >/dev/null 2>&1; then
        /usr/bin/dbus-daemon --session --nopidfile --nofork --address="unix:path=${chrome_dbus_sock}" >/dev/null 2>&1 &
        dbus_pid=$!
        for ((i=0; i<20; i++)); do
            [[ -S "$chrome_dbus_sock" ]] && break
            sleep 0.05
        done
        if [[ -S "$chrome_dbus_sock" ]]; then
            export DBUS_SESSION_BUS_ADDRESS="unix:path=${chrome_dbus_sock}"
            export DBUS_SYSTEM_BUS_ADDRESS="unix:path=${chrome_dbus_sock}"
        else
            kill -TERM "$dbus_pid" 2>/dev/null || true
            wait "$dbus_pid" 2>/dev/null || true
            dbus_pid=""
        fi
    fi
    cleanup_chrome_dbus() {
        if [[ -n "${dbus_pid:-}" ]]; then
            kill -TERM "$dbus_pid" 2>/dev/null || true
            wait "$dbus_pid" 2>/dev/null || true
            dbus_pid=""
        fi
        rm -f "$chrome_dbus_sock"
    }
    internal_cdp_port="$(cdp_internal_port)"
    extra_args=("--remote-debugging-port=${internal_cdp_port}")
    if [[ "${BROWSER_DISK_CACHE_SIZE_MB:-512}" -gt 0 ]]; then
        extra_args+=("--disk-cache-size=$((BROWSER_DISK_CACHE_SIZE_MB * 1048576))")
    fi
    if [[ "${BROWSER_MAX_OLD_SPACE_SIZE_MB:-2048}" -gt 0 ]]; then
        extra_args+=("--js-flags=--max-old-space-size=${BROWSER_MAX_OLD_SPACE_SIZE_MB}")
    fi
    if [[ -n "${BROWSER_PROXY_SERVER:-}" ]]; then
        extra_args+=("--proxy-server=${BROWSER_PROXY_SERVER}")
        [[ -n "${BROWSER_PROXY_BYPASS:-}" ]] && extra_args+=("--proxy-bypass-list=${BROWSER_PROXY_BYPASS}")
    fi
    "$browser_executable" "$@" "${extra_args[@]}" &
    browser_pid=$!
    printf '%s\n' "$browser_pid" > "${browser_pid_file}.tmp"
    mv -f "${browser_pid_file}.tmp" "$browser_pid_file"
    shutdown_browser() {
        trap '' TERM INT
        _CDP_INTERNAL_PORT="$internal_cdp_port" timeout 10s python3 -I - <<'PY' || kill -TERM "$browser_pid" 2>/dev/null || true
import json, os, urllib.request, websocket
port = os.environ['_CDP_INTERNAL_PORT']
v = json.load(urllib.request.urlopen(f'http://127.0.0.1:{port}/json/version', timeout=3))
# Chrome rejects CDP websockets that carry an Origin header.
ws = websocket.create_connection(v['webSocketDebuggerUrl'], timeout=5, suppress_origin=True)
ws.send(json.dumps({'id': 1, 'method': 'Browser.close'}))
try:
    while ws.recv():
        pass
except Exception:
    pass
PY
        wait "$browser_pid" 2>/dev/null || true
        rm -f "$browser_pid_file"
        cleanup_chrome_dbus
        exit 0
    }
    trap shutdown_browser TERM INT
    rc=0
    wait "$browser_pid" || rc=$?
    rm -f "$browser_pid_file"
    cleanup_chrome_dbus
    exit "$rc"
fi

# --- container start: one-time setup as root, then supervisord ---

[[ "$DESKTOP_USER" =~ ^[a-z_][a-z0-9_-]{0,30}$ && "$DESKTOP_USER" != root ]] \
    || fail 'DESKTOP_USER must match ^[a-z_][a-z0-9_-]{0,30}$ and must not be root'
existing_uid="$(id -u "$DESKTOP_USER" 2>/dev/null || true)"
existing_gid="$(getent group "$DESKTOP_USER" | cut -d: -f3 || true)"
if [[ ( -n "$existing_uid" && "$existing_uid" != 1000 ) || ( -n "$existing_gid" && "$existing_gid" != 1000 ) ]]; then
    fail "DESKTOP_USER $DESKTOP_USER is a reserved system account"
fi
case "${CURSOR_STYLE:-arrow}" in
    arrow) export XCURSOR_PATH=/usr/local/share/browser-cursors ;;
    native) export XCURSOR_PATH=/nonexistent-cursor-themes ;;
    *) fail 'CURSOR_STYLE must be arrow or native' ;;
esac
case "${RDP_CODEC:-rfx}" in
    rfx)  codec_order='[ "RFX", "H.264" ]'; codec_label='RFX, H.264' ;;
    h264) codec_order='[ "H.264", "RFX" ]'; codec_label='H.264, RFX' ;;
    *)    fail 'RDP_CODEC must be rfx or h264' ;;
esac
case "${BROWSER_MEMORY_SAVER:-balanced}" in
    moderate|balanced|max|off) ;;
    *) fail 'BROWSER_MEMORY_SAVER must be moderate, balanced, max, or off' ;;
esac
[[ "${BROWSER_DISK_CACHE_SIZE_MB:-512}" =~ ^[0-9]+$ ]] \
    || fail 'BROWSER_DISK_CACHE_SIZE_MB must be a non-negative integer'
[[ "${BROWSER_MAX_OLD_SPACE_SIZE_MB:-2048}" =~ ^[0-9]+$ ]] \
    || fail 'BROWSER_MAX_OLD_SPACE_SIZE_MB must be a non-negative integer'
case "${BROWSER_MEMORY_GUARD:-auto}" in
    auto|off) ;;
    *) fail 'BROWSER_MEMORY_GUARD must be auto or off' ;;
esac
[[ "$WHISTLE_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$WHISTLE_PORT >= 1 && 10#$WHISTLE_PORT <= 65535 )) \
    || fail 'WHISTLE_PORT must be an integer between 1 and 65535'
case "$WHISTLE_BIND_ADDRESS" in
    127.*) ;;
    *) warn "Whistle listens on $WHISTLE_BIND_ADDRESS:$WHISTLE_PORT without authentication; publish it only to a host loopback address" ;;
esac
[[ "$TZ" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ && -f "/usr/share/zoneinfo/$TZ" ]] || fail "unknown TZ $TZ"
[[ "$(stat -f -c %T /run/xrdp 2>/dev/null || true)" == tmpfs ]] \
    || fail '/run/xrdp must be a tmpfs: add --tmpfs /run/xrdp:rw,nosuid,nodev,size=16m,mode=0755'
shm_kib="$(df -k --output=size /dev/shm | tail -n 1 | tr -d ' ')"
(( shm_kib >= 1048576 )) || fail '/dev/shm must be at least 1 GiB: add --shm-size 2g'
for dir in "$BROWSER_PROFILE_DIR" "$BROWSER_DOWNLOADS_DIR" "$RDP_STATE_DIR" "$WHISTLE_DATA_DIR"; do
    { mkdir -p "$dir" && touch "$dir/.write-test" && rm -f "$dir/.write-test"; } 2>/dev/null \
        || fail "$dir must be a writable directory"
done

# The image ships uid 1000 as "browser"; rename it once per container.
current_user="$(id -nu 1000)"
if [[ "$current_user" != "$DESKTOP_USER" ]]; then
    groupmod -n "$DESKTOP_USER" "$(id -ng 1000)"
    usermod -l "$DESKTOP_USER" -d "/home/$DESKTOP_USER" -m "$current_user"
fi
ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
echo "$TZ" > /etc/timezone

# RDP_PASSWORD and RDP_PASSWORD_FILE follow the usual VAR / VAR_FILE convention: set at most one.
# A configured RDP_PASSWORD is stored privately on every start so a changed value takes effect;
# without either, a password is generated once at the default location.
check_password() {
    python3 -I - "$1" <<'PY'
import pathlib, sys
password = pathlib.Path(sys.argv[1]).read_text().strip()
if len(password) < 20 or any(c in password for c in ':\r\n'):
    raise SystemExit('RDP password must be at least 20 characters without ":" or newlines')
PY
}
if [[ -n "${RDP_PASSWORD:-}" ]]; then
    [[ -z "$password_file_set" ]] || fail 'set either RDP_PASSWORD or RDP_PASSWORD_FILE, not both'
    ( umask 077; printf '%s\n' "$RDP_PASSWORD" > "$RDP_PASSWORD_FILE.new" )
    check_password "$RDP_PASSWORD_FILE.new" || { rm -f "$RDP_PASSWORD_FILE.new"; exit 1; }
    mv -f "$RDP_PASSWORD_FILE.new" "$RDP_PASSWORD_FILE"
elif [[ ! -e "$RDP_PASSWORD_FILE" && "$RDP_PASSWORD_FILE" == "$RDP_STATE_DIR/password" ]]; then
    ( umask 077; python3 -I -c 'import secrets; print(secrets.token_urlsafe(24))' > "$RDP_PASSWORD_FILE.new" )
    mv -f "$RDP_PASSWORD_FILE.new" "$RDP_PASSWORD_FILE"
    echo "browser-desktop: generated an RDP password; read it with: docker exec <container> cat $RDP_PASSWORD_FILE"
fi
[[ -s "$RDP_PASSWORD_FILE" ]] || fail "missing RDP password file $RDP_PASSWORD_FILE"
# Supervised programs, including Chrome, must not inherit the password.
unset RDP_PASSWORD
chmod 0700 "$RDP_STATE_DIR"
python3 -I - "$RDP_PASSWORD_FILE" <<'PY' | chpasswd
import os, pathlib, sys
password = pathlib.Path(sys.argv[1]).read_text().strip()
if len(password) < 20 or any(c in password for c in ':\r\n'):
    raise SystemExit('RDP password must be at least 20 characters without ":" or newlines')
print(os.environ['DESKTOP_USER'] + ':' + password)
PY

# Never open a profile written by a newer browser: a downgrade can corrupt it.
mkdir -p "$BROWSER_PROFILE_DIR/Default"
image_version="$("$browser_executable" --version | grep -oE '[0-9]+(\.[0-9]+){3}')"
if [[ -f "$BROWSER_PROFILE_DIR/Last Version" ]]; then
    profile_version="$(tr -d '[:space:]' < "$BROWSER_PROFILE_DIR/Last Version")"
    if [[ "$(printf '%s\n%s\n' "$profile_version" "$image_version" | sort -V | tail -1)" != "$image_version" ]]; then
        fail "profile was written by browser $profile_version, image has $image_version; refusing to downgrade"
    fi
fi

# The TLS identity persists with the state dir so RDP clients trust it only once.
tls="$RDP_STATE_DIR/tls"
mkdir -p "$tls"
if [[ ! -s "$tls/key.pem" || ! -s "$tls/cert.pem" ]]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj '/CN=browser-desktop' \
        -addext 'subjectAltName=DNS:browser-desktop,DNS:localhost,IP:127.0.0.1' \
        -addext 'extendedKeyUsage=serverAuth' \
        -keyout "$tls/key.pem" -out "$tls/cert.pem" 2>/dev/null
fi
install -m 0640 -o root -g xrdp "$tls/key.pem" /etc/xrdp/key.pem
install -m 0644 -o root -g xrdp "$tls/cert.pem" /etc/xrdp/cert.pem
echo "browser-desktop: RDP TLS certificate SHA256 $(openssl x509 -noout -fingerprint -sha256 -in "$tls/cert.pem" | cut -d= -f2)"

# Only [Globals] port is the listener; [Xorg] keeps port=-1, which means "ask sesman".
# Drive, sound and printer redirection stay off.
sed -i "/^\[Globals\]/,/^\[/ s|^port=.*|port=tcp://${RDP_BIND_ADDRESS}:${RDP_PORT}|" /etc/xrdp/xrdp.ini
sed -i 's/^rdpdr=.*/rdpdr=false/;s/^rdpsnd=.*/rdpsnd=false/' /etc/xrdp/xrdp.ini

# GFX codec order. RFX Progressive keeps full chroma for text; H.264 is 4:2:0.
# In xrdp 0.10.6.1, rfx mode serves RFX to all GFX clients; h264 mode uses H.264
# when supported and falls back to RFX for GFX clients that disable AVC.
python3 -I - "${RDP_CODEC:-rfx}" "$codec_order" <<'PYTHON' || fail 'failed to configure /etc/xrdp/gfx.toml'
import os, re, stat, sys
from pathlib import Path

mode, codec_order = sys.argv[1], sys.argv[2]
path = Path('/etc/xrdp/gfx.toml')
updates = {('codec', 'order'): codec_order}
if mode == 'h264':
    updates.update({
        ('x264.default', 'preset'): '"veryfast"',
        ('x264.default', 'profile'): '"high"',
        ('x264.wan', 'vbv_max_bitrate'): '30000',
        ('x264.wan', 'vbv_buffer_size'): '3000',
    })

section = None
seen = set()
output = []
for line in path.read_text().splitlines(keepends=True):
    stripped = line.strip()
    header = re.fullmatch(r'\[([^\]]+)\]', stripped)
    if header:
        section = header.group(1).strip()
        output.append(line)
        continue
    match = re.match(r'^(\s*)([A-Za-z0-9_]+)(\s*=\s*.*)$', line)
    if match and not stripped.startswith('#') and (section, match.group(2)) in updates:
        key = match.group(2)
        seen.add((section, key))
        output.append(f'{match.group(1)}{key} = {updates[(section, key)]}\n')
    else:
        output.append(line)

if seen != set(updates):
    missing = sorted(set(updates) - seen)
    raise SystemExit(f'missing gfx.toml keys: {missing}')

tmp = path.with_name(path.name + '.tmp')
tmp.write_text(''.join(output))
os.chmod(tmp, stat.S_IMODE(path.stat().st_mode))
os.replace(tmp, path)
PYTHON
grep -qxF "order = ${codec_order}" /etc/xrdp/gfx.toml || fail 'failed to set GFX codec order'
echo "browser-desktop: GFX codec order ${codec_label}"
case "$CDP_BIND_ADDRESS" in
    127.*) ;;
    *) warn "CDP listens on $CDP_BIND_ADDRESS:$CDP_PORT without authentication; publish it only to a host loopback address" ;;
esac

install -d -o xrdp -g xrdp -m 0755 /run/xrdp
# Only the desktop user and the authenticated xrdp worker can use this IPC.
install -d -o "$DESKTOP_USER" -g xrdp -m 2770 /run/xrdp/display-scale
install -d -o root -g root -m 1777 /tmp/.X11-unix /tmp/.ICE-unix
install -d -o "$DESKTOP_USER" -g "$DESKTOP_USER" -m 0755 /run/browser-desktop
rm -f "$session_file" /run/xrdp/*.pid

if [[ -d /ca-anchors ]]; then
    nssdb="/home/$DESKTOP_USER/.pki/nssdb"
    mkdir -p "$nssdb"
    [[ -f "$nssdb/cert9.db" ]] || certutil -N -d "sql:$nssdb" --empty-password
    for certificate in /ca-anchors/*.crt; do
        [[ -f "$certificate" ]] || continue
        nickname="host-$(basename "$certificate")"
        cp "$certificate" "/usr/local/share/ca-certificates/$nickname"
        certutil -D -d "sql:$nssdb" -n "$nickname" >/dev/null 2>&1 || true
        certutil -A -d "sql:$nssdb" -t "C,," -n "$nickname" -i "$certificate"
    done
    chown -R "$DESKTOP_USER:$DESKTOP_USER" "/home/$DESKTOP_USER/.pki"
    update-ca-certificates
fi

# Chrome's namespace sandbox needs unprivileged user namespaces, which Docker's
# default seccomp profile blocks. Fall back visibly instead of failing to start.
if /usr/sbin/runuser -u "$DESKTOP_USER" -- unshare --user --map-root-user true 2>/dev/null; then
    export BROWSER_SANDBOX_FLAGS=
else
    export BROWSER_SANDBOX_FLAGS=--no-sandbox
    warn 'Chrome sandbox unavailable because user namespaces are blocked; run with --security-opt seccomp=chrome-seccomp.json (see README)'
fi

mkdir -p /etc/opt/chrome/policies/recommended
python3 -I - "${BROWSER_MEMORY_SAVER:-balanced}" <<'PYTHON'
import json, os, sys
from pathlib import Path

mode = sys.argv[1]
policy_file = Path('/etc/opt/chrome/policies/recommended/memory.json')
if mode == 'off':
    policy_file.unlink(missing_ok=True)
else:
    levels = {'moderate': 0, 'balanced': 1, 'max': 2}
    payload = {
        'HighEfficiencyModeEnabled': True,
        'MemorySaverModeSavings': levels[mode],
        'BackgroundModeEnabled': False,
    }
    tmp = policy_file.with_name(policy_file.name + '.tmp')
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump(payload, f, indent=2)
        f.write('\n')
    os.replace(tmp, policy_file)
PYTHON

# Containers have different hostnames on recreation; stale Chrome locks are invalid.
clean_stale_chrome_locks
chown -R "$DESKTOP_USER:$DESKTOP_USER" "$BROWSER_PROFILE_DIR" "$BROWSER_DOWNLOADS_DIR" "$WHISTLE_DATA_DIR"
# Chrome runs as the desktop user. If it cannot reach its profile it silently uses a
# default one and ignores --remote-debugging-port, so check the path as that user.
for dir in "$BROWSER_PROFILE_DIR" "$BROWSER_DOWNLOADS_DIR"; do
    /usr/sbin/runuser -u "$DESKTOP_USER" -- test -w "$dir" -a -x "$dir" \
        || fail "$dir must be writable by the desktop user (uid 1000); check the permissions of every parent directory"
done
/usr/sbin/runuser -u "$DESKTOP_USER" -- python3 -I - <<'PYTHON'
import json, os, sys
from pathlib import Path

p = Path(os.environ['BROWSER_PROFILE_DIR']) / 'Default' / 'Preferences'
try:
    if p.exists():
        if p.is_symlink():
            raise ValueError('Preferences is a symlink')
        prefs = json.loads(p.read_text(encoding='utf-8'))
        if not isinstance(prefs, dict):
            raise ValueError('Preferences root must be a JSON object')
    else:
        prefs = {}
except (OSError, ValueError, json.JSONDecodeError) as exc:
    print(f'browser-desktop: WARNING: skipping Preferences update ({exc})', file=sys.stderr, flush=True)
else:
    dl = prefs.setdefault('download', {})
    if not isinstance(dl, dict):
        dl = {}
        prefs['download'] = dl
    dl['default_directory'] = os.environ['BROWSER_DOWNLOADS_DIR']
    dl.setdefault('prompt_for_download', False)
    tmp = p.with_name(p.name + '.tmp')
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump(prefs, f, separators=(',', ':'))
    os.replace(tmp, p)
PYTHON
exec /usr/bin/supervisord -c /etc/supervisor/browser.conf
fi
