#!/usr/bin/env bash
# Start the image with good and bad configurations and check its documented behavior.
# Usage: startup-checks.sh <image>
# Env: DOCKER (default "docker"); REQUIRE_SANDBOX=1 (default) demands Chrome's namespace
# sandbox when the repository seccomp profile is applied; 0 accepts a logged fallback.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$(dirname "$HERE")"
image=${1:?usage: startup-checks.sh <image>}
read -ra docker <<< "${DOCKER:-docker}"
prefix="bd-check-$$"
cleanup() {
    "${docker[@]}" ps -aq --filter "name=^$prefix-" | xargs -r "${docker[@]}" rm -f >/dev/null
    "${docker[@]}" volume ls -q --filter "name=^$prefix-" | xargs -r "${docker[@]}" volume rm >/dev/null
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
base=(--tmpfs /run/xrdp:rw,nosuid,nodev,size=16m,mode=0755 --shm-size 2g)
in_c() { "${docker[@]}" exec "$prefix-$1" "${@:2}"; }

expect_refusal() {
    local name=$1 message=$2 output status; shift 2
    # Run detached and poll: timeout cannot stop a long-running "sudo docker" client, because sudo
    # does not relay signals from its own process group to the root-owned docker process.
    "${docker[@]}" run -d --name "$prefix-$name" "$@" "$image" >/dev/null
    status=timeout
    for _ in $(seq 1 60); do
        if [[ "$("${docker[@]}" inspect -f '{{.State.Running}}' "$prefix-$name")" == false ]]; then
            status="$("${docker[@]}" inspect -f '{{.State.ExitCode}}' "$prefix-$name")"
            break
        fi
        sleep 2
    done
    output="$("${docker[@]}" logs "$prefix-$name" 2>&1)"
    "${docker[@]}" rm -f "$prefix-$name" >/dev/null
    [[ "$status" != timeout ]] || fail "$name: still running after 120 s although it should refuse"
    [[ "$status" != 0 ]] || fail "$name: container exited successfully although it should refuse"
    grep -qF -- "$message" <<<"$output" || { echo "$output" >&2; fail "$name: missing message: $message"; }
    echo "OK: $name refused"
}
wait_healthy() {
    local name="$prefix-$1" status
    for _ in $(seq 1 60); do
        status="$("${docker[@]}" inspect -f '{{.State.Status}} {{.State.Health.Status}}' "$name")"
        case "$status" in
            'running healthy') return 0 ;;
            running*) sleep 3 ;;
            *) "${docker[@]}" logs "$name" >&2 || true; fail "$1 stopped: $status" ;;
        esac
    done
    "${docker[@]}" logs "$name" >&2 || true
    fail "$1 did not become healthy"
}

expect_refusal no-tmpfs '/run/xrdp must be a tmpfs' --shm-size 2g
expect_refusal small-shm '/dev/shm must be at least 1 GiB' --tmpfs /run/xrdp:rw,nosuid,nodev,size=16m,mode=0755 --shm-size 64m
expect_refusal root-user 'DESKTOP_USER must match' "${base[@]}" -e DESKTOP_USER=root
expect_refusal system-user 'is a reserved system account' "${base[@]}" -e DESKTOP_USER=xrdp
expect_refusal missing-secret 'missing RDP password file /run/secrets/rdp' "${base[@]}" -e RDP_PASSWORD_FILE=/run/secrets/rdp
expect_refusal bad-tz 'unknown TZ' "${base[@]}" -e TZ=Mars/Base
expect_refusal bad-codec 'RDP_CODEC must be rfx or h264' "${base[@]}" -e RDP_CODEC=bogus
expect_refusal bad-memory-saver 'BROWSER_MEMORY_SAVER must be' "${base[@]}" -e BROWSER_MEMORY_SAVER=bogus
expect_refusal bad-memory-guard 'BROWSER_MEMORY_GUARD must be' "${base[@]}" -e BROWSER_MEMORY_GUARD=bogus
expect_refusal bad-whistle-port 'WHISTLE_PORT must be' "${base[@]}" -e WHISTLE_PORT=notaport
expect_refusal short-password 'RDP password must be at least 20 characters' "${base[@]}" -e RDP_PASSWORD=too-short
expect_refusal both-passwords 'set either RDP_PASSWORD or RDP_PASSWORD_FILE' "${base[@]}" \
    -e RDP_PASSWORD=configured-password-0123456789 -e RDP_PASSWORD_FILE=/run/secrets/rdp
