# Changelog

## Unreleased

- 新增环境变量 `RDP_CODEC`（默认 `rfx`，可选 `h264`）：默认将 `/etc/xrdp/gfx.toml`
  编码顺序设为 `[ "RFX", "H.264" ]`（所有 GFX 客户端均走 RFX Progressive 4:4:4，不会自动切到 H.264）；
  `RDP_CODEC=h264` 时设为 H.264 优先并将 `[x264.default]` 调为 `veryfast`/`high`、
  `[x264.wan]` 放宽至 `vbv_max_bitrate = 30000` / `vbv_buffer_size = 3000`，不支持 H.264 的 GFX 客户端回退 RFX。
  1280×720@100% 静态文字对比中，`rfx`（LAN）视口平均绝对 RGB 误差 `1.22`、彩色文字区域 `2.17`（>16 占 `2.18%`），
  显著低于旧默认 AVC420（`2.51` / `4.79`，`14.14%`）及 `RDP_CODEC=h264`（`2.66` / `5.09`，`15.02%`）。
- 显式统一 XSettings 与 fontconfig 字体渲染配置（`antialias=1`、`hinting=1`、`hintstyle=hintslight`、
  `rgba=none`、`lcdfilter=lcdnone`），安装 `fonts-noto-core` 并设置 `sans-serif` 优先 `Noto Sans`、
  中文回退 `Noto Sans CJK SC`（镜像体积增加约 `47.5 MiB`）。
- Chrome 启动参数增加 `--disable-gpu-compositing`（保留 SwiftShader 供 WebGL/WebGL2 使用）：
  15 秒连续滚动实测中，1280×720@100% Chrome 总 CPU 时间从 `65.91s`/`67.29s` 降至 `6.13s`（`50.0 fps`），
  2560×1440@200% 从 `66.49s`/`57.23s` 降至 `16.56s`（`14.6`/`15.7 fps` → `50.0 fps`），WebGL2 实测绘制与像素读回通过。

## 155.0.8059.84-20261027

- 修复传统 32 位 RDP 位图通路的大尺寸画面错色：Retina 客户端请求超过
  4096 像素宽的桌面时，先分块再压缩，保留原始分辨率。
- 新增真实客户端回归，覆盖 1280、3840、4096、6016、8192 像素宽的画面与
  鼠标点击，以及启用和关闭位图压缩两种情况；纳入 CI 和发布验收。

## 155.0.8059.84-20261020

- 新增 `RDP_PASSWORD`：可在 Compose 中直接设置 RDP 密码，与 `RDP_PASSWORD_FILE` 二选一。
  密码不进日志，也不传给浏览器进程。
- 部署示例合并为仓库根目录的单个 `compose.yaml`（含用户名、密码与全部必需参数），
  直接引用仓库内 `seccomp/chrome.json`；删除 `examples/compose.yml` 与 `examples/.env.example`。
- 内置拼音输入法（ibus-libpinyin）：电脑键盘客户端（如 Jump Desktop）默认英文，Shift 切换中文；
  xrdp Unicode 引擎改为收到 Unicode 字符时才接管，手机输入不变（`lazy-unicode-engine.patch`）。

## 155.0.8059.84-20261019

- 首个公开镜像：Google Chrome 155.0.8059.84，xrdp 0.10.6.1（Unicode 输入、光标、旋转补丁）。
- 运行时配置桌面账号；首次启动生成 RDP 密码与 TLS 证书；缺少必需运行参数时拒绝启动。
- 附带 Chrome seccomp 配置；不可用时以 `--no-sandbox` 运行并警告。
