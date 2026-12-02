// Open a long page with text, embedded SVG images, and CSS animations; drive continuous
// scrolling via CDP Input.synthesizeScrollGesture and collect requestAnimationFrame FPS.
import { readFileSync, writeFileSync } from 'node:fs';

const [mode, port, stateFile, durationSecArg] = process.argv.slice(2);
if (!['open', 'scroll', 'close'].includes(mode) || !port || !stateFile) {
    throw new Error('usage: perf-scroll.mjs open|scroll|close <cdp-port> <state-file> [duration-sec]');
}
const base = `http://127.0.0.1:${port}`;

class CdpClient {
    constructor(wsUrl) {
        this.wsUrl = wsUrl;
        this.seq = 0;
        this.pending = new Map();
    }
    async connect() {
        this.ws = new WebSocket(this.wsUrl);
        await new Promise((resolve, reject) => {
            this.ws.onopen = resolve;
            this.ws.onerror = () => reject(new Error('CDP ws connect failed'));
        });
        this.ws.onmessage = ({ data }) => {
            const msg = JSON.parse(data);
            if (!msg.id) return;
            const entry = this.pending.get(msg.id);
            if (!entry) return;
            this.pending.delete(msg.id);
            clearTimeout(entry.timer);
            msg.error ? entry.reject(new Error(msg.error.message)) : entry.resolve(msg.result);
        };
    }
    call(method, params = {}, timeoutMs = 20000) {
        return new Promise((resolve, reject) => {
            const id = ++this.seq;
            const timer = setTimeout(() => {
                this.pending.delete(id);
                reject(new Error(`${method} timed out`));
            }, timeoutMs);
            this.pending.set(id, { resolve, reject, timer });
            this.ws.send(JSON.stringify({ id, method, params }));
        });
    }
    close() {
        this.ws?.close();
    }
}

async function browserWs() {
    const { webSocketDebuggerUrl } = await (await fetch(`${base}/json/version`)).json();
    return webSocketDebuggerUrl;
}

