#!/usr/bin/env bash
# Measurement tool only: records pixel fidelity and RDP traffic metrics without
# pass/fail thresholds. Do not use this script as a CI/regression pass-fail gate.
#
# Measure decoded text/chroma fidelity and stable-frame RDP bytes across four groups
# on the same static test page at 1280x720@100%:
#   1. avc420_legacy : baseline image (default H.264 ultrafast/baseline)
#   2. avc420_h264   : candidate image with RDP_CODEC=h264 (H.264 veryfast/high)
#   3. rfx           : candidate image default (RFX Progressive, /network:lan)
#   4. rfx_wan       : candidate image default (RFX Progressive, /network:wan)
# Usage: text-quality-image.sh <candidate-image> <baseline-image> <output-dir>
set -euo pipefail
umask 077
HERE="$(cd -- "$(dirname -- "$0")" && pwd -P)"
REPO="$(dirname "$HERE")"

candidate_image=${1:?usage: text-quality-image.sh <candidate-image> <baseline-image> <output-dir>}
baseline_image=${2:?usage: text-quality-image.sh <candidate-image> <baseline-image> <output-dir>}
out=${3:?usage: text-quality-image.sh <candidate-image> <baseline-image> <output-dir>}
read -r -a docker <<< "${DOCKER:-docker}"
rdp_port=${RDP_TEST_PORT:-13395}
cdp_port=${CDP_TEST_PORT:-19395}
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
work="$out/run-$$"
mkdir -p "$work"

active_container=""
active_id_file=""

stop_disposable() {
    local cname=$1 id_file=$2 recorded actual
    [[ -n "$cname" ]] || return 0
    recorded="$(cat "$id_file" 2>/dev/null || true)"
    actual="$("${docker[@]}" inspect -f '{{.Id}}' "$cname" 2>/dev/null || true)"
    if [[ -n "$actual" ]]; then
        if [[ ! "$recorded" =~ ^[0-9a-f]{64}$ || "$recorded" != "$actual" ]]; then
            echo "FAIL: disposable container identity mismatch for $cname" >&2
            return 1
        fi
        "${docker[@]}" stop -t 20 "$cname" >/dev/null 2>&1 || true
        "${docker[@]}" rm -f "$cname" >/dev/null 2>&1 || true
    fi
}