"${docker[@]}" volume create "$prefix-newer" >/dev/null
"${docker[@]}" run --rm -v "$prefix-newer:/data" --entrypoint sh "$image" \
    -c 'mkdir -p /data/profile && echo 999.0.0.0 > "/data/profile/Last Version"'
expect_refusal newer-profile 'refusing to downgrade' "${base[@]}" -v "$prefix-newer:/data"
"${docker[@]}" volume create "$prefix-private" >/dev/null
"${docker[@]}" run --rm -v "$prefix-private:/data" --entrypoint sh "$image" -c 'chown 4242:4242 /data && chmod 0700 /data'
expect_refusal private-data 'must be writable by the desktop user' "${base[@]}" -v "$prefix-private:/data"

# First start on an empty volume with a custom account and Docker's default seccomp.
"${docker[@]}" volume create "$prefix-alice" >/dev/null
"${docker[@]}" run -d --name "$prefix-alice" "${base[@]}" --stop-timeout 30 \
    -e DESKTOP_USER=alice -v "$prefix-alice:/data" "$image" >/dev/null
wait_healthy alice
[[ "$(in_c alice id -nu 1000)" == alice ]] || fail 'uid 1000 was not renamed to alice'
[[ "$(in_c alice stat -c '%a %U' /data/rdp/password)" == '600 root' ]] || fail 'password file is not private'
password="$(in_c alice cat /data/rdp/password)"
(( ${#password} >= 20 )) || fail 'generated password is too short'
logs="$("${docker[@]}" logs "$prefix-alice" 2>&1)"
if grep -qF -- "$password" <<<"$logs"; then fail 'password appeared in logs'; fi
grep -q 'RDP TLS certificate SHA256 ' <<<"$logs" || fail 'certificate fingerprint not logged'
grep -qF 'browser-desktop: GFX codec order RFX, H.264' <<<"$logs" || fail 'default GFX codec order not logged'
in_c alice grep -qxF 'order = [ "RFX", "H.264" ]' /etc/xrdp/gfx.toml || fail 'default GFX codec order is not RFX first'
grep -q 'Chrome sandbox unavailable' <<<"$logs" || fail 'missing sandbox fallback warning'
in_c alice pgrep -u alice -x chrome >/dev/null || fail 'Chrome is not running as alice'
in_c alice pgrep -a -u alice -x chrome | grep -q -- '--disable-gpu-compositing' || fail 'Chrome is missing --disable-gpu-compositing'
in_c alice pgrep -a -u alice -x chrome | grep -q -- '--no-sandbox' || fail 'fallback did not add --no-sandbox'
in_c alice pgrep -a -u alice -x chrome | grep -q -- '--disk-cache-size=536870912' || fail 'Chrome is missing --disk-cache-size'
in_c alice pgrep -a -u alice -x chrome | grep -q -- '--js-flags=--max-old-space-size=2048' || fail 'Chrome is missing V8 heap cap'
in_c alice pgrep -a -u alice -x chrome | grep -q -- '--remote-debugging-port=9222' || fail 'loopback Chrome did not bind CDP_PORT directly'
in_c alice pgrep -u alice -f '/usr/local/bin/memory-guard.py serve' >/dev/null || fail 'memory-guard is not running as alice'
in_c alice python3 -I -c "import json; d=json.load(open('/etc/opt/chrome/policies/recommended/memory.json',encoding='utf-8')); assert d=={'HighEfficiencyModeEnabled':True,'MemorySaverModeSavings':1,'BackgroundModeEnabled':False}, d" || fail 'recommended memory policy mismatch'
in_c alice python3 -I -c "
for p in ('/proc/net/tcp', '/proc/net/tcp6'):
    try: lines = open(p, encoding='utf-8').read().splitlines()[1:]
    except OSError: continue
    for l in lines:
        f = l.split()
        if len(f) >= 4 and f[3] == '0A' and f[1].rsplit(':', 1)[1].upper() == '2407':
            raise SystemExit(1)
" || fail 'unexpected port 9223 listener in loopback mode'
xrdp_errors_before="$(in_c alice grep -c '\[ERROR\]' /var/log/xrdp.log || true)"
in_c alice /entrypoint.sh health
in_c alice /entrypoint.sh health
xrdp_errors_after="$(in_c alice grep -c '\[ERROR\]' /var/log/xrdp.log || true)"
[[ "$xrdp_errors_before" == "$xrdp_errors_after" ]] || fail "healthcheck logged new xrdp errors ($xrdp_errors_before -> $xrdp_errors_after)"
if grep -q 'Failed to connect to the bus' <<<"$logs"; then fail 'Chrome logged D-Bus connection errors'; fi
if in_c alice sh -c 'command -v x11vnc || command -v vncpasswd || command -v chromium'; then
    fail 'VNC tools or Debian Chromium are still installed'
fi
for file in LICENSE NOTICE packages.txt patches/queued-resize.patch; do
    in_c alice test -s "/usr/share/doc/browser-desktop/$file" || fail "missing /usr/share/doc/browser-desktop/$file"
done
in_c alice test -s /usr/share/browser-desktop/chrome-seccomp.json || fail 'seccomp profile not shipped'
in_c alice test -s /usr/share/ibus/component/libpinyin.xml || fail 'remote pinyin engine not installed'
in_c alice pgrep -u alice -f '/whistle/bin/whistle.js run' >/dev/null || fail 'Whistle is not running as alice'
in_c alice curl -fsS --max-time 3 http://127.0.0.1:8899/cgi-bin/init >/dev/null || fail 'Whistle is not reachable on 127.0.0.1:8899'
in_c alice python3 -I -c "
for p in ('/proc/net/tcp', '/proc/net/tcp6'):
    try: lines = open(p, encoding='utf-8').read().splitlines()[1:]
    except OSError: continue
    for l in lines:
        f = l.split()
        if len(f) >= 4 and f[3] == '0A' and f[1].rsplit(':', 1)[1].upper() == '22C3':
            if p.endswith('tcp6') or f[1].rsplit(':', 1)[0] != '0100007F':
                raise SystemExit(1)
" || fail 'Whistle must listen only on 127.0.0.1:8899'
in_c alice test -d /data/whistle/.whistle || fail 'Whistle data directory is not initialized under /data/whistle'
in_c alice sh -c 'test -z "$(ls -A /data/whistle/.whistle/rules/files 2>/dev/null)"' || fail 'Whistle must start without configured rules'
# No taskbar exists, so nothing may iconify a window that can then never be restored.
in_c alice grep -qx 'gtk-decoration-layout=:maximize,close' /etc/gtk-3.0/settings.ini || fail 'Chrome still offers a minimize button'
if in_c alice grep -Eq 'action name="(Iconify|ToggleShowDesktop)"|client-menu|<titleLayout>[^<]*I' /etc/xdg/openbox/rc.xml; then
    fail 'Openbox can still iconify windows'
fi
[[ "$(in_c alice cat /etc/timezone)" == Asia/Shanghai ]] || fail 'timezone not applied'
in_c alice curl -fsS http://127.0.0.1:9222/json/version >/dev/null || fail 'CDP not reachable inside the container'
# Fontconfig and XSettings font rendering defaults.
[[ "$(in_c alice sh -c 'fc-match -s sans-serif | head -1')" == *'"Noto Sans"'* ]] \
    || fail 'sans-serif does not prefer Noto Sans'
[[ "$(in_c alice fc-match sans-serif:lang=zh-cn)" == *'"Noto Sans CJK SC"'* ]] \
    || fail 'sans-serif:lang=zh-cn does not match Noto Sans CJK SC'
fc_props="$(in_c alice sh -c "fc-match -v sans-serif | grep -E 'rgba|hintstyle|antialias|hinting|lcdfilter'")"
grep -qE 'antialias: True' <<<"$fc_props" || fail "fontconfig antialias mismatch: $fc_props"
grep -qE 'hinting: True' <<<"$fc_props" || fail "fontconfig hinting mismatch: $fc_props"
grep -qE 'hintstyle: 1\(' <<<"$fc_props" || fail "fontconfig hintstyle is not hintslight: $fc_props"
grep -qE 'rgba: 5\(' <<<"$fc_props" || fail "fontconfig rgba is not none: $fc_props"
grep -qE 'lcdfilter: 0\(' <<<"$fc_props" || fail "fontconfig lcdfilter is not lcdnone: $fc_props"
xsettings_conf="$(in_c alice /usr/sbin/runuser -u alice -- cat /run/browser-desktop/xsettings.conf)"
grep -qxF 'Xft/Antialias 1' <<<"$xsettings_conf" || fail 'XSettings missing Xft/Antialias 1'
grep -qxF 'Xft/Hinting 1' <<<"$xsettings_conf" || fail 'XSettings missing Xft/Hinting 1'
grep -qxF 'Xft/HintStyle "hintslight"' <<<"$xsettings_conf" || fail 'XSettings missing Xft/HintStyle "hintslight"'
grep -qxF 'Xft/RGBA "none"' <<<"$xsettings_conf" || fail 'XSettings missing Xft/RGBA "none"'
in_c alice pgrep -u alice -x xsettingsd >/dev/null || fail 'xsettingsd is not running as alice'
in_c alice /usr/sbin/runuser -u alice -- sh -c '
    set -a; . /run/browser-desktop/session; set +a
    python3 -I - <<'\''PY'\''
import ctypes, struct
x = ctypes.CDLL("libX11.so.6")
x.XOpenDisplay.argtypes, x.XOpenDisplay.restype = [ctypes.c_char_p], ctypes.c_void_p
x.XDefaultScreen.argtypes, x.XDefaultScreen.restype = [ctypes.c_void_p], ctypes.c_int
x.XInternAtom.argtypes, x.XInternAtom.restype = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int], ctypes.c_ulong
x.XGetSelectionOwner.argtypes, x.XGetSelectionOwner.restype = [ctypes.c_void_p, ctypes.c_ulong], ctypes.c_ulong
x.XGetWindowProperty.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_long, ctypes.c_long,
    ctypes.c_int, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_int),
    ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_ulong), ctypes.POINTER(ctypes.c_void_p)]
