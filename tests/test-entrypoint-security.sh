#!/usr/bin/env bash
# Unit tests for entrypoint.sh security helpers (no Docker required).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$(dirname "$HERE")"
ENTRYPOINT="$REPO/image/entrypoint.sh"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/test-entrypoint-sec.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

run_helper() {
    env -i PATH="$PATH" HOME="$tmp_dir" \
        _TEST_ENTRYPOINT="$ENTRYPOINT" \
        "$@" bash -c 'set -euo pipefail; source "$_TEST_ENTRYPOINT"; eval "$TEST_CMD"'
}

# 1. Valid session file parses cleanly without executing shell code.
valid_session="$tmp_dir/session-valid"
cat >"$valid_session" <<'EOF'
DISPLAY=:10.0
XAUTHORITY=/home/alice/.Xauthority
EOF
out="$(run_helper TEST_CMD="parse_session_file '$valid_session' alice && printf '%s|%s\n' \"\$DISPLAY\" \"\$XAUTHORITY\"")"
[[ "$out" == ':10.0|/home/alice/.Xauthority' ]] || { echo "FAIL valid session: $out" >&2; exit 1; }

# 2. Valid session file with /run/browser-desktop XAUTHORITY and numeric display.
valid_run="$tmp_dir/session-run"
cat >"$valid_run" <<'EOF'
DISPLAY=:12
XAUTHORITY=/run/browser-desktop/Xauthority
EOF
out="$(run_helper TEST_CMD="parse_session_file '$valid_run' browser && printf '%s|%s\n' \"\$DISPLAY\" \"\$XAUTHORITY\"")"
[[ "$out" == ':12|/run/browser-desktop/Xauthority' ]] || { echo "FAIL valid run session: $out" >&2; exit 1; }

# 3. Reject shell command injection, command substitution, extra keys, symlinks, and traversal.
pwn_marker="$tmp_dir/pwned"
inj_semicolon="$tmp_dir/session-inj1"
cat >"$inj_semicolon" <<EOF
DISPLAY=:10; touch '$pwn_marker'
XAUTHORITY=/home/alice/.Xauthority
EOF
if run_helper TEST_CMD="parse_session_file '$inj_semicolon' alice" 2>/dev/null; then
    echo "FAIL: semicolon injection accepted" >&2; exit 1
fi
[[ ! -e "$pwn_marker" ]] || { echo "FAIL: shell command executed during parse!" >&2; exit 1; }

inj_sub="$tmp_dir/session-inj2"
cat >"$inj_sub" <<EOF
DISPLAY=:10
XAUTHORITY=\$(touch '$pwn_marker')
EOF
if run_helper TEST_CMD="parse_session_file '$inj_sub' alice" 2>/dev/null; then
    echo "FAIL: command substitution accepted" >&2; exit 1
fi
[[ ! -e "$pwn_marker" ]] || { echo "FAIL: subshell executed during parse!" >&2; exit 1; }

inj_extra="$tmp_dir/session-extra"
cat >"$inj_extra" <<'EOF'
DISPLAY=:10
XAUTHORITY=/home/alice/.Xauthority
PATH=/tmp/evil
EOF
if run_helper TEST_CMD="parse_session_file '$inj_extra' alice" 2>/dev/null; then
    echo "FAIL: unexpected key accepted" >&2; exit 1
fi

inj_other_user="$tmp_dir/session-other-user"
cat >"$inj_other_user" <<'EOF'
DISPLAY=:10
XAUTHORITY=/home/bob/.Xauthority
EOF
if run_helper TEST_CMD="parse_session_file '$inj_other_user' alice" 2>/dev/null; then
    echo "FAIL: other user home XAUTHORITY accepted" >&2; exit 1
fi

inj_trav="$tmp_dir/session-trav"
cat >"$inj_trav" <<'EOF'
DISPLAY=:10
XAUTHORITY=/home/alice/../root/.Xauthority
EOF
if run_helper TEST_CMD="parse_session_file '$inj_trav' alice" 2>/dev/null; then
    echo "FAIL: path traversal accepted" >&2; exit 1
fi

# Reject whitespace/control characters in XAUTHORITY and duplicate DISPLAY lines.
space_xauth="$tmp_dir/session-space"
cat >"$space_xauth" <<'EOF'
DISPLAY=:10
XAUTHORITY=/home/alice/bad path
EOF
if run_helper TEST_CMD="parse_session_file '$space_xauth' alice" 2>/dev/null; then
    echo "FAIL: whitespace in XAUTHORITY accepted" >&2; exit 1
fi

dup_disp="$tmp_dir/session-dup-disp"
cat >"$dup_disp" <<'EOF'
DISPLAY=:10
DISPLAY=:11
XAUTHORITY=/home/alice/.Xauthority
EOF
if run_helper TEST_CMD="parse_session_file '$dup_disp' alice" 2>/dev/null; then
    echo "FAIL: duplicate DISPLAY accepted" >&2; exit 1
fi

sym_session="$tmp_dir/session-sym"
ln -s "$valid_session" "$sym_session"
if run_helper TEST_CMD="parse_session_file '$sym_session' alice" 2>/dev/null; then
    echo "FAIL: symlink session file accepted" >&2; exit 1
fi

# 4. cdp_internal_port eliminates duplicate 9223 on loopback and isolates non-loopback.
p1="$(run_helper CDP_BIND_ADDRESS=127.0.0.1 CDP_PORT=19222 TEST_CMD='cdp_internal_port')"
[[ "$p1" == "19222" ]] || { echo "FAIL loopback cdp_internal_port: $p1" >&2; exit 1; }

p2="$(run_helper CDP_BIND_ADDRESS=0.0.0.0 CDP_PORT=9222 TEST_CMD='cdp_internal_port')"
[[ "$p2" == "9223" ]] || { echo "FAIL wildcard cdp_internal_port: $p2" >&2; exit 1; }

p3="$(run_helper CDP_BIND_ADDRESS=0.0.0.0 CDP_PORT=9223 TEST_CMD='cdp_internal_port')"
[[ "$p3" == "9224" ]] || { echo "FAIL collision cdp_internal_port: $p3" >&2; exit 1; }

# 5. check_rdp_listening inspects /proc/net/tcp{,6} LISTEN state without opening a TCP connection.
fake_tcp="$tmp_dir/tcp"
cat >"$fake_tcp" <<'EOF'
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 00000000:170C 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 123 1
   1: 0100007F:9999 0100007F:170C 01 00000000:00000000 00:00000000 00000000     0        0 124 1
EOF
run_helper TEST_CMD="check_rdp_listening 5900 '$fake_tcp'"
if run_helper TEST_CMD="check_rdp_listening 3389 '$fake_tcp'" 2>/dev/null; then
    echo "FAIL: check_rdp_listening matched absent port" >&2; exit 1
fi

echo "OK: entrypoint security helper tests passed"