cleanup() {
    local result=$?
    trap - EXIT
    if [[ -n "$active_container" ]]; then
        stop_disposable "$active_container" "$active_id_file" || result=$?
    fi
    rm -f "$work"/*-password "$work/password" 2>/dev/null || true
    exit "$result"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

candidate_id="$("${docker[@]}" image inspect -f '{{.Id}}' "$candidate_image")"
baseline_id="$("${docker[@]}" image inspect -f '{{.Id}}' "$baseline_image")"

# Refresh the throwaway FreeRDP verification client image so it has the latest text-quality.py.
base_args=()
[[ -z ${DEBIAN_IMAGE:-} ]] || base_args+=(--build-arg "DEBIAN_IMAGE=$DEBIAN_IMAGE")
"${docker[@]}" build --progress plain --network host \
    "${base_args[@]}" \
    --build-arg APT_MIRROR="${APT_MIRROR:-http://deb.debian.org}" \
    -t browser-desktop-rdp-client:visual "$HERE/rdp-client" > "$work/client-build.log" 2>&1 || {
        tail -n 25 "$work/client-build.log" >&2
        fail 'RDP client image build failed'
    }

start_server() {
    local tag=$1 img=$2 extra_env=${3:-}
    local cname="bd-clarity-${tag}-$$"
    local id_file="$work/${tag}-container-id"
    local env_args=(-e CDP_BIND_ADDRESS=0.0.0.0 -e SESSION_GEOMETRY=1280x720)
    [[ -z "$extra_env" ]] || env_args+=(-e "$extra_env")

    active_container="$cname"
    active_id_file="$id_file"
    "${docker[@]}" run -d --name "$cname" --label browser-desktop.test=text-quality \
        --shm-size 2g --tmpfs /run/xrdp:rw,nosuid,nodev,size=64m,mode=0755 \
        --security-opt "seccomp=$REPO/seccomp/chrome.json" \
        -p "127.0.0.1:$rdp_port:3389" -p "127.0.0.1:$cdp_port:9222" \
        "${env_args[@]}" "$img" > "$id_file"

    local status=starting
    for _ in $(seq 1 60); do
        status="$("${docker[@]}" inspect -f '{{.State.Health.Status}}' "$cname")"
        [[ "$status" == healthy ]] && break
        sleep 2
    done
    [[ "$status" == healthy ]] || fail "disposable container $cname did not become healthy ($status)"
    "${docker[@]}" cp "$cname:/data/rdp/password" "$work/${tag}-password"
    "${docker[@]}" cp "$HERE/display-scale-source.py" "$cname:/tmp/display-scale-source.py"
    node "$HERE/text-target.mjs" open "$cdp_port" "$work/${tag}-target.json"
    sleep 1
}

measure_case() {
    local tag=$1 label=$2 profile=$3 expected_match=$4
    local cname="bd-clarity-${tag}-$$"
    local xrdp_lines
    xrdp_lines="$("${docker[@]}" exec "$cname" sh -c 'wc -l < /var/log/xrdp.log')"

    "${docker[@]}" run --rm --init --network host \
        -e RDP_USER=browser \
        -v "$work/${tag}-password:/pw:ro" -v "$work:/evidence" \
        browser-desktop-rdp-client:visual \
        timeout 90 xvfb-run -a -s '-screen 0 1280x720x24' \
        python3 /text-quality.py 127.0.0.1 "$rdp_port" "$label" "$profile" \
        > "$work/${label}-run.log" 2>&1 \
        || { cat "$work/${label}-run.log" >&2; fail "text-quality client failed for $label"; }
    cat "$work/${label}-run.log"

    "${docker[@]}" exec "$cname" python3 -I /tmp/display-scale-source.py "/tmp/${label}-source.ppm"
    "${docker[@]}" cp "$cname:/tmp/${label}-source.ppm" "$work/${label}-source.ppm"
    "${docker[@]}" exec "$cname" rm -f "/tmp/${label}-source.ppm"
    node "$HERE/text-target.mjs" layout "$cdp_port" "$work/${tag}-target.json" > "$work/${label}-layout.json"

    "${docker[@]}" exec "$cname" tail -n "+$((xrdp_lines + 1))" /var/log/xrdp.log > "$work/${label}-xrdp.log"
    grep -qF "$expected_match" "$work/${label}-xrdp.log" \
        || fail "$label did not negotiate '$expected_match'; see $work/${label}-xrdp.log"
}

finish_server() {
    local tag=$1
    local cname="bd-clarity-${tag}-$$"
    if [[ -f "$work/${tag}-target.json" ]]; then
        node "$HERE/text-target.mjs" close "$cdp_port" "$work/${tag}-target.json" 2>/dev/null || true
    fi
    stop_disposable "$cname" "$work/${tag}-container-id"
    rm -f "$work/${tag}-password"
    active_container=""
    active_id_file=""
}

# 1. avc420_legacy on baseline image (production latest, untouched defaults).
start_server legacy "$baseline_image"
measure_case legacy avc420_legacy avc420 'Matched H264 mode'
finish_server legacy

# 2. avc420_h264 on candidate image with RDP_CODEC=h264.
start_server h264 "$candidate_image" 'RDP_CODEC=h264'
measure_case h264 avc420_h264 avc420 'Matched H264 mode'
finish_server h264

# 3 & 4. rfx (LAN) and rfx_wan (WAN) on candidate image default (RDP_CODEC=rfx).
start_server rfx "$candidate_image"
measure_case rfx rfx rfx 'Matched RFX mode'
measure_case rfx rfx_wan rfx_wan 'Matched RFX mode'
finish_server rfx

# Compute pixel metrics and save screenshots + diff images.
"${docker[@]}" run --rm -i \
    -e CANDIDATE_IMAGE="$candidate_image" -e CANDIDATE_ID="$candidate_id" \
    -e BASELINE_IMAGE="$baseline_image" -e BASELINE_ID="$baseline_id" \
    -v "$work:/work" -v "$out:/out" \
    browser-desktop-rdp-client:visual \
    python3 - <<'PY'
import json
import os
from pathlib import Path
from PIL import Image, ImageChops, ImageStat

work = Path('/work')
out = Path('/out')
labels = ['avc420_legacy', 'avc420_h264', 'rfx', 'rfx_wan']

def region_metrics(src_img, dec_img, box):
    a = src_img.crop(box)
    b = dec_img.crop(box)
    diff = ImageChops.difference(a, b)
    stat = ImageStat.Stat(diff)
    per_channel_mean = [round(v, 4) for v in stat.mean]
    mean_abs_rgb = round(sum(stat.mean) / 3.0, 4)
    pixels = list(diff.getdata())
    total = len(pixels)
    gt16_max_ch = sum(1 for r, g, b in pixels if max(r, g, b) > 16)
    gt16_avg_ch = sum(1 for r, g, b in pixels if (r + g + b) / 3.0 > 16.0)
    nonzero = sum(1 for p in pixels if p != (0, 0, 0))
    max_err = max((max(p) for p in pixels), default=0)
    return {
        'box': list(box),
        'pixels': total,
        'mean_abs_rgb_error': mean_abs_rgb,
        'mean_abs_rgb_per_channel': per_channel_mean,
        'pixels_error_gt_16_count': gt16_max_ch,
        'pixels_error_gt_16_pct': round(100.0 * gt16_max_ch / total, 4) if total else 0.0,
        'pixels_mean_channel_error_gt_16_pct': round(100.0 * gt16_avg_ch / total, 4) if total else 0.0,
        'differing_pixels_pct': round(100.0 * nonzero / total, 4) if total else 0.0,
        'max_channel_error': max_err,
    }

def combine_regions(src_img, dec_img, boxes):
    pixels = []
    for box in boxes:
        a = src_img.crop(box)
        b = dec_img.crop(box)
        pixels.extend(ImageChops.difference(a, b).getdata())
    total = len(pixels)
    sum_r = sum(p[0] for p in pixels)
    sum_g = sum(p[1] for p in pixels)
    sum_b = sum(p[2] for p in pixels)
    per_ch = [round(s / total, 4) for s in (sum_r, sum_g, sum_b)]
    mean_abs_rgb = round((sum_r + sum_g + sum_b) / (3.0 * total), 4)
    gt16_max_ch = sum(1 for r, g, b in pixels if max(r, g, b) > 16)
    gt16_avg_ch = sum(1 for r, g, b in pixels if (r + g + b) / 3.0 > 16.0)
    max_err = max((max(p) for p in pixels), default=0)
    return {
        'boxes': [list(b) for b in boxes],
        'pixels': total,
        'mean_abs_rgb_error': mean_abs_rgb,
        'mean_abs_rgb_per_channel': per_ch,
        'pixels_error_gt_16_count': gt16_max_ch,
        'pixels_error_gt_16_pct': round(100.0 * gt16_max_ch / total, 4) if total else 0.0,
        'pixels_mean_channel_error_gt_16_pct': round(100.0 * gt16_avg_ch / total, 4) if total else 0.0,
        'max_channel_error': max_err,
    }

summary = {
    'geometry': [1280, 720],
    'scale_pct': 100,
    'images': {
        'baseline': {'ref': os.environ['BASELINE_IMAGE'], 'id': os.environ['BASELINE_ID']},
        'candidate': {'ref': os.environ['CANDIDATE_IMAGE'], 'id': os.environ['CANDIDATE_ID']},
    },
    'modes': {},
}
sources = {}
for label in labels:
    src = Image.open(work / f'{label}-source.ppm').convert('RGB')
    dec = Image.open(work / f'{label}-decoded.png').convert('RGB')
    assert src.size == (1280, 720) and dec.size == (1280, 720), (label, src.size, dec.size)
    sources[label] = src

    layout = json.loads((work / f'{label}-layout.json').read_text())
    client_meta = json.loads((work / f'{label}-client.json').read_text())
    xrdp_log = (work / f'{label}-xrdp.log').read_text()
    matched_lines = [
        ln.strip() for ln in xrdp_log.splitlines()
        if any(tok in ln for tok in ('Codec search order', 'Matched ', 'xrdp_encoder_create', 'connection_type'))
    ]

    top = int(layout['chromeTop'])
    viewport_box = (0, top, 1280, 704)
    full_box = (0, 0, 1280, 704)

    def shift(box):
        return (int(box[0]), int(box[1]) + top, int(box[2]), min(704, int(box[3]) + top))

    color_light_box = shift(layout['colorLight'])
    color_dark_box = shift(layout['colorDark'])

    src.save(out / f'{label}-source.png')
    dec.save(out / f'{label}-decoded.png')
    raw_diff = ImageChops.difference(src, dec)
    raw_diff.save(out / f'{label}-diff-raw.png')
    vis_diff = raw_diff.point(lambda v: min(255, v * 4))
    vis_diff.save(out / f'{label}-diff-x4.png')

    summary['modes'][label] = {
        'negotiated_log_lines': matched_lines,
        'layout': layout,
        'client': client_meta,
        'viewport': region_metrics(src, dec, viewport_box),
        'full_desktop': region_metrics(src, dec, full_box),
        'color_text_light': region_metrics(src, dec, color_light_box),
        'color_text_dark': region_metrics(src, dec, color_dark_box),
        'color_text_combined': combine_regions(src, dec, [color_light_box, color_dark_box]),
    }

# Compare server source pixels across the three candidate-image runs (viewport excluding cursor).
top_ref = int(summary['modes']['rfx']['layout']['chromeTop'])
ref_vp = sources['rfx'].crop((0, top_ref, 1280, 704))
summary['candidate_viewport_source_identical'] = {
    m: ImageChops.difference(ref_vp, sources[m].crop((0, top_ref, 1280, 704))).getbbox() is None
    for m in ('avc420_h264', 'rfx_wan')
}

(out / 'text-quality.json').write_text(json.dumps(summary, indent=2) + '\n')
print(json.dumps(summary, indent=2))
PY