if (mode === 'open') {
    const html = `<!doctype html><meta charset="utf-8"><title>Perf scroll benchmark</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; font: 15px/1.6 sans-serif; background: #f6f8fa; color: #1f2328; }
  .sticky { position: sticky; top: 0; z-index: 5; background: #0f172a; color: #fff; padding: 10px 18px; display: flex; align-items: center; gap: 16px; }
  .pulse { width: 14px; height: 14px; border-radius: 50%; background: #38bdf8; animation: pulse 1.2s ease-in-out infinite; }
  .bar { width: 140px; height: 10px; border-radius: 5px; background: #1e293b; overflow: hidden; }
  .bar-fill { width: 45%; height: 100%; background: linear-gradient(90deg, #22c55e, #38bdf8); animation: slide 1.6s linear infinite; }
  @keyframes pulse { 0%, 100% { transform: scale(0.8); opacity: 0.5; } 50% { transform: scale(1.25); opacity: 1; } }
  @keyframes slide { 0% { transform: translateX(-100%); } 100% { transform: translateX(260%); } }
  @keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }
  .grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 16px; padding: 16px; }
  .card { background: #fff; border: 1px solid #d0d7de; border-radius: 8px; padding: 14px; box-shadow: 0 1px 3px rgba(0,0,0,0.06); }
  .card-head { display: flex; align-items: center; justify-content: space-between; margin-bottom: 8px; }
  .spinner { width: 18px; height: 18px; border: 2px solid #cbd5e1; border-top-color: #2563eb; border-radius: 50%; animation: spin 1s linear infinite; }
  .thumb { width: 100%; height: 120px; border-radius: 6px; display: block; margin: 8px 0; object-fit: cover; }
  .meta { font-size: 12px; color: #57606a; }
</style>
<div class="sticky"><div class="pulse"></div><strong>浏览器滚动与动画性能基准 / Perf Scroll Benchmark</strong><div class="bar"><div class="bar-fill"></div></div></div>
<div class="grid" id="grid"></div>
<script>
const grid = document.getElementById('grid');
const palettes = [
  ['#1d4ed8','#60a5fa','#eff6ff'],
  ['#15803d','#4ade80','#f0fdf4'],
  ['#b91c1c','#f87171','#fef2f2'],
  ['#7c3aed','#c084fc','#faf5ff'],
  ['#b45309','#fbbf24','#fffbeb'],
  ['#0f766e','#2dd4bf','#f0fdfa'],
];
function makeImg(i) {
  const [c1, c2, bg] = palettes[i % palettes.length];
  const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="480" height="160">'
    + '<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="' + c1 + '"/><stop offset="100%" stop-color="' + c2 + '"/></linearGradient></defs>'
    + '<rect width="480" height="160" fill="' + bg + '"/>'
    + '<rect x="14" y="14" width="200" height="132" rx="10" fill="url(#g)"/>'
    + '<circle cx="340" cy="80" r="52" fill="' + c2 + '" opacity="0.7"/>'
    + '<circle cx="395" cy="80" r="36" fill="' + c1 + '" opacity="0.8"/>'
    + '<text x="28" y="88" font-family="sans-serif" font-size="24" fill="#ffffff">Card #' + (i + 1) + ' 图像渲染</text></svg>';
  return 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg);
}
for (let i = 0; i < 60; i++) {
  const card = document.createElement('article');
  card.className = 'card';
  card.innerHTML = '<div class="card-head"><strong>第 ' + (i + 1) + ' 项：中文排版、图片与 CSS 动画卡片</strong><div class="spinner"></div></div>'
    + '<img class="thumb" src="' + makeImg(i) + '" alt="">'
    + '<p>远程桌面滚动与合成压力测试段落 0123456789：包含多行中英文混排、圆角阴影、渐变 SVG 图像与持续旋转的 CSS 动画元素，用于对比软件合成与 SwiftShader 合成的 CPU 占用与帧率。</p>'
    + '<div class="meta">Item ' + (i + 1) + ' · Status OK · browser-desktop</div>';
  grid.appendChild(card);
}
window.__raf = { running: false, stamps: [] };
window.startRaf = () => {
  window.__raf = { running: true, stamps: [] };
  const step = (ts) => {
    if (!window.__raf.running) return;
    window.__raf.stamps.push(ts);
    requestAnimationFrame(step);
  };
  requestAnimationFrame(step);
};
window.stopRaf = () => {
  window.__raf.running = false;
  const s = window.__raf.stamps;
  if (s.length < 2) return { frames: s.length, elapsed_ms: 0, fps: 0, p50_ms: 0, p95_ms: 0 };
  const deltas = [];
  for (let i = 1; i < s.length; i++) deltas.push(s[i] - s[i - 1]);
  deltas.sort((a, b) => a - b);
  const elapsed = s[s.length - 1] - s[0];
  return {
    frames: s.length - 1,
    elapsed_ms: Number(elapsed.toFixed(1)),
    fps: Number(((s.length - 1) * 1000 / elapsed).toFixed(2)),
    p50_ms: Number(deltas[Math.floor(deltas.length * 0.5)].toFixed(2)),
    p95_ms: Number(deltas[Math.min(deltas.length - 1, Math.floor(deltas.length * 0.95))].toFixed(2)),
    scrollY: Math.round(window.scrollY),
    maxScrollY: Math.max(0, document.documentElement.scrollHeight - window.innerHeight),
    dpr: window.devicePixelRatio,
    inner: [window.innerWidth, window.innerHeight],
  };
};
</script>`;
    const client = new CdpClient(await browserWs());
    await client.connect();
    try {
        const { targetId } = await client.call('Target.createTarget', {
            url: `data:text/html;charset=utf-8,${encodeURIComponent(html)}`,
        });
        await client.call('Target.activateTarget', { targetId });
        const { windowId } = await client.call('Browser.getWindowForTarget', { targetId });
        await client.call('Browser.setWindowBounds', { windowId, bounds: { windowState: 'maximized' } });
        writeFileSync(stateFile, JSON.stringify({ targetId }), { mode: 0o600 });
    } finally {
        client.close();
    }
} else if (mode === 'scroll') {
    const { targetId } = JSON.parse(readFileSync(stateFile, 'utf8'));
    const durationSec = Number(durationSecArg || 15);
    const pages = await (await fetch(`${base}/json/list`)).json();
    const page = pages.find((p) => p.id === targetId);
    if (!page) throw new Error(`target ${targetId} not found`);

    const client = new CdpClient(page.webSocketDebuggerUrl);
    await client.connect();
    try {
        const infoRes = await client.call('Runtime.evaluate', {
            returnByValue: true,
            expression: '({ w: innerWidth, h: innerHeight, dpr: devicePixelRatio, maxScroll: document.documentElement.scrollHeight - innerHeight })',
        });
        const info = infoRes.result.value;
        const cx = Math.max(100, Math.round(info.w / 2));
        const cy = Math.max(150, Math.round(info.h / 2));

        await client.call('Runtime.evaluate', { expression: 'window.scrollTo(0, 0); window.startRaf();' });
        const startWall = performance.now();
        const deadline = startWall + durationSec * 1000;
        let direction = -1;
        let gestures = 0;
        let totalScrollDelta = 0;

        while (performance.now() < deadline) {
            const posRes = await client.call('Runtime.evaluate', { returnByValue: true, expression: 'window.scrollY' });
            const y = posRes.result.value || 0;
            if (y >= info.maxScroll - 400) direction = 1;
            else if (y <= 200) direction = -1;
            const yDistance = direction * 650;
            await client.call('Input.synthesizeScrollGesture', {
                x: cx,
                y: cy,
                yDistance,
                speed: 900,
                gestureSourceType: 'mouse',
            });
            gestures++;
            totalScrollDelta += Math.abs(yDistance);
        }
        const elapsedWall = (performance.now() - startWall) / 1000;
        const rafRes = await client.call('Runtime.evaluate', { returnByValue: true, expression: 'window.stopRaf()' });
        const raf = rafRes.result.value;
        console.log(JSON.stringify({
            wall_seconds: Number(elapsedWall.toFixed(3)),
            gestures,
            total_scroll_px: totalScrollDelta,
            viewport: [info.w, info.h],
            dpr: info.dpr,
            raf,
        }));
    } finally {
        client.close();
    }
} else {
    const { targetId } = JSON.parse(readFileSync(stateFile, 'utf8'));
    const client = new CdpClient(await browserWs());
    await client.connect();
    try {
        await client.call('Target.closeTarget', { targetId });
    } finally {
        client.close();
    }
}
