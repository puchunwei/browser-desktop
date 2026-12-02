#!/usr/bin/env bash
# Measurement tool only: benchmarks Chrome CPU, xrdp CPU, xrandr refresh rate,
# in-page rAF FPS, and client-side decoded frame-change FPS across disposable
# browser-desktop configurations. Not a pass/fail regression gate.
#
# Usage:
#   perf-bench-image.sh scroll <candidate-image> <baseline-image> <output-json>
#   perf-bench-image.sh webgl  <candidate-image> <output-json>
set -euo pipefail
umask 077

HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"
REPO="$(dirname "$HERE")"
read -r -a DOCKER <<< "${DOCKER:-docker}"
RDP_PORT="${RDP_TEST_PORT:-13396}"
CDP_PORT="${CDP_TEST_PORT:-19396}"
DURATION="${PERF_DURATION:-15}"

suite=${1:?usage: perf-bench-image.sh scroll <cand> <base> <out-json> | webgl <cand> <out-json>}
if [[ "$suite" == scroll ]]; then
    CANDIDATE_IMAGE=${2:?candidate image}
    BASELINE_IMAGE=${3:?baseline image}
    OUT_JSON=${4:?output json path}
elif [[ "$suite" == webgl ]]; then
    CANDIDATE_IMAGE=${2:?candidate image}
    BASELINE_IMAGE=""
    OUT_JSON=${3:?output json path}
else
    echo "Unknown suite: $suite (expected scroll or webgl)" >&2
    exit 2
fi

mkdir -p "$(dirname "$OUT_JSON")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bd-perf.XXXXXX")"

active_server=""
active_client=""

cleanup() {
    local rc=$?
    trap - EXIT
    [[ -n "$active_client" ]] && "${DOCKER[@]}" rm -f "$active_client" >/dev/null 2>&1 || true
    [[ -n "$active_server" ]] && "${DOCKER[@]}" rm -f "$active_server" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    exit "$rc"
}
trap cleanup EXIT

# Refresh verification client image so it ships /client-fps-probe.py.
base_args=()
[[ -z ${DEBIAN_IMAGE:-} ]] || base_args+=(--build-arg "DEBIAN_IMAGE=$DEBIAN_IMAGE")
"${DOCKER[@]}" build --progress plain --network host \
    "${base_args[@]}" \
    --build-arg APT_MIRROR="${APT_MIRROR:-http://deb.debian.org}" \
    -t browser-desktop-rdp-client:visual "$HERE/rdp-client" > "$WORK/client-build.log" 2>&1 || {
        tail -n 25 "$WORK/client-build.log" >&2
        echo "FAIL: RDP client image build failed" >&2
        exit 1
    }

# Derive supervisord variants from the repository's image/supervisord.conf:
# - sup-no-51.conf: without --disable-gpu-compositing (SwiftShader GPU compositing)
# - sup-51.conf:    with --disable-gpu-compositing (repository default)
sed 's| --disable-gpu-compositing||g' "$REPO/image/supervisord.conf" > "$WORK/sup-no-51.conf"
cp "$REPO/image/supervisord.conf" "$WORK/sup-51.conf"

cat > "$WORK/proc-cpu.py" <<'PY'
import json, os
from pathlib import Path

clk = os.sysconf('SC_CLK_TCK')
procs = {}
for entry in Path('/proc').iterdir():
    if not entry.name.isdigit():
        continue
    pid = int(entry.name)
    try:
        stat_text = (entry / 'stat').read_text()
        lparen = stat_text.index('(')
        rparen = stat_text.rindex(')')
        comm = stat_text[lparen + 1:rparen]
        fields = stat_text[rparen + 2:].split()
        ticks = int(fields[11]) + int(fields[12])
        cmdline = (entry / 'cmdline').read_bytes().replace(b'\x00', b' ').decode('utf-8', 'replace').strip()
    except OSError:
        continue
    cat = None
    if comm == 'chrome':
        if '--type=gpu-process' in cmdline:
            cat = 'chrome_gpu'
        elif '--type=renderer' in cmdline:
            cat = 'chrome_renderer'
        elif '--type=' not in cmdline:
            cat = 'chrome_browser'
        else:
            cat = 'chrome_other'
    elif comm == 'xrdp':
        cat = 'xrdp'
    elif comm == 'Xorg':
        cat = 'xorg'
    if cat:
        procs[str(pid)] = {'cat': cat, 'ticks': ticks, 'comm': comm}

