// Verify SystemInfo.getInfo WebGL status and real WebGL2 shader draw + readPixels.
import { writeFileSync } from 'node:fs';

const [port, outFile] = process.argv.slice(2);
if (!port) throw new Error('usage: webgl-check.mjs <cdp-port> [output-json]');
const base = `http://127.0.0.1:${port}`;

async function cdpCall(wsUrl, method, params = {}) {
    return new Promise((resolve, reject) => {
        const ws = new WebSocket(wsUrl);
        const timer = setTimeout(() => { ws.close(); reject(new Error(`${method} timed out`)); }, 15000);
        ws.onopen = () => ws.send(JSON.stringify({ id: 1, method, params }));
        ws.onmessage = ({ data }) => {
            const reply = JSON.parse(data);
            if (reply.id !== 1) return;
            clearTimeout(timer);
            ws.close();
            reply.error ? reject(new Error(reply.error.message)) : resolve(reply.result);
        };
        ws.onerror = () => { clearTimeout(timer); reject(new Error(`CDP ws error on ${method}`)); };
    });
}

const { webSocketDebuggerUrl } = await (await fetch(`${base}/json/version`)).json();
const sysInfo = await cdpCall(webSocketDebuggerUrl, 'SystemInfo.getInfo');
const featureStatus = sysInfo?.gpu?.featureStatus || {};

const html = `<!doctype html><meta charset="utf-8"><title>WebGL2 verification</title>
<canvas id="c" width="128" height="128"></canvas>`;

const { targetId } = await cdpCall(webSocketDebuggerUrl, 'Target.createTarget', {
    url: `data:text/html;charset=utf-8,${encodeURIComponent(html)}`,
});
try {
    await cdpCall(webSocketDebuggerUrl, 'Target.activateTarget', { targetId });
    await new Promise((r) => setTimeout(r, 500));
    const pages = await (await fetch(`${base}/json/list`)).json();
    const page = pages.find((p) => p.id === targetId);
    if (!page) throw new Error('WebGL test page target not found');

    const evalRes = await cdpCall(page.webSocketDebuggerUrl, 'Runtime.evaluate', {
        returnByValue: true,
        expression: `(() => {
            const canvas = document.getElementById('c');
            const gl = canvas.getContext('webgl2', { preserveDrawingBuffer: true });
            if (!gl) return { ok: false, error: 'webgl2 context is null' };
            const vsSrc = '#version 300 es\\n in vec2 pos; void main(){ gl_Position = vec4(pos, 0.0, 1.0); }';
            const fsSrc = '#version 300 es\\n precision mediump float; out vec4 outColor; void main(){ outColor = vec4(0.8, 0.2, 0.4, 1.0); }';
            const compile = (type, src) => {
                const s = gl.createShader(type);
                gl.shaderSource(s, src);
                gl.compileShader(s);
                if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s));
                return s;
            };
            const prog = gl.createProgram();
            gl.attachShader(prog, compile(gl.VERTEX_SHADER, vsSrc));
            gl.attachShader(prog, compile(gl.FRAGMENT_SHADER, fsSrc));
            gl.linkProgram(prog);
            if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(prog));
            const buf = gl.createBuffer();
            gl.bindBuffer(gl.ARRAY_BUFFER, buf);
            gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
            const loc = gl.getAttribLocation(prog, 'pos');
            gl.enableVertexAttribArray(loc);
            gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
            gl.viewport(0, 0, 128, 128);
            gl.clearColor(0.0, 0.0, 0.0, 1.0);
            gl.clear(gl.COLOR_BUFFER_BIT);
            gl.useProgram(prog);
            gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
            gl.finish();
            const px = new Uint8Array(4);
            gl.readPixels(64, 64, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, px);
            return {
                ok: true,
                renderer: gl.getParameter(gl.RENDERER),
                vendor: gl.getParameter(gl.VENDOR),
                version: gl.getParameter(gl.VERSION),
                pixel: Array.from(px),
                expected: [204, 51, 102, 255],
            };
        })()`,
    });
    if (evalRes.exceptionDetails) {
        throw new Error('WebGL2 evaluation threw: ' + JSON.stringify(evalRes.exceptionDetails));
    }
    const draw = evalRes.result.value;
    const colorOk = draw.ok && draw.pixel.every((v, i) => Math.abs(v - draw.expected[i]) <= 2);
    const webglEnabled = typeof featureStatus.webgl === 'string' && featureStatus.webgl.startsWith('enabled');
    const result = {
        featureStatus: {
            webgl: featureStatus.webgl,
            gpu_compositing: featureStatus.gpu_compositing,
            rasterization: featureStatus.rasterization,
        },
        webgl2_draw: draw,
        color_ok: colorOk,
        webgl_enabled: webglEnabled,
        passed: Boolean(webglEnabled && colorOk),
    };
    const json = JSON.stringify(result);
    if (outFile) writeFileSync(outFile, json + '\n', { mode: 0o600 });
    console.log(json);
    if (!result.passed) process.exit(1);
} finally {
    await cdpCall(webSocketDebuggerUrl, 'Target.closeTarget', { targetId }).catch(() => {});
}
