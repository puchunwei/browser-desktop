// A static browser tab for comparing RDP text/chroma clarity across codecs.
import { readFileSync, writeFileSync } from 'node:fs';

const [mode, port, file] = process.argv.slice(2);
if (!['open', 'layout', 'close'].includes(mode) || !port || !file) {
    throw new Error('usage: text-target.mjs open|layout|close <cdp-port> <state-file>');
}
const base = `http://127.0.0.1:${port}`;

async function call(wsUrl, method, params = {}) {
    return new Promise((resolve, reject) => {
        const ws = new WebSocket(wsUrl);
        const timer = setTimeout(() => { ws.close(); reject(new Error('CDP timed out')); }, 10000);
        ws.onopen = () => ws.send(JSON.stringify({ id: 1, method, params }));
        ws.onmessage = ({ data }) => {
            const reply = JSON.parse(data);
            if (reply.id !== 1) return;
            clearTimeout(timer);
            ws.close();
            reply.error ? reject(new Error(reply.error.message)) : resolve(reply.result);
        };
        ws.onerror = () => { clearTimeout(timer); reject(new Error('CDP websocket failed')); };
    });
}

async function browserWs() {
    const { webSocketDebuggerUrl } = await (await fetch(`${base}/json/version`)).json();
    return webSocketDebuggerUrl;
}

