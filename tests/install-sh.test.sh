#!/usr/bin/env bash
# Checks install.sh's input validation without touching the network or Docker.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
script="$HERE/../install.sh"
bash_bin="$(command -v bash)"
bash -n "$script"

# Each case sets its own PATH (defaulting to the real one) so the Docker-detection
# cases below can run with no "docker" reachable at all, unlike the real host's.
# bash itself is invoked by absolute path: a restricted PATH must not hide bash too.
expect_fail() {
    local message=$1 output; shift
    if output="$(env -i PATH="${TEST_PATH:-$PATH}" "$@" "$bash_bin" "$script" 2>&1)"; then
        echo "FAIL: expected failure: $*" >&2; exit 1
    fi
    grep -qF -- "$message" <<<"$output" || { echo "$output" >&2; echo "FAIL: missing message: $message" >&2; exit 1; }
}

expect_fail 'RDP_PASSWORD must be at least 20 characters' BROWSER_DESKTOP_DIR=/nonexistent/unused RDP_PASSWORD=short
expect_fail 'RDP_PASSWORD must be at least 20 characters' BROWSER_DESKTOP_DIR=/nonexistent/unused RDP_PASSWORD=$'ok-password-0123456789\nline2'
expect_fail 'RDP_PASSWORD must be at least 20 characters' BROWSER_DESKTOP_DIR=/nonexistent/unused RDP_PASSWORD=$'ok-password-0123456789\rline2'
expect_fail 'DESKTOP_USER must match' BROWSER_DESKTOP_DIR=/nonexistent/unused DESKTOP_USER=root RDP_PASSWORD=ok-password-0123456789

# With RDP_PASSWORD set, nothing before the Docker checks needs an external program,
# so an empty PATH genuinely has no "docker" reachable (this host otherwise does).
empty_path="$(mktemp -d "${TMPDIR:-/tmp}/install-sh-empty-path.XXXXXX")"
trap 'rm -rf "$empty_path"' EXIT
TEST_PATH="$empty_path" expect_fail 'install Docker and the Compose plugin first' \
    BROWSER_DESKTOP_DIR=/nonexistent/unused RDP_PASSWORD=ok-password-0123456789

# A "docker" that exists but rejects every subcommand stands in for a missing Compose plugin.
fake_bin="$(mktemp -d "${TMPDIR:-/tmp}/install-sh-fake-docker.XXXXXX")"
trap 'rm -rf "$empty_path" "$fake_bin"' EXIT
printf '#!/usr/bin/env bash\nexit 1\n' > "$fake_bin/docker"
chmod +x "$fake_bin/docker"
TEST_PATH="$fake_bin:/usr/bin:/bin" expect_fail 'install the Docker Compose plugin first' \
    BROWSER_DESKTOP_DIR=/nonexistent/unused RDP_PASSWORD=ok-password-0123456789

# Stubbed curl + docker path: verify special-char YAML escaping, 0600 permissions, and no password in python3 argv.
stub_dir="$(mktemp -d "${TMPDIR:-/tmp}/install-sh-stubs.XXXXXX")"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/install-sh-work.XXXXXX")"
trap 'rm -rf "$empty_path" "$fake_bin" "$stub_dir" "$work_dir"' EXIT

cat >"$stub_dir/docker" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$stub_dir/curl" <<EOF
#!/usr/bin/env bash
out=""
src=""
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        -*) shift ;;
        *) src="\$1"; shift ;;
    esac
done
case "\$src" in
    */compose.yaml) cp "$HERE/../compose.yaml" "\$out" ;;
    */seccomp/chrome.json) cp "$HERE/../seccomp/chrome.json" "\$out" ;;
    *) exit 1 ;;
esac
EOF
python_bin="$(command -v python3)"
cat >"$stub_dir/python3" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in
        *special*secret*) echo "FAIL: password leaked into python3 argv" >&2; exit 99 ;;
    esac
done
exec "$python_bin" "\$@"
EOF
chmod +x "$stub_dir/docker" "$stub_dir/curl" "$stub_dir/python3"

special_pw='special"secret\pw-0123456789'
env -i PATH="$stub_dir:/usr/bin:/bin" \
    BROWSER_DESKTOP_DIR="$work_dir/bd" \
    DESKTOP_USER=alice \
    RDP_PASSWORD="$special_pw" \
    "$bash_bin" "$script" >/dev/null

mode="$(stat -c '%a' "$work_dir/bd/compose.yaml")"
[[ "$mode" == 600 ]] || { echo "FAIL: compose.yaml mode is $mode, expected 600" >&2; exit 1; }
"$python_bin" - "$work_dir/bd/compose.yaml" "$special_pw" <<'PY'
import json, re, sys
text = open(sys.argv[1], encoding='utf-8').read()
pw = sys.argv[2]
assert 'DESKTOP_USER: "alice"' in text, text
m = re.search(r'^\s*RDP_PASSWORD:\s*(".*")\s*$', text, re.M)
assert m, f'missing RDP_PASSWORD line in:\n{text}'
decoded = json.loads(m.group(1))
assert decoded == pw, f'{decoded!r} != {pw!r}'
PY

echo 'OK: install.sh rejects bad inputs, avoids argv password leaks, escapes YAML, and writes 0600 compose.yaml'
