# Changelog

## Unreleased

- 镜像内置未配置的 Whistle 2.10.16（Node.js 24.14.0）本地代理：
  - `supervisord` 以桌面用户常驻 `/entrypoint.sh whistle`，默认仅监听 `127.0.0.1:8899`；规则、上游和证书不随镜像预置，全部保存在 `/data/whistle`（`WHISTLE_DATA_DIR`），由用户通过 `http://127.0.0.1:8899/` 管理或通过卷挂载导入。
  - 新增 `WHISTLE_PORT`、`WHISTLE_BIND_ADDRESS`、`WHISTLE_DATA_DIR` 环境变量；healthcheck 增加 Whistle 回环探活。
  - 镜像隐私扫描允许 npm 包 whistle 上游公开的 `assets/emudhra.pem` 兼容样例密钥；安装完成后移除镜像运行时不需要的 npm/corepack（其自带文档含私钥示例文本）。
- 构建修复：forky 已将 xrdp 升级到 0.10.7-1，改为从 snapshot.debian.org 安装并校验固定 SHA256 的 `xrdp 0.10.6.1-3`，保持与已打补丁的 0.10.6.1 源码一致。

## 157.0.8103.38-20261205

- 分层内存治理与资源保护：
  - 启动时写入 Chrome 推荐策略启用 Memory Saver（`BROWSER_MEMORY_SAVER`，默认 `balanced`，可通过 `chrome://settings/performance` 覆盖）。
  - 增加磁盘缓存上限（`BROWSER_DISK_CACHE_SIZE_MB`，默认 `512`）与单渲染进程 V8 堆上限（`BROWSER_MAX_OLD_SPACE_SIZE_MB`，默认 `2048`）。
  - 新增非特权 `memory-guard.py` 守护（`BROWSER_MEMORY_GUARD=auto`），读取 cgroup v1/v2 非可回收内存占比并依次发送 Chrome 原生 CDP 内存压力通知及在紧急水位平滑重建膨胀的 SwiftShader GPU 进程（不关闭任何标签页）。
  - `compose.yaml` 默认增加 `pids_limit: 4096` 与 `json-file` 日志轮转。
- 安全与生命周期加固：
  - `load_display()` 改用严格键值校验解析 `/run/browser-desktop/session`，消除 shell `source` 提权路径。
  - 优雅停机期间 `sesman` 与 `session` 等待 Chrome 完成 CDP `Browser.close` 写盘后再退出；Chrome 启动前清理陈旧 `Singleton*` 锁文件，`Default/Preferences` 降权原子写入。
  - 通过 `setpriv` 对 `browser`、`cdp`、`display-scale` 进程直接降权；回环模式下 Chrome 直绑 `CDP_PORT`（不再额外监听 `9223`），非回环 `socat` 以桌面用户身份运行并限制 `max-children=64`。
  - 健康检查改为查询 `/proc/net/tcp{,6}` `LISTEN` 状态并校验 `xrdp`/`xrdp-sesman`/`ibus-daemon`/`xrdp-chansrv` 与 `display-scale`，消除每 30s 裸连导致的 `xrdp.log` 报错刷屏；为 Chrome 提供独立会话 D-Bus 消除 stderr 刷屏。
- 输入法与桌面比例：
  - 新增 `unicode-ready-and-threading.patch`：在 `chansrv` 频道线程启动时预初始化 IBus（消除首次连接首轮中文输入竞态），将 IBus 文本提交派发回 GLib 主循环线程（引擎切换保留在频道线程以避免 D-Bus 死锁），并将失焦等待收敛为有限探测与冷却。
  - 在 `ibus-session.sh` 内轻量守护 `ibus-daemon`；将 `tests/unicode-routing.py` 纳入 `Dockerfile` 构建门禁。
  - `display-scale.py` 在 `/run/browser-desktop/session` 变化或 X11 连续不可达时自动重启重绑，健康期间缓存 X11 探测（5s），并新增断线缩放宽限期（`DISPLAY_SCALE_DISCONNECT_GRACE_SEC=20`）。