x.XGetWindowProperty.restype = ctypes.c_int
x.XFree.argtypes = [ctypes.c_void_p]
x.XCloseDisplay.argtypes = [ctypes.c_void_p]
d = x.XOpenDisplay(None)
assert d, "cannot open display"
try:
    owner = x.XGetSelectionOwner(d, x.XInternAtom(d, f"_XSETTINGS_S{x.XDefaultScreen(d)}".encode(), 0))
    assert owner, "no XSettings owner"
    prop = x.XInternAtom(d, b"_XSETTINGS_SETTINGS", 0)
    atype, afmt = ctypes.c_ulong(), ctypes.c_int()
    nitems, bytes_after = ctypes.c_ulong(), ctypes.c_ulong()
    data = ctypes.c_void_p()
    rc = x.XGetWindowProperty(d, owner, prop, 0, 16384, 0, 0, ctypes.byref(atype), ctypes.byref(afmt),
                              ctypes.byref(nitems), ctypes.byref(bytes_after), ctypes.byref(data))
    assert rc == 0 and nitems.value >= 12 and data.value, "failed to read _XSETTINGS_SETTINGS"
    raw = ctypes.string_at(data.value, nitems.value)
    x.XFree(data)
finally:
    x.XCloseDisplay(d)
endian = "<" if raw[0] == 0 else ">"
count, = struct.unpack_from(endian + "I", raw, 8)
pos, parsed = 12, {}
for _ in range(count):
    kind = raw[pos]
    name_len, = struct.unpack_from(endian + "H", raw, pos + 2)
    name = raw[pos + 4:pos + 4 + name_len].decode("ascii", "replace")
    pos += 4 + ((name_len + 3) & ~3) + 4
    if kind == 0:
        val, = struct.unpack_from(endian + "i", raw, pos); pos += 4
    elif kind == 1:
        slen, = struct.unpack_from(endian + "I", raw, pos)
        val = raw[pos + 4:pos + 4 + slen].decode("utf-8", "replace")
        pos += 4 + ((slen + 3) & ~3)
    elif kind == 2:
        val = struct.unpack_from(endian + "4H", raw, pos); pos += 8
    else:
        raise AssertionError(f"unknown xsettings type {kind}")
    parsed[name] = val
