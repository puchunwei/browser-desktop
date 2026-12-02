// Continuous full-viewport WebGL2 animation benchmark (200 animated textured triangles
// redrawn on every requestAnimationFrame, offline) for measuring WebGL performance with
// and without --disable-gpu-compositing.
import { readFileSync, writeFileSync } from 'node:fs';

const [mode, port, stateFile, durationSecArg] = process.argv.slice(2);
if (!['open', 'run', 'close'].includes(mode) || !port || !stateFile) {
    throw new Error('usage: perf-webgl.mjs open|run|close <cdp-port> <state-file> [duration-sec]');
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
    const html = `<!doctype html><meta charset="utf-8"><title>Perf WebGL2 benchmark</title>
<style>html,body,canvas{margin:0;padding:0;width:100%;height:100%;overflow:hidden;display:block;background:#0b1020}</style>
<canvas id="gl"></canvas>
<script>
const canvas = document.getElementById('gl');
const gl = canvas.getContext('webgl2', { antialias: false, alpha: false });
if (!gl) throw new Error('webgl2 unavailable');

function resize() {
  const dpr = window.devicePixelRatio || 1;
  const w = Math.max(1, Math.round(window.innerWidth * dpr));
  const h = Math.max(1, Math.round(window.innerHeight * dpr));
  if (canvas.width !== w || canvas.height !== h) {
    canvas.width = w;
    canvas.height = h;
    gl.viewport(0, 0, w, h);
  }
}
window.addEventListener('resize', resize);
resize();

const vsSrc = \`#version 300 es
in vec2 a_pos;
in vec2 a_uv;
in vec3 a_color;
in float a_phase;
uniform float u_time;
out vec2 v_uv;
out vec3 v_color;
void main() {
  float a = u_time * 1.4 + a_phase;
  vec2 offset = vec2(sin(a) * 0.08, cos(a * 0.85) * 0.08);
  gl_Position = vec4(a_pos + offset, 0.0, 1.0);
  v_uv = a_uv + vec2(fract(u_time * 0.25), fract(u_time * 0.17));
  v_color = a_color;
}\`;

const fsSrc = \`#version 300 es
precision mediump float;
uniform sampler2D u_tex;
in vec2 v_uv;
in vec3 v_color;
out vec4 outColor;
void main() {
  vec4 tex = texture(u_tex, v_uv);
  outColor = vec4(mix(v_color, tex.rgb, 0.45), 1.0);
}\`;

function compile(type, src) {
  const s = gl.createShader(type);
  gl.shaderSource(s, src);
  gl.compileShader(s);
  if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s));
  return s;
}
const prog = gl.createProgram();
gl.attachShader(prog, compile(gl.VERTEX_SHADER, vsSrc));
gl.attachShader(prog, compile(gl.FRAGMENT_SHADER, fsSrc));
gl.linkProgram(prog);
if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(prog));
gl.useProgram(prog);

// Procedural 256x256 RGBA checkerboard/gradient texture (no network).
const texSize = 256;
const texData = new Uint8Array(texSize * texSize * 4);
for (let y = 0; y < texSize; y++) {
  for (let x = 0; x < texSize; x++) {
    const idx = (y * texSize + x) * 4;
    const checker = ((x >> 4) ^ (y >> 4)) & 1;
    texData[idx] = checker ? (x & 255) : 40;
    texData[idx + 1] = checker ? (y & 255) : 180;
    texData[idx + 2] = checker ? 220 : ((x + y) & 255);
    texData[idx + 3] = 255;
  }
}
const tex = gl.createTexture();
gl.activeTexture(gl.TEXTURE0);
gl.bindTexture(gl.TEXTURE_2D, tex);
gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, texSize, texSize, 0, gl.RGBA, gl.UNSIGNED_BYTE, texData);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.REPEAT);
gl.uniform1i(gl.getUniformLocation(prog, 'u_tex'), 0);

// 200 triangles covering the viewport (8 floats per vertex: x, y, u, v, r, g, b, phase).
const TRI_COUNT = 200;
const strideFloats = 8;
const verts = new Float32Array(TRI_COUNT * 3 * strideFloats);
let ptr = 0;
for (let i = 0; i < TRI_COUNT; i++) {
  const gx = (i % 20) / 10.0 - 0.95;
  const gy = Math.floor(i / 20) / 5.0 - 0.90;
  const r = 0.25 + 0.7 * ((i * 37) % 100) / 100;
  const g = 0.25 + 0.7 * ((i * 61) % 100) / 100;
  const b = 0.25 + 0.7 * ((i * 89) % 100) / 100;
  const phase = i * 0.31;
  const pts = [
    [gx, gy + 0.14, 0, 1],
    [gx - 0.08, gy - 0.08, 0, 0],
    [gx + 0.08, gy - 0.08, 1, 0],
  ];
  for (const [x, y, u, v] of pts) {
    verts[ptr++] = x; verts[ptr++] = y;
    verts[ptr++] = u; verts[ptr++] = v;
    verts[ptr++] = r; verts[ptr++] = g; verts[ptr++] = b;
    verts[ptr++] = phase;
  }
}
const vbo = gl.createBuffer();
gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
gl.bufferData(gl.ARRAY_BUFFER, verts, gl.STATIC_DRAW);
const stride = strideFloats * 4;
const bindAttr = (name, size, offset) => {
  const loc = gl.getAttribLocation(prog, name);
  gl.enableVertexAttribArray(loc);
  gl.vertexAttribPointer(loc, size, gl.FLOAT, false, stride, offset * 4);
};
bindAttr('a_pos', 2, 0);
bindAttr('a_uv', 2, 2);
bindAttr('a_color', 3, 4);
bindAttr('a_phase', 1, 7);

const uTime = gl.getUniformLocation(prog, 'u_time');
window.__webglBench = { recording: false, stamps: [], draws: 0, renderer: gl.getParameter(gl.RENDERER) };

function frame(ts) {
  resize();
  const t = ts * 0.001;
  gl.clearColor(0.06 + 0.04 * Math.sin(t), 0.09, 0.16 + 0.04 * Math.cos(t), 1.0);
  gl.clear(gl.COLOR_BUFFER_BIT);
  gl.uniform1f(uTime, t);
  gl.drawArrays(gl.TRIANGLES, 0, TRI_COUNT * 3);
  if (window.__webglBench.recording) {
    window.__webglBench.stamps.push(ts);
    window.__webglBench.draws++;
  }
  requestAnimationFrame(frame);
}
requestAnimationFrame(frame);

window.startWebglMeasure = () => {
  window.__webglBench.stamps = [];
  window.__webglBench.draws = 0;
  window.__webglBench.recording = true;
};
window.stopWebglMeasure = () => {
  window.__webglBench.recording = false;
  const s = window.__webglBench.stamps;
  if (s.length < 2) {
    return { frames: s.length, draws: window.__webglBench.draws, elapsed_ms: 0, fps: 0, p50_ms: 0, p95_ms: 0,
             canvas: [canvas.width, canvas.height], dpr: window.devicePixelRatio, renderer: window.__webglBench.renderer };
  }
  const deltas = [];
  for (let i = 1; i < s.length; i++) deltas.push(s[i] - s[i - 1]);
  deltas.sort((a, b) => a - b);
  const elapsed = s[s.length - 1] - s[0];
  return {
    frames: s.length - 1,
    draws: window.__webglBench.draws,
    elapsed_ms: Number(elapsed.toFixed(1)),
    fps: Number(((s.length - 1) * 1000 / elapsed).toFixed(2)),
    p50_ms: Number(deltas[Math.floor(deltas.length * 0.5)].toFixed(2)),
    p95_ms: Number(deltas[Math.min(deltas.length - 1, Math.floor(deltas.length * 0.95))].toFixed(2)),
    canvas: [canvas.width, canvas.height],
    viewport: [window.innerWidth, window.innerHeight],
    dpr: window.devicePixelRatio,
    renderer: window.__webglBench.renderer,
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
} else if (mode === 'run') {
    const { targetId } = JSON.parse(readFileSync(stateFile, 'utf8'));
    const durationSec = Number(durationSecArg || 15);
    const pages = await (await fetch(`${base}/json/list`)).json();
    const page = pages.find((p) => p.id === targetId);
    if (!page) throw new Error(`target ${targetId} not found`);

    const client = new CdpClient(page.webSocketDebuggerUrl);
    await client.connect();
    try {
        await client.call('Runtime.evaluate', { expression: 'window.startWebglMeasure()' });
        const startWall = performance.now();
        await new Promise((r) => setTimeout(r, durationSec * 1000));
        const elapsedWall = (performance.now() - startWall) / 1000;
        const res = await client.call('Runtime.evaluate', { returnByValue: true, expression: 'window.stopWebglMeasure()' });
        const raf = res.result.value;
        console.log(JSON.stringify({
            wall_seconds: Number(elapsedWall.toFixed(3)),
            dpr: raf.dpr,
            viewport: raf.viewport,
            canvas: raf.canvas,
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
