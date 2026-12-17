# browser-desktop

A persistent Google Chrome desktop used remotely over RDP. The browser and its tabs keep
running after you disconnect, and you return to the same screen. The desktop follows the
client's resolution, including phone rotation and phone-keyboard Chinese input. Programs on
the same host can drive the same browser through the Chrome DevTools Protocol (CDP).

- Image: `ghcr.io/puchunwei/browser-desktop`, linux/amd64 only (verified on Linux AMD64 only).
- One instance serves one trusted person. Run separate instances and volumes for several people.
- The image contains unmodified Google Chrome. **By using it you accept the
  [Google Chrome Terms of Service](https://www.google.com/chrome/terms/).**
- Other third-party components and licenses: `/usr/share/doc/browser-desktop/NOTICE` in the image.

## Quick start

```bash
curl -fsSL https://raw.githubusercontent.com/puchunwei/browser-desktop/main/install.sh | bash
```

Downloads `compose.yaml` and `seccomp/chrome.json`, generates a random password, starts the
container, and prints the user name, password and port. Override with
`DESKTOP_USER=alice RDP_PASSWORD='...' bash -c "$(curl -fsSL .../install.sh)"`.
The script only fetches and runs those two public files; read [`install.sh`](install.sh) first if you want.

To inspect or edit the configuration first, clone the repo instead; everything is in the single
root [`compose.yaml`](compose.yaml):

```bash
git clone https://github.com/puchunwei/browser-desktop.git && cd browser-desktop
vi compose.yaml        # set DESKTOP_USER and RDP_PASSWORD (at least 20 characters, no ":")
docker compose up -d
docker compose logs browser-desktop | grep 'RDP TLS certificate SHA256'   # compare on first connect
```

Connect an RDP client to `server:3389` as `DESKTOP_USER` with `RDP_PASSWORD`. With `RDP_PASSWORD` empty,
a random password is generated on first start; read it with `docker exec browser-desktop cat /data/rdp/password`.
`RDP_PASSWORD_FILE` reads it from a file (e.g. a Docker secret) instead; set only one of the two.
Without cloning, download `compose.yaml` and `seccomp/chrome.json`, keeping that relative path.

Keep `shm_size`, the `/run/xrdp` tmpfs and the 30-second stop grace period; the container refuses
to start without the first two, and a shorter stop can lose cookies. `compose.yaml` also sets
`pids_limit: 4096` and log rotation, and enables Chrome Memory Saver (`BROWSER_MEMORY_SAVER=balanced`),
per-renderer V8 heap/disk cache bounds (`BROWSER_MAX_OLD_SPACE_SIZE_MB=2048`, `BROWSER_DISK_CACHE_SIZE_MB=512`),
and `BROWSER_MEMORY_GUARD=auto` (which watches container cgroup memory limits, sends native CDP pressure
notifications, and recycles bloated SwiftShader GPU processes without closing tabs). `DISPLAY_SCALE_DISCONNECT_GRACE_SEC`
(default `20`) avoids flashing back to 100% scale on brief client drops. The seccomp option enables
Chrome's own sandbox; without it Chrome runs with `--no-sandbox` and the log warns.

Chinese input: phone keyboards send RDP Unicode text directly. Physical keyboards (Jump Desktop,
Windows Remote Desktop and other scancode clients) use the built-in remote pinyin engine: it
starts in English, and Shift toggles Chinese.

Whistle (unconfigured, `127.0.0.1:8899` by default) is bundled for browser-extension proxying: no
rules, upstreams or certificates are baked in; data lives in `/data/whistle` (`WHISTLE_DATA_DIR`,
`WHISTLE_PORT`, `WHISTLE_BIND_ADDRESS`), and its management UI is at `http://127.0.0.1:8899/` from
inside the container (or the host loopback when using host networking). Its default behavior is a
direct proxy until rules are configured. See the Chinese README for HTTPS certificate trust notes.

Configuration, CDP, backup and troubleshooting are documented in the Chinese [README](README.md);
variable names and log messages are identical. Security notes: [SECURITY.md](SECURITY.md).

## Codec order, font rendering and software compositing

- `RDP_CODEC` defaults to `rfx` (valid values: `rfx`, `h264`):
  - `rfx` (default): all GFX clients negotiate RFX Progressive (4:4:4) and will not auto-switch to H.264. It preserves chroma for text and thin strokes at higher bandwidth and higher `xrdp` CPU usage during scrolling or video. If a client has display issues with RFX, set `RDP_CODEC=h264`.
  - `h264`: clients supporting H.264 negotiate H.264 4:2:0 (lower bandwidth for cellular networks or frequent video, with chroma fringing on colored text), while GFX clients without H.264 fall back to RFX.
  - Non-GFX clients use legacy RDP bitmaps under both modes.
- Font rendering: Debian's base image already enables `10-hinting-slight`, `10-sub-pixel-none`, and `10-yes-antialias` (`antialias=True`, `hintstyle=slight`, `rgba=none`), so the explicit XSettings and fontconfig rules (plus `lcdfilter=lcdnone`) act as defensive locks rather than the source of visual change. The actual glyph change comes from installing `fonts-noto-core` (`+47.5 MiB` image size), switching Latin `sans-serif` from `DejaVu Sans` to `Noto Sans` with `Noto Sans CJK SC` fallback; the clarity effect of that font substitution was not measured independently.
- Measured on a static 1280×720@100% test page (`tests/text-quality-image.sh`, FreeRDP 3.15):
  - `avc420_legacy` (`ghcr.io/puchunwei/browser-desktop:latest` / `c831ad4`, Chrome 157, `DejaVu Sans`): viewport mean absolute RGB error `2.51` (`3.95%` >16), colored text `4.79` (`14.14%` >16, max `115`), initial settled frame `261,553 B` (`0 B` over 3 s stationary).
  - `avc420_h264` (new image `RDP_CODEC=h264`, `veryfast/high`, `Noto Sans`): viewport `2.66` (`4.15%` >16), colored text `5.09` (`15.02%` >16, max `131`), initial `220,238 B` (`297 B` arrived during the 3 s post-settle window, `still_identical_after_3s=false`).
  - `rfx` (new image default, `/network:lan`, `Noto Sans`): viewport `1.22` (`0.45%` >16), colored text `2.17` (`2.18%` >16, max `42`), initial `320,249 B` (`0 B` over 3 s). Because `avc420_legacy` renders different glyphs (`DejaVu Sans`), isolate codec differences by comparing `avc420_h264` against `rfx` (which share bit-identical server viewport pixels).
  - `rfx_wan` (new image default, `/network:wan`, `lq` quantization table): viewport `2.91` (`3.91%` >16), colored text `4.85` (`15.22%` >16, max `95`), essentially matching legacy AVC420 (`4.79`). When clients report WAN or `broadband_high`, RFX's clarity advantage largely disappears.
  - Client display settings (enable Retina/high-resolution, avoid fit-to-window scaling) still affect perceived sharpness. Verify RFX rendering in your actual client (such as Jump Desktop) before production rollout.
- Software compositing and WebGL: Chrome runs with `--disable-gpu-compositing` while keeping SwiftShader so regular pages use software compositing to reduce CPU usage and WebGL/WebGL2 pages remain functional (`SystemInfo.getInfo` reports `webgl=enabled_readback`, verified with a background-tab WebGL2 shader draw and `readPixels`).
  Measured with `tests/perf-bench-image.sh` and a live FreeRDP 3.15 viewer (scroll baseline uses `density-task2-final` built from `c26aa68`, matching local `main`'s `image/` and differing from clarity baseline `c831ad4` only in Chrome 155 vs 157; client-received FPS counts BLAKE2b hash transitions of a central 32 px vertical strip sampled at `125 Hz`):
  - Continuous scrolling (text, SVG images, CSS animations):
    - `1280×720 @ 100%` (`12,350 px` / 19 gestures in `15.24–15.60 s` across all three groups): `main_baseline` (H.264) rAF `57.95 fps` (p95 `16.8 ms`), client-received `20.57 fps`, Chrome CPU `66.67 s` (`5.398 s / 1000 px`), `xrdp` `2.47 s`; `pre_5_1_rfx` rAF `59.81 fps` (p95 `16.7 ms`), client-received `22.70 fps`, Chrome CPU `66.95 s` (`5.421 s / 1000 px`), `xrdp` `4.71 s`; `with_5_1_rfx` (`--disable-gpu-compositing`) rAF dropped to `50.00 fps` (p95 `20.1 ms`), client-received `21.40 fps`, Chrome CPU `6.75 s` (`0.547 s / 1000 px`, GPU `3.48 s`), `xrdp` `4.17 s`. The 720p rAF drop (`57.95–59.81 → 50.00 fps`) occurs because GPU compositing uses Chrome's ~60 Hz pacing whereas software compositing follows the X11 display refresh rate (`xrandr` inside the session reports `rdp0` at `50.00* Hz` for both `1280x720` and `2560x1440`); under RFX this trades `-1.30 fps` client-received rate (`22.70 → 21.40 fps`, still above H.264's `20.57 fps`) for ~90% lower Chrome CPU per 1000 px. Note that RFX raises `xrdp` CPU (`2.47 s → 4.71 s` / `4.17 s`).
    - `2560×1440 @ 200%`: `main_baseline` (`9,750 px` / 15 gestures in `15.62 s`) rAF `14.95 fps` (p95 `66.8 ms`), client-received `5.13 fps`, Chrome CPU `58.37 s` (`5.987 s / 1000 px`), `xrdp` `2.62 s`; `pre_5_1_rfx` (`9,750 px` / 15 gestures in `15.27 s`) rAF `15.49 fps` (p95 `83.3 ms`), client-received `7.00 fps`, Chrome CPU `57.00 s` (`5.846 s / 1000 px`), `xrdp` `3.53 s`; `with_5_1_rfx` (`12,350 px` / 19 gestures in `15.65 s`) rAF `50.00 fps` (p95 `20.1 ms`), client-received `7.37 fps`, Chrome CPU `16.90 s` (`1.368 s / 1000 px`), `xrdp` `4.07 s`.
  - Continuous WebGL2 redraw (`tests/perf-webgl.mjs`, 200 animated textured triangles, RFX, `15.01 s`):
    - `1280×720 @ 100%` (`1280×633` canvas): before rAF `55.61 fps` (p95 `33.3 ms`), client-received `20.26 fps`, Chrome CPU `92.37 s` (GPU `91.43 s`), `xrdp` `10.86 s`; after (`enabled_readback`) rAF `49.93 fps` (p95 `20.1 ms`), client-received `20.66 fps`, Chrome CPU `46.11 s` (GPU `43.79 s`), `xrdp` `10.80 s`.
    - `2560×1440 @ 200%` (`2560×1266` canvas): before rAF `13.28 fps` (p95 `100.0 ms`), client-received `5.47 fps`, Chrome CPU `70.56 s` (GPU `70.14 s`), `xrdp` `8.05 s`; after rAF `21.96 fps` (p95 `60.1 ms`), client-received `5.41 fps`, Chrome CPU `65.21 s` (GPU `62.62 s`), `xrdp` `8.57 s`.

## Retina and desktop density

Resolution controls transmitted pixels; desktop density controls the logical size of the
whole Chrome UI. Auto follows valid negotiated RDP desktop density and falls back to 100%
when metadata is missing. It does not guess a device from window dimensions. Scale changes
keep the running browser, tabs, drafts and scroll position; page zoom is independent.

Application compatibility: Chrome updates its pixel density, but some canvas applications
cache their initial density and need separate checks after a scale change. Save unfinished
input before reloading such an application. Desktop density changes never reload pages
automatically and do not establish that every application's sharpness issue is resolved.

Press **Ctrl+Alt+S** above Chrome to choose Auto, 100% Phone compatibility, 150% Larger text,
200% Mac Retina / 2x phone, or 300% Phone Retina. Examples: 6016×3384 at 200% represents a
3008×1692 logical desktop; 1170×2532 at 300% represents about 390×844.
These phone sizes are synthetic examples, not detected phone models. Check the complete
actual canvas, toolbar and both edges on your device. Use 100% for a 640px portrait
compatibility canvas; 150% needs enough logical width. Client fit-to-window, magnification
and pinch zoom may resample the picture again. Preferences use a stable client hint; without one, overrides last one connection.
Auto clears the current client's override. A hint is a preference key, not an identity.

On Jump mobile, use the keyboard/Keypad to send Ctrl+Alt+S, or long press / two-finger tap
an exposed desktop background and choose Display scale. Right-clicking a webpage opens its
page menu. Three-finger tap toggles the keyboard; three-finger double tap switches iPhone
keyboard/Keypad. See the [official gesture guide](https://support.jumpdesktop.com/hc/en-us/articles/216423503-Getting-Started-Jump-Desktop-Controls-and-Gesture-Reference)
and check the active input mode. Enable the RDP connection's Retina/high-resolution and
dynamic-resolution options as named in your installed Jump version.

Before accepting a real Jump setup, check Mac window/full-screen transitions and accurate
clicks; retain a Chinese/English draft and scroll position while reconnecting on the phone;
check 100% portrait / 150% landscape compatibility and native 300% phone canvases, visible toolbar and both edges, rotation, Chinese input and menu access; then return to Mac and confirm its scale.
Compare text at matched logical size. FreeRDP automation is not real Jump acceptance.
On a 4K Mac monitor using “looks like 3008×1692”, the 6016×3384 render is still resampled
to physical 4K; this final step can soften text and server density cannot remove it.

CI and release gate image delivery on controller units and disposable negotiated RDP/Chrome
integration. Run `bash tests/display-scale-image.sh <image> <private-evidence-dir>` with a
fresh evidence directory. It uses synthetic data, trusted RDP clicks and layout/process
checks. The fixture keeps Xorg logs in the existing `/run/xrdp` tmpfs to isolate overlay
writeback stalls, with checked log exports before restart and cleanup. Shipping log paths
and pixel, input and timeout gates remain unchanged.
With `DENSITY_VERIFY_LEGACY=1`, `tests/verify-image.sh` runs the existing fixed-viewport
suite in a separate disposable desktop, so its color-derived pointer targets do not
inherit the matrix's final 300% transition. The matrix still verifies transition pixels and input.
Fixed reconnects check compressed legacy pixels; the disposable live-grow fixture
uses server-uncompressed bitmaps because the pinned FreeRDP decoder retains its initial
planar bounds after resizing. Existing RFX/AVC rotation tests also run. This fixture setting
does not change the shipped codec policy; verify compressed rotation in actual Jump.
Source/decoded comparisons cover only the tested codec path at matched geometry,
not Jump rendering, subjective sharpness or network performance.