assert parsed.get("Xft/Antialias") == 1, parsed
assert parsed.get("Xft/Hinting") == 1, parsed
assert parsed.get("Xft/HintStyle") == "hintslight", parsed
assert parsed.get("Xft/RGBA") == "none", parsed
PY
' || fail 'live _XSETTINGS_SETTINGS does not match expected font rendering values'
"${docker[@]}" restart -t 30 "$prefix-alice" >/dev/null
wait_healthy alice
[[ "$(in_c alice cat /data/rdp/password)" == "$password" ]] || fail 'password changed across restart'
[[ "$(in_c alice id -nu 1000)" == alice ]] || fail 'account changed across restart'
in_c alice grep -qxF 'order = [ "RFX", "H.264" ]' /etc/xrdp/gfx.toml || fail 'default GFX codec order changed across restart'
echo 'OK: first start, restart, generated secrets and image contents'

# RDP_CODEC=h264 selects H.264 first and tunes x264 quality settings idempotently.
"${docker[@]}" run -d --name "$prefix-h264" "${base[@]}" --stop-timeout 30 \
    -e RDP_CODEC=h264 "$image" >/dev/null
wait_healthy h264
logs="$("${docker[@]}" logs "$prefix-h264" 2>&1)"
grep -qF 'browser-desktop: GFX codec order H.264, RFX' <<<"$logs" || fail 'h264 GFX codec order not logged'
in_c h264 grep -qxF 'order = [ "H.264", "RFX" ]' /etc/xrdp/gfx.toml || fail 'h264 GFX codec order was not applied'
in_c h264 grep -qxF 'preset = "veryfast"' /etc/xrdp/gfx.toml || fail 'h264 x264 preset was not set to veryfast'
in_c h264 grep -qxF 'profile = "high"' /etc/xrdp/gfx.toml || fail 'h264 x264 profile was not set to high'
in_c h264 grep -qxF 'vbv_max_bitrate = 30000' /etc/xrdp/gfx.toml || fail 'h264 x264 wan vbv_max_bitrate was not set to 30000'
in_c h264 grep -qxF 'vbv_buffer_size = 3000' /etc/xrdp/gfx.toml || fail 'h264 x264 wan vbv_buffer_size was not set to 3000'
"${docker[@]}" restart -t 30 "$prefix-h264" >/dev/null
wait_healthy h264
in_c h264 grep -qxF 'order = [ "H.264", "RFX" ]' /etc/xrdp/gfx.toml || fail 'h264 GFX codec order changed across restart'
in_c h264 grep -qxF 'preset = "veryfast"' /etc/xrdp/gfx.toml || fail 'h264 x264 preset changed across restart'
in_c h264 grep -qxF 'profile = "high"' /etc/xrdp/gfx.toml || fail 'h264 x264 profile changed across restart'
echo 'OK: RDP_CODEC=h264 configures gfx.toml idempotently'

