#!/bin/sh
# Runs as the desktop user; the browser connects through XIM.
# Usage: /usr/local/bin/ibus-session.sh
set -eu

export LANG=C.UTF-8 LC_CTYPE=C.UTF-8
export GTK_IM_MODULE=ibus QT_IM_MODULE=ibus XMODIFIERS=@im=ibus

# sesman starts chansrv separately, so it may not inherit this D-Bus address.
# libibus discovers this user's address file by UID + DISPLAY instead.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    exec /usr/bin/dbus-run-session -- "$0" "$@"
fi

# The default panel draws the pinyin candidate window. ibus-libpinyin exits unless the
# IBus config component (ibus-dconf) is running; its defaults come from the image's gschema
# override (pinyin starts in English mode, Shift toggles Chinese).
# Supervise ibus-daemon in a lightweight loop so crashes recover physical-keyboard IME.
ibus_daemon_pid_file="/run/browser-desktop/ibus-daemon.pid"
(
    stop_ibus=0
    started_once=0
    child_pid=""
    sleep_pid=""
    on_stop() {
        stop_ibus=1
        [ -z "$child_pid" ] || kill "$child_pid" 2>/dev/null || true
        [ -z "$sleep_pid" ] || kill "$sleep_pid" 2>/dev/null || true
    }
    trap on_stop TERM INT
    while [ "$stop_ibus" -eq 0 ]; do
        /usr/bin/ibus-daemon --xim &
        child_pid=$!
        printf '%s\n' "$child_pid" > "$ibus_daemon_pid_file" 2>/dev/null || true
        if [ "$started_once" -eq 1 ]; then
            (
                i=0
                while [ "$i" -lt 25 ]; do
                    if /usr/bin/ibus engine libpinyin >/dev/null 2>&1 && [ "$(/usr/bin/ibus engine 2>/dev/null)" = libpinyin ]; then
                        break
                    fi
                    i=$((i + 1))
                    sleep 0.2
                done
            ) >/dev/null 2>&1 &
        fi
        started_once=1
        wait "$child_pid" 2>/dev/null || true
        child_pid=""
        rm -f "$ibus_daemon_pid_file" 2>/dev/null || true
        [ "$stop_ibus" -eq 0 ] || break
        sleep 1 &
        sleep_pid=$!
        wait "$sleep_pid" 2>/dev/null || true
        sleep_pid=""
    done
) &
watchdog_pid=$!

ob_pid=""
cleanup() {
    trap '' TERM INT EXIT
    if [ -n "$ob_pid" ]; then
        kill "$ob_pid" 2>/dev/null || true
        wait "$ob_pid" 2>/dev/null || true
    fi
    kill "$watchdog_pid" 2>/dev/null || true
    if [ -f "$ibus_daemon_pid_file" ]; then
        dpid="$(cat "$ibus_daemon_pid_file" 2>/dev/null || true)"
        [ -z "$dpid" ] || kill "$dpid" 2>/dev/null || true
        rm -f "$ibus_daemon_pid_file" 2>/dev/null || true
    fi
    wait "$watchdog_pid" 2>/dev/null || true
}
trap cleanup TERM INT EXIT

# Select the pinyin engine before the first RDP client connects. Scancode viewers
# (for example Jump Desktop) type through it; the xrdp Unicode engine takes over
# only when a viewer sends Unicode characters, and restores this engine on disconnect.
# "ibus engine libpinyin" reports failure even when the switch succeeds, so check the
# resulting engine instead of the command's exit status.
attempt=0
until { /usr/bin/ibus engine libpinyin >/dev/null 2>&1; [ "$(/usr/bin/ibus engine 2>/dev/null)" = libpinyin ]; } \
    && /usr/bin/xprop -root XIM_SERVERS 2>/dev/null | grep -q '@server=ibus'; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 50 ]; then
        echo "IBus did not become ready for the desktop session" >&2
        exit 1
    fi
    sleep 0.1
done

# The input method daemon belongs to this bus/session and is not coupled to
# any viewer. Openbox publishes the screen after its own startup, so Chrome
# starts only when both the window manager and input method are ready.
/usr/bin/openbox --startup '/entrypoint.sh publish-session' &
ob_pid=$!
rc=0
wait "$ob_pid" || rc=$?
ob_pid=""
exit "$rc"