if (mode === 'open') {
    const icons = (c1, c2, c3, c4) => `
      <div class="icons">
        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="${c1}" stroke-width="1.5"><circle cx="8" cy="8" r="6"/><path d="M5 8.2 7 10.2 11.2 6"/></svg>
        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="${c2}" stroke-width="1.5"><path d="M8 2.2 14 13.5H2Z"/><path d="M8 6.5v3.2M8 11.5h.01"/></svg>
        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="${c3}" stroke-width="1.5"><circle cx="7" cy="7" r="4.5"/><path d="m10.5 10.5 3.5 3.5"/></svg>
        <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="${c4}" stroke-width="1.5"><rect x="2" y="3" width="12" height="10" rx="1.5"/><path d="M2 6.5h12"/></svg>
        <span class="badge" style="border-color:${c1};color:${c1}">状态正常</span>
        <span class="badge" style="border-color:${c2};color:${c2}">告警 03</span>
        <span class="badge" style="border-color:${c3};color:${c3}">链接 OK</span>
      </div>`;

    const html = `<!doctype html>
<meta charset="utf-8">
<title>RDP text clarity target</title>
<style>
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden;
    font-family: sans-serif; caret-color: transparent; user-select: none;
  }
  .grid {
    display: grid; grid-template-columns: 1fr 1fr; width: 100%; height: 100%;
  }
  .panel { padding: 18px 22px; display: flex; flex-direction: column; gap: 10px; }
  .light { background: #ffffff; color: #111111; }
  .dark  { background: #14181f; color: #f1f5f9; }
  .title { font-size: 16px; font-weight: 600; letter-spacing: 0.2px; }
  .s12 { font-size: 12px; line-height: 1.5; }
  .s14 { font-size: 14px; line-height: 1.5; }
  .s16 { font-size: 16px; line-height: 1.5; }
  .color-block { padding: 8px 10px; border: 1px solid currentColor; display: flex; flex-direction: column; gap: 6px; }
  .light .color-block { border-color: #d0d7de; background: #ffffff; }
  .dark  .color-block { border-color: #30363d; background: #14181f; }
  .red-l   { color: #d92027; }
  .blue-l  { color: #1558d6; }
  .green-l { color: #137333; }
  .red-d   { color: #ff4d4f; }
  .blue-d  { color: #40a9ff; }
  .green-d { color: #52c41a; }
  .rules { display: flex; flex-direction: column; gap: 5px; padding: 4px 0; }
  .line { height: 1px; width: 100%; }
  .vgrid { display: flex; gap: 12px; align-items: center; height: 22px; }
  .vline { width: 1px; height: 20px; }
  .icons { display: flex; align-items: center; gap: 10px; font-size: 12px; }
  .badge { border: 1px solid; padding: 1px 6px; border-radius: 3px; font-size: 12px; }
</style>
<div class="grid">
  <section id="panel-light" class="panel light">
    <div class="title">浅色背景清晰度基准 / Light Panel 100%</div>
    <div class="s12">12px 中文细笔画测试：繁體與简体、编码、渲染、边缘锐度 0123456789 ABCDEFG abcdefg</div>
    <div class="s14">14px 中文正文测试：远程桌面编码对比，细线条与数字 0123456789 Quick brown fox</div>
    <div class="s16">16px 标题与混排：browser-desktop 清晰度验证 2026-12-02 98.76%</div>
    <div id="color-light" class="color-block">
      <div class="s12 red-l">12px 红色告警：连接超时重试 3 次 / ERROR 404 Connection reset 0123456789</div>
      <div class="s14 blue-l">14px 蓝色链接：https://example.org/docs/clarity-guide 查看详细配置 2026</div>
      <div class="s16 green-l">16px 绿色状态：服务运行正常 Healthy 100% RFX Progressive 4:4:4</div>
      <div class="s12">
        <span class="red-l">红字细笔画</span> · <span class="blue-l">蓝字超链接</span> · <span class="green-l">绿字已通过</span> ·
        <span class="red-l">ERR</span>/<span class="blue-l">INFO</span>/<span class="green-l">OK</span> 12345
      </div>
    </div>
    <div class="rules">
      <div class="line" style="background:#111111"></div>
      <div class="line" style="background:#d92027"></div>
      <div class="line" style="background:#1558d6"></div>
      <div class="line" style="background:#137333"></div>
    </div>
    <div class="vgrid">
      <span class="s12">1px 竖线：</span>
      <div class="vline" style="background:#111111"></div>
      <div class="vline" style="background:#d92027"></div>
      <div class="vline" style="background:#1558d6"></div>
      <div class="vline" style="background:#137333"></div>
      <span class="s12">表格边框与细分割线对比 | 0123456789</span>
    </div>
    ${icons('#137333', '#d92027', '#1558d6', '#111111')}
  </section>
  <section id="panel-dark" class="panel dark">
    <div class="title">深色背景清晰度基准 / Dark Panel 100%</div>
    <div class="s12">12px 中文细笔画测试：繁體與简体、编码、渲染、边缘锐度 0123456789 ABCDEFG abcdefg</div>
    <div class="s14">14px 中文正文测试：远程桌面编码对比，细线条与数字 0123456789 Quick brown fox</div>
    <div class="s16">16px 标题与混排：browser-desktop 清晰度验证 2026-12-02 98.76%</div>
    <div id="color-dark" class="color-block">
      <div class="s12 red-d">12px 红色告警：连接超时重试 3 次 / ERROR 404 Connection reset 0123456789</div>
      <div class="s14 blue-d">14px 蓝色链接：https://example.org/docs/clarity-guide 查看详细配置 2026</div>
      <div class="s16 green-d">16px 绿色状态：服务运行正常 Healthy 100% RFX Progressive 4:4:4</div>
      <div class="s12">
        <span class="red-d">红字细笔画</span> · <span class="blue-d">蓝字超链接</span> · <span class="green-d">绿字已通过</span> ·
        <span class="red-d">ERR</span>/<span class="blue-d">INFO</span>/<span class="green-d">OK</span> 12345
      </div>
    </div>
    <div class="rules">
      <div class="line" style="background:#f1f5f9"></div>
      <div class="line" style="background:#ff4d4f"></div>
      <div class="line" style="background:#40a9ff"></div>
      <div class="line" style="background:#52c41a"></div>
    </div>
    <div class="vgrid">
      <span class="s12">1px 竖线：</span>
      <div class="vline" style="background:#f1f5f9"></div>
      <div class="vline" style="background:#ff4d4f"></div>
      <div class="vline" style="background:#40a9ff"></div>
      <div class="vline" style="background:#52c41a"></div>
      <span class="s12">表格边框与细分割线对比 | 0123456789</span>
    </div>
    ${icons('#52c41a', '#ff4d4f', '#40a9ff', '#f1f5f9')}
  </section>
</div>`;

    const ws = await browserWs();
    const { targetId } = await call(ws, 'Target.createTarget', {
        url: `data:text/html;charset=utf-8,${encodeURIComponent(html)}`,
    });
    await call(ws, 'Target.activateTarget', { targetId });
    const { windowId } = await call(ws, 'Browser.getWindowForTarget', { targetId });
    await call(ws, 'Browser.setWindowBounds', { windowId, bounds: { windowState: 'maximized' } });
    writeFileSync(file, JSON.stringify({ targetId }), { mode: 0o600 });
} else if (mode === 'layout') {
    const { targetId } = JSON.parse(readFileSync(file, 'utf8'));
    const pages = await (await fetch(`${base}/json/list`)).json();
    const page = pages.find((p) => p.id === targetId);
    if (!page) throw new Error(`target ${targetId} not found`);
    const reply = await call(page.webSocketDebuggerUrl, 'Runtime.evaluate', {
        returnByValue: true,
        expression: `(() => {
            const box = (id) => {
                const r = document.getElementById(id).getBoundingClientRect();
                return [Math.round(r.left), Math.round(r.top), Math.round(r.right), Math.round(r.bottom)];
            };
            return {
                dpr: window.devicePixelRatio,
                inner: [window.innerWidth, window.innerHeight],
                outer: [window.outerWidth, window.outerHeight],
                chromeTop: window.outerHeight - window.innerHeight,
                lightPanel: box('panel-light'),
                darkPanel: box('panel-dark'),
                colorLight: box('color-light'),
                colorDark: box('color-dark'),
            };
        })()`,
    });
    if (reply.exceptionDetails) throw new Error(JSON.stringify(reply.exceptionDetails));
    console.log(JSON.stringify(reply.result.value));
} else {
    const { targetId } = JSON.parse(readFileSync(file, 'utf8'));
    const result = await call(await browserWs(), 'Target.closeTarget', { targetId });
    if (!result.success) throw new Error('could not close the text target tab');
}