# A configured password replaces the stored one on every start and never reaches logs or children.
configured='configured-password-0123456789'
"${docker[@]}" run -d --name "$prefix-configured" "${base[@]}" --stop-timeout 30 \
    -e DESKTOP_USER=carol -e RDP_PASSWORD="$configured" "$image" >/dev/null
wait_healthy configured
[[ "$(in_c configured cat /data/rdp/password)" == "$configured" ]] || fail 'RDP_PASSWORD was not applied'
[[ "$(in_c configured stat -c '%a %U' /data/rdp/password)" == '600 root' ]] || fail 'configured password file is not private'
logs="$("${docker[@]}" logs "$prefix-configured" 2>&1)"
if grep -qF -- "$configured" <<<"$logs"; then fail 'configured password appeared in logs'; fi
if grep -q 'generated an RDP password' <<<"$logs"; then fail 'a password was generated although RDP_PASSWORD was set'; fi
chrome_pid="$(in_c configured pgrep -o -u carol -x chrome)"
if in_c configured sh -c "tr '\\0' '\\n' < /proc/$chrome_pid/environ" | grep -q '^RDP_PASSWORD='; then
    fail 'RDP_PASSWORD leaked into the Chrome environment'
fi
echo 'OK: configured RDP password applied privately'

# Repository seccomp profile plus a wildcard CDP listener.
"${docker[@]}" run -d --name "$prefix-sandbox" "${base[@]}" --security-opt "seccomp=$REPO/seccomp/chrome.json" \
    -e CDP_BIND_ADDRESS=0.0.0.0 "$image" >/dev/null
wait_healthy sandbox
logs="$("${docker[@]}" logs "$prefix-sandbox" 2>&1)"
grep -q 'without authentication' <<<"$logs" || fail 'non-loopback CDP did not warn'
in_c sandbox pgrep -u browser -x socat >/dev/null || fail 'socat is not running as desktop user'
if in_c sandbox pgrep -u root -x socat >/dev/null; then fail 'socat is still running as root'; fi
if in_c sandbox pgrep -u root -f 'memory-guard\.py|display-scale\.py|/entrypoint\.sh browser' >/dev/null; then
    fail 'non-root service wrapper is running as root'
fi
if in_c sandbox pgrep -a -u browser -x chrome | grep -q -- '--no-sandbox'; then
    grep -q 'Chrome sandbox unavailable' <<<"$logs" || fail 'Chrome runs without sandbox and without a warning'
    [[ "${REQUIRE_SANDBOX:-1}" != 1 ]] || fail 'Chrome sandbox unavailable with the repository seccomp profile'
    echo 'NOTE: this host blocks user namespaces; the logged fallback was verified instead'
else
    if grep -q 'Chrome sandbox unavailable' <<<"$logs"; then fail 'sandbox warning although the sandbox is active'; fi
    echo 'OK: Chrome sandbox active with the repository seccomp profile'
fi
echo 'OK: startup checks passed'