- 安装脚本与 CI：
  - `install.sh` 拒绝含换行符的密码、通过环境变量而非命令行参数传递凭据、使用 JSON 转义写入并以 `0600` 权限保存 `compose.yaml`。
  - CI/Release 工作流补齐内存守护、入口安全、`install.sh` 与可抛弃清理夹具测试。

## 157.0.8103.38-20261202

- 新增环境变量 `RDP_CODEC`（默认 `rfx`，可选 `h264`）：默认将 `/etc/xrdp/gfx.toml`
  编码顺序设为 `[ "RFX", "H.264" ]`（所有 GFX 客户端均走 RFX Progressive 4:4:4，不会自动切到 H.264）；
  `RDP_CODEC=h264` 时设为 H.264 优先并将 `[x264.default]` 调为 `veryfast`/`high`、
  `[x264.wan]` 放宽至 `vbv_max_bitrate = 30000` / `vbv_buffer_size = 3000`，不支持 H.264 的 GFX 客户端回退 RFX。
  1280×720@100% 静态文字对比中，同源像素下 `rfx`（LAN）视口平均绝对 RGB 误差 `1.22`、彩色文字区域 `2.17`（>16 占 `2.18%`），
  显著低于 `RDP_CODEC=h264`（`2.66` / `5.09`，`15.02%`）及旧镜像基线 AVC420（`2.51` / `4.79`，`14.14%`）；
  但客户端上报 WAN（`lq` 量化表）时 `rfx_wan` 彩色文字误差为 `4.85`，优势基本消失；RFX 也会增加 `xrdp` 进程 CPU 占用。
- 显式固定 XSettings 与 fontconfig 渲染参数（`antialias=1`、`hinting=1`、`hintstyle=hintslight`、
  `rgba=none`、`lcdfilter=lcdnone`）：因 Debian 基础镜像已默认生效 `hintslight`/`none`/`antialias`，
  这些设置主要起防御作用；实际字形变化来自安装 `fonts-noto-core`（镜像净增约 `47.5 MiB`）将西文 `sans-serif`
  由 `DejaVu Sans` 替换为 `Noto Sans`（中文回退 `Noto Sans CJK SC`），字体替换本身的清晰度效果未单独测量。
- Chrome 启动参数增加 `--disable-gpu-compositing`（保留 SwiftShader 供 WebGL/WebGL2 使用）：
  - 连续滚动实测（FreeRDP 在线）：1280×720@100% 每滚动 1000 px 的 Chrome CPU 从 `5.398 s`（`main`）/ `5.421 s`（RFX 改前）
    降至 `0.547 s`，页内 rAF 因跟随 `xrandr` 实测 `50.00 Hz` 刷新率从 `57.95–59.81 fps` 降至 `50.00 fps`，
    客户端实收帧率为 `20.57` / `22.70` → `21.40 fps`；2560×1440@200% 每滚动 1000 px 的 Chrome CPU 从 `5.987 s` / `5.846 s`
    降至 `1.368 s`，页内 rAF 从 `14.95` / `15.49 fps` 升至 `50.00 fps`，客户端实收帧率从 `5.13` / `7.00` 升至 `7.37 fps`。
  - 持续重绘 WebGL2（全屏 200 三角形纹理动画，15 s）：1280×720 Chrome CPU 从 `92.37 s` 降至 `46.11 s`（客户端实收 `20.26 → 20.66 fps`）；
    2560×1440 Chrome CPU 从 `70.56 s` 降至 `65.21 s`，页内 rAF 从 `13.28` 升至 `21.96 fps`（客户端实收 `5.47 → 5.41 fps`）。
- 修正 `tests/rdp-client/rotation-client.py` 的 `basic` 旋转用例省略全部 `gfx` 参数，确保真实覆盖传统位图路径并在 `verify.sh` 断言无 GFX 协商。
## 157.0.8103.38-20261105

- 将内置 Google Chrome 升级到 157.0.8103.38，并固定官方 deb 包的 SHA-256 校验值。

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