print(json.dumps({'clk_tck': clk, 'procs': procs}))
PY

snapshot_cpu() {
    local cname=$1 dest=$2
    "${DOCKER[@]}" exec -i "$cname" python3 -I - < "$WORK/proc-cpu.py" > "$dest"
}

run_case() {
    local case_id=$1 img=$2 sup_conf=$3 rdp_codec=$4 gfx_flag=$5 expected_match=$6
    local cname="bd-perf-${case_id}-$$"
    local clname="bd-perf-cli-${case_id}-$$"
    echo ">>> Running $suite case: $case_id (image=$img, sup=${sup_conf:-image-default}, codec=${rdp_codec:-default}, gfx=$gfx_flag)" >&2

    local run_args=(
        -d --name "$cname" --label browser-desktop.test=perf
        --shm-size 2g --tmpfs /run/xrdp:rw,nosuid,nodev,size=64m,mode=0755
        --security-opt "seccomp=$REPO/seccomp/chrome.json"
        -p "127.0.0.1:$RDP_PORT:3389" -p "127.0.0.1:$CDP_PORT:9222"
        -e CDP_BIND_ADDRESS=0.0.0.0
        -e SESSION_GEOMETRY=1280x720
    )
    [[ -z "$rdp_codec" ]] || run_args+=(-e "RDP_CODEC=$rdp_codec")
    [[ -z "$sup_conf" ]] || run_args+=(-v "$sup_conf:/etc/supervisor/browser.conf:ro")

    active_server="$cname"
    "${DOCKER[@]}" run "${run_args[@]}" "$img" >/dev/null

    local status=starting
    for _ in $(seq 1 60); do
        status="$("${DOCKER[@]}" inspect -f '{{.State.Health.Status}}' "$cname")"
        [[ "$status" == healthy ]] && break
        sleep 2
    done
    [[ "$status" == healthy ]] || { echo "FAIL: $cname unhealthy ($status)" >&2; exit 1; }

    "${DOCKER[@]}" cp "$cname:/data/rdp/password" "$WORK/${case_id}-pw"
    node "$HERE/webgl-check.mjs" "$CDP_PORT" > "$WORK/${case_id}-webgl.json"

    if [[ "$suite" == scroll ]]; then
        node "$HERE/perf-scroll.mjs" open "$CDP_PORT" "$WORK/${case_id}-target.json"
    else
        node "$HERE/perf-webgl.mjs" open "$CDP_PORT" "$WORK/${case_id}-target.json"
    fi
    sleep 1

    for res_spec in "1280x720:100:1280x720_100" "2560x1440:200:2560x1440_200"; do
        IFS=: read -r geom scale rlabel <<<"$res_spec"
        local cdir="$WORK/${case_id}-${rlabel}-cli"
        mkdir -p "$cdir"
        local xrdp_lines
        xrdp_lines="$("${DOCKER[@]}" exec "$cname" sh -c 'wc -l < /var/log/xrdp.log')"

        active_client="$clname"
        "${DOCKER[@]}" run -d --name "$clname" --init --network host \
            -e RDP_USER=browser \
            -v "$WORK/${case_id}-pw:/pw:ro" -v "$cdir:/evidence" \
            browser-desktop-rdp-client:visual \
            xvfb-run -a -s "-screen 0 ${geom}x24" \
            python3 /client-fps-probe.py 127.0.0.1 "$RDP_PORT" "$geom" "$scale" "$gfx_flag" \
            >/dev/null

        # Wait until client viewer mapped and xrdp negotiated expected codec.
        local ready=0
        for _ in $(seq 1 60); do
            if [[ -f "$cdir/ready" ]] && \
               "${DOCKER[@]}" exec "$cname" tail -n "+$((xrdp_lines + 1))" /var/log/xrdp.log | grep -qF "$expected_match"; then
                ready=1
                break
            fi
            sleep 0.5
        done
        [[ "$ready" == 1 ]] || { echo "FAIL: $case_id $rlabel client not ready or missing $expected_match" >&2; exit 1; }

        # Wait for Chrome DPR to match scale (1 for 100%, 2 for 200%).
        local expected_dpr="1"
        [[ "$scale" == "200" ]] && expected_dpr="2"
        for _ in $(seq 1 30); do
            dpr="$(node -e "
                const fs=require('fs');
                const base='http://127.0.0.1:${CDP_PORT}';
                const id=JSON.parse(fs.readFileSync('$WORK/${case_id}-target.json','utf8')).targetId;
                (async()=>{
                    const pages=await (await fetch(base+'/json/list')).json();
                    const p=pages.find(x=>x.id===id);
                    const ws=new WebSocket(p.webSocketDebuggerUrl);
                    await new Promise(r=>ws.onopen=r);
                    ws.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{expression:'devicePixelRatio',returnByValue:true}}));
                    ws.onmessage=({data})=>{const m=JSON.parse(data); if(m.id===1){console.log(m.result.result.value); ws.close();}};
                })();
            " 2>/dev/null || echo 0)"
            [[ "$dpr" == "$expected_dpr" ]] && break
            sleep 0.5
        done
        sleep 2

        # Record live xrandr refresh rate inside the session at this geometry.
        "${DOCKER[@]}" exec "$cname" /usr/sbin/runuser -u browser -- sh -c '
            set -a; . /run/browser-desktop/session; set +a
            xrandr
        ' > "$WORK/${case_id}-${rlabel}-xrandr.txt"

        snapshot_cpu "$cname" "$WORK/${case_id}-${rlabel}-cpu-before.json"
        touch "$cdir/start"
        if [[ "$suite" == scroll ]]; then
            node "$HERE/perf-scroll.mjs" scroll "$CDP_PORT" "$WORK/${case_id}-target.json" "$DURATION" \
                > "$WORK/${case_id}-${rlabel}-run.json"
        else
            node "$HERE/perf-webgl.mjs" run "$CDP_PORT" "$WORK/${case_id}-target.json" "$DURATION" \
                > "$WORK/${case_id}-${rlabel}-run.json"
        fi
        snapshot_cpu "$cname" "$WORK/${case_id}-${rlabel}-cpu-after.json"
        touch "$cdir/stop"

        # Wait briefly for client probe to flush client-fps.json.
        for _ in $(seq 1 20); do
            [[ -f "$cdir/client-fps.json" ]] && break
            sleep 0.2
        done
        [[ -f "$cdir/client-fps.json" ]] || { echo "FAIL: missing client-fps.json for $case_id $rlabel" >&2; exit 1; }
        cp "$cdir/client-fps.json" "$WORK/${case_id}-${rlabel}-client-fps.json"

        "${DOCKER[@]}" exec "$cname" tail -n "+$((xrdp_lines + 1))" /var/log/xrdp.log \
            | grep -E 'Codec search order|Matched |xrdp_encoder_create' \
            > "$WORK/${case_id}-${rlabel}-xrdp.txt" || true

        "${DOCKER[@]}" rm -f "$clname" >/dev/null 2>&1 || true
        active_client=""
        sleep 1
    done

    if [[ "$suite" == scroll ]]; then
        node "$HERE/perf-scroll.mjs" close "$CDP_PORT" "$WORK/${case_id}-target.json" 2>/dev/null || true
    else
        node "$HERE/perf-webgl.mjs" close "$CDP_PORT" "$WORK/${case_id}-target.json" 2>/dev/null || true
    fi
    "${DOCKER[@]}" stop -t 15 "$cname" >/dev/null 2>&1 || true
    "${DOCKER[@]}" rm -f "$cname" >/dev/null 2>&1 || true
    active_server=""
    rm -f "$WORK/${case_id}-pw"
}

if [[ "$suite" == scroll ]]; then
    run_case main_baseline "$BASELINE_IMAGE" "" "" "/gfx:AVC420" "Matched H264 mode"
    run_case pre_5_1_rfx "$CANDIDATE_IMAGE" "$WORK/sup-no-51.conf" "rfx" "/gfx:RFX" "Matched RFX mode"
    run_case with_5_1_rfx "$CANDIDATE_IMAGE" "$WORK/sup-51.conf" "rfx" "/gfx:RFX" "Matched RFX mode"
else
    run_case webgl_before_5_1 "$CANDIDATE_IMAGE" "$WORK/sup-no-51.conf" "rfx" "/gfx:RFX" "Matched RFX mode"
    run_case webgl_after_5_1 "$CANDIDATE_IMAGE" "$WORK/sup-51.conf" "rfx" "/gfx:RFX" "Matched RFX mode"
fi

python3 -I - "$suite" "$WORK" "$OUT_JSON" "$DURATION" "$CANDIDATE_IMAGE" "$BASELINE_IMAGE" <<'PY'
import json, sys
from pathlib import Path

suite, work, out_path, dur, cand_img, base_img = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), int(sys.argv[4]), sys.argv[5], sys.argv[6]
order = (['main_baseline', 'pre_5_1_rfx', 'with_5_1_rfx'] if suite == 'scroll'
         else ['webgl_before_5_1', 'webgl_after_5_1'])

result = {
    'suite': suite,
    'target_duration_seconds': dur,
    'candidate_image': cand_img,
    'baseline_image': base_img or None,
    'cases': {},
}

for cid in order:
    webgl_file = work / f'{cid}-webgl.json'
    if not webgl_file.exists():
        continue
    case_data = {'webgl_check': json.loads(webgl_file.read_text()), 'resolutions': {}}
    for rlabel in ('1280x720_100', '2560x1440_200'):
        run_f = work / f'{cid}-{rlabel}-run.json'
        if not run_f.exists():
            continue
        run = json.loads(run_f.read_text())
        before = json.loads((work / f'{cid}-{rlabel}-cpu-before.json').read_text())
        after = json.loads((work / f'{cid}-{rlabel}-cpu-after.json').read_text())
        client_fps = json.loads((work / f'{cid}-{rlabel}-client-fps.json').read_text())
        xrandr_text = (work / f'{cid}-{rlabel}-xrandr.txt').read_text().strip()
        xrdp_lines = (work / f'{cid}-{rlabel}-xrdp.txt').read_text().splitlines()

        clk = after['clk_tck']
        wall = run['wall_seconds']
        cats = ['chrome_browser', 'chrome_gpu', 'chrome_renderer', 'chrome_other', 'xrdp', 'xorg']
        ticks_delta = {c: 0 for c in cats}
        for pid, info in after['procs'].items():
            prev = before['procs'].get(pid)
            delta = info['ticks'] - (prev['ticks'] if prev and prev['cat'] == info['cat'] else 0)
            if delta > 0:
                ticks_delta[info['cat']] += delta

        cpu_sec = {c: round(ticks_delta[c] / clk, 3) for c in cats}
        cpu_sec['chrome_total'] = round(sum(cpu_sec[c] for c in ('chrome_browser', 'chrome_gpu', 'chrome_renderer', 'chrome_other')), 3)
        cpu_pct = {k: round(100.0 * v / wall, 1) for k, v in cpu_sec.items()}

        entry = {
            'run': run,
            'client_fps': client_fps,
            'cpu_seconds': cpu_sec,
            'cpu_pct_of_1core': cpu_pct,
            'xrandr': xrandr_text,
            'negotiated_log_lines': xrdp_lines,
        }
        if 'total_scroll_px' in run and run['total_scroll_px'] > 0:
            entry['chrome_cpu_seconds_per_1000px'] = round(cpu_sec['chrome_total'] / (run['total_scroll_px'] / 1000.0), 3)
        case_data['resolutions'][rlabel] = entry
    result['cases'][cid] = case_data

out_path.write_text(json.dumps(result, indent=2) + '\n')
print(f"Wrote {out_path}")
PY
