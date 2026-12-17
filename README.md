# browser-desktop

常驻的 Google Chrome 桌面，通过 RDP 远程使用。断开连接后浏览器和标签页继续运行，
再次连接回到同一画面；屏幕分辨率跟随客户端，支持手机横竖屏切换，手机与电脑键盘都能输入中文。
同机程序可以通过 Chrome DevTools Protocol（CDP）操作同一个浏览器。

- 镜像：`ghcr.io/puchunwei/browser-desktop`，仅 linux/amd64（仅在 Linux AMD64 上验证）。
- 一个实例只给一个受信任的人使用。需要多人时，每人一个独立实例和数据卷。
- 镜像内含未修改的 Google Chrome。**使用本镜像即表示接受 [Google Chrome 服务条款](https://www.google.com/chrome/terms/)。**
- 其他第三方组件及许可见镜像内 `/usr/share/doc/browser-desktop/NOTICE`。

[English](README.en.md) · [安全说明](SECURITY.md) · [变更记录](CHANGELOG.md)

## 快速开始

一条命令，不需要先克隆仓库或手动编辑文件：

```bash
curl -fsSL https://raw.githubusercontent.com/puchunwei/browser-desktop/main/install.sh | bash
```

脚本会下载 `compose.yaml` 和它引用的 `seccomp/chrome.json`，生成一个随机密码并启动容器，
最后打印用户名、密码和端口。用 RDP 客户端（Windows App / Microsoft Remote Desktop / Jump Desktop / FreeRDP 等）
连接打印出来的端口即可。

想自己指定用户名和密码，或者装到别的目录：

```bash
DESKTOP_USER=alice RDP_PASSWORD='自己的密码，至少20个字符不含冒号' BROWSER_DESKTOP_DIR=my-browser \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/puchunwei/browser-desktop/main/install.sh)"
```

脚本只下载和运行这两个公开文件，不会收集任何信息；内容可以在执行前自己看一眼：
[`install.sh`](install.sh)。

### 克隆仓库手动安装

想先看一眼配置，或者要自己改 `compose.yaml` 的，克隆仓库后所有配置都在根目录这一个文件里：

```bash
git clone https://github.com/puchunwei/browser-desktop.git && cd browser-desktop
vi compose.yaml        # 改 DESKTOP_USER 与 RDP_PASSWORD（至少 20 个字符，不含冒号）
docker compose up -d
docker compose logs browser-desktop | grep 'RDP TLS certificate SHA256'   # 证书指纹，首次连接时核对
```

不想克隆仓库时，下载 `compose.yaml` 和它引用的 `seccomp/chrome.json` 两个文件即可：

```bash
mkdir -p browser-desktop/seccomp && cd browser-desktop
curl -fsSLO https://raw.githubusercontent.com/puchunwei/browser-desktop/main/compose.yaml
curl -fsSL https://raw.githubusercontent.com/puchunwei/browser-desktop/main/seccomp/chrome.json -o seccomp/chrome.json
```

  `compose.yaml` 里标明必需的 `shm_size`、`tmpfs` 不要删除，缺少时容器拒绝启动；
`pids_limit: 4096` 与 `logging` 轮转用于防止线程与日志无限膨胀（如需限制总内存，可取消注释 `mem_limit` / `memswap_limit`）；
`security_opt` 让 Chrome 启用自身沙箱，缺少时以 `--no-sandbox` 运行并在日志中警告；
`stop_grace_period: 30s` 让 Chrome 停止前写盘，Docker 默认 10 秒可能丢失 Cookie。

## 等价的 docker run

在仓库目录中执行（`seccomp/chrome.json` 也可以从镜像导出：
`docker run --rm --entrypoint cat ghcr.io/puchunwei/browser-desktop:latest /usr/share/browser-desktop/chrome-seccomp.json > chrome.json`）：

```bash
docker run -d --name browser-desktop \
  --shm-size 2g --stop-timeout 30 \
  --tmpfs /run/xrdp:rw,nosuid,nodev,size=16m,mode=0755 \
  --security-opt seccomp="$PWD/seccomp/chrome.json" \
  -e DESKTOP_USER=browser -e RDP_PASSWORD='至少20个字符的密码' \
  -p 3389:3389 -v browser-desktop-data:/data \
  --restart unless-stopped ghcr.io/puchunwei/browser-desktop:latest
```

## 配置

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `DESKTOP_USER` | `browser` | RDP 登录名，也是运行 Chrome 的账号 |
| `RDP_PORT` / `RDP_BIND_ADDRESS` | `3389` / `0.0.0.0` | 容器内 RDP 监听 |
| `RDP_CODEC` | `rfx` | GFX 编码顺序：`rfx`（默认）让所有 GFX 客户端走 RFX Progressive（4:4:4），文字色差更低、滚动和视频带宽更高，不会自动切到 H.264；`h264` 优先走 H.264 4:2:0（更省带宽，适合蜂窝网络或常看视频，彩色文字有色边），不支持 H.264 的 GFX 客户端回退到 RFX；非 GFX 客户端两种模式下都用传统 RDP 位图。客户端显示 RFX 有问题时改用 `h264` |
| `RDP_PASSWORD` | 空 | RDP 密码，至少 20 个字符且不含冒号；每次启动写入 `/data/rdp/password`，改值后重建容器即生效。为空时见下一行 |
| `RDP_PASSWORD_FILE` | `/data/rdp/password` | 从文件读取密码（如 Docker secret），与 `RDP_PASSWORD` 二选一；都不设时首次启动在默认位置生成随机密码 |
| `CDP_PORT` / `CDP_BIND_ADDRESS` | `9222` / `127.0.0.1` | CDP 转发，默认只在容器内可用 |
| `BROWSER_PROXY_SERVER` / `BROWSER_PROXY_BYPASS` | 空 | Chrome 启动代理与直连列表 |
| `TZ` / `LANGUAGE` | `Asia/Shanghai` / `zh_CN` | 时区与 Chrome 界面语言 |
| `SESSION_GEOMETRY` | `1366x768` | 尚无客户端时的初始桌面尺寸 |
| `DISPLAY_SCALE_DISCONNECT_GRACE_SEC` | `20` | 断开重连宽限秒数；超过后未重连则重置桌面比例至 `100%` |
| `CURSOR_STYLE` | `arrow` | `arrow`：链接处保持清晰箭头；`native`：恢复手形 |
| `BROWSER_MEMORY_SAVER` | `balanced` | Chrome 推荐内存节省模式：`moderate`、`balanced`（默认）、`max` 或 `off`（仍可在 `chrome://settings/performance` 调整） |
| `BROWSER_DISK_CACHE_SIZE_MB` | `512` | Chrome 磁盘缓存上限（MiB），`0` 表示不限制 |
| `BROWSER_MAX_OLD_SPACE_SIZE_MB` | `2048` | 单渲染进程 V8 堆上限（MiB），`0` 表示不限制 |
| `BROWSER_MEMORY_GUARD` | `auto` | `auto`：当容器设置了 cgroup 内存上限时自动启用意图保护（发送原生 CDP 内存压力通知，极端情况下平滑重建膨胀的 SwiftShader GPU 进程，不关闭标签页）；`off`：关闭 |
| `BROWSER_PROFILE_DIR` / `BROWSER_DOWNLOADS_DIR` / `RDP_STATE_DIR` | `/data/profile` / `/data/downloads` / `/data/rdp` | 数据位置，默认都在 `/data` 卷 |
| `WHISTLE_DATA_DIR` | `/data/whistle` | 镜像内置 Whistle 的数据目录（规则、上游、证书），默认在 `/data` 卷 |
| `WHISTLE_PORT` / `WHISTLE_BIND_ADDRESS` | `8899` / `127.0.0.1` | Whistle 本地代理监听，默认只在容器回环可用 |

- 自己的 TLS 证书：把 `cert.pem` 与 `key.pem` 放到数据卷的 `rdp/tls/` 后重启。
- 企业或自签 CA：把 `*.crt` 挂载到 `/ca-anchors`（只读即可）。

### Whistle 本地代理

镜像内置未配置的 [Whistle](https://wproxy.org/)（`WHISTLE_PORT`，默认 `127.0.0.1:8899`），由 supervisord 以桌面用户常驻，
数据保存在 `WHISTLE_DATA_DIR`（默认 `/data/whistle`）。镜像不预置任何规则、上游代理或证书；首次启动后才生成根证书。
在容器内（或 host 网络的同一回环）用 Chrome 打开 `http://127.0.0.1:8899/` 即可导入规则组并勾选启用。
Whistle 的默认行为是直连目标；需要它作为浏览器代理时由 ZeroOmega 等扩展把代理指向 `127.0.0.1:8899`。
启用 `reqHeaders://`、`jsAppend://` 等需要改写 HTTPS 内容的规则时，把 `$WHISTLE_DATA_DIR/.whistle/certs/root.crt`
挂载到 `/ca-anchors` 或导入 Chrome 信任库后重启容器。`WHISTLE_BIND_ADDRESS` 改为非回环地址时没有认证，应只发布到可信网络。

## 让同机程序使用 CDP

CDP 没有认证，等同完整的浏览器控制权（读取 Cookie、以登录状态发请求）。只发布到宿主回环：

```yaml
    ports:
      - "3389:3389"
      - "127.0.0.1:9222:9222"
    environment:
      CDP_BIND_ADDRESS: "0.0.0.0"
```

Playwright 示例：`chromium.connectOverCDP('http://127.0.0.1:9222')`。附着已有浏览器，不要调用 `setViewportSize`，以免改动人看到的桌面。

## 数据、备份与升级

数据全部在 `/data`：`profile/`（浏览器资料）、`downloads/`、`rdp/`（密码与证书，私有）、`whistle/`（Whistle 规则与证书）。

```bash
docker compose stop                                  # 冷备份：先停止，确保 Chrome 写盘
docker run --rm -v browser-desktop_browser-desktop-data:/data -v "$PWD":/backup \
  debian:trixie-slim tar -C /data -czf /backup/browser-desktop-$(date +%Y%m%d).tgz .
docker compose start
```

升级：备份后把 `image:` 改成新 tag，`docker compose pull && docker compose up -d`。
镜像拒绝打开由更新版本 Chrome 写过的资料，防止降级损坏；回退旧版本时需要同时恢复旧备份。

## 使用提示

- 同一账号只有一个桌面，后连接的 RDP 客户端接管会话；切换设备前先断开前一个客户端。
- Jump Desktop 的 Retina 和桌面比例见下节；切换设备时无需重启 Chrome。
- 浏览器窗口被关闭后会自动重新打开并恢复标签页。
- 手机键盘中文通过 RDP Unicode 输入直接送达，不依赖剪贴板。
- 电脑键盘（Jump Desktop、Windows 远程桌面等发送物理按键的客户端）使用镜像内置的拼音输入法：
  默认英文，按一下 Shift 切换中文，空格或数字键选词，再按 Shift 回到英文。本机输入法对远程桌面不起作用。
- 编码与字体：默认 `RDP_CODEC=rfx` 下所有 GFX 客户端使用 RFX Progressive（不会自动切换 H.264）；`h264` 模式下支持 H.264 的客户端走 H.264，否则回退到 RFX；非 GFX 客户端在两种模式下都使用传统 RDP 位图。RFX 会增加服务端 `xrdp` 进程的 CPU 占用（见下方滚动实测）。
  字体方面，Debian 基础镜像本身已启用 `10-hinting-slight`、`10-sub-pixel-none` 与 `10-yes-antialias`（`antialias=True`、`hintstyle=slight`、`rgba=none`），本次在 XSettings 与 fontconfig 中显式固定上述参数并加 `lcdfilter=lcdnone` 主要起防御作用；实际字形变化来自安装 `fonts-noto-core`（镜像净增约 `47.5 MiB`），将西文 `sans-serif` 从 `DejaVu Sans` 替换为 `Noto Sans`（中文仍回退 `Noto Sans CJK SC`），该字体替换本身的清晰度影响未单独测量。
  在 1280×720、100% 比例静态页（文字/彩色文字/1px 细线/SVG 图标，脚本 [`tests/text-quality-image.sh`](tests/text-quality-image.sh)）的 FreeRDP 3.15 实测中：
  - `avc420_legacy`（旧镜像 `ghcr.io/puchunwei/browser-desktop:latest` / `c831ad4`，Chrome 157、`DejaVu Sans`）：视口平均绝对 RGB 误差 `2.51`（>16 占 `3.95%`），彩色文字 `4.79`（>16 占 `14.14%`，最大 `115`），首帧接收 `261,553 B`（静止 3 秒 `0 B`）。
  - `avc420_h264`（新镜像 `RDP_CODEC=h264`，`veryfast/high`，`Noto Sans`）：视口 `2.66`（`4.15%`），彩色文字 `5.09`（`15.02%`，最大 `131`），首帧 `220,238 B`（静止 3 秒有 `297 B` 后续更新，`still_identical_after_3s=false`）。
  - `rfx`（新镜像默认，`/network:lan`，`Noto Sans`）：视口 `1.22`（`0.45%`），彩色文字 `2.17`（`2.18%`，最大 `42`），首帧 `320,249 B`（静止 3 秒 `0 B`）。因 `avc420_legacy` 与新镜像字形不同，纯编码对比应看同源像素的 `avc420_h264` 与 `rfx`。
  - `rfx_wan`（新镜像默认，`/network:wan`，使用 `lq` 量化表）：视口 `2.91`（`3.91%`），彩色文字 `4.85`（`15.22%`，最大 `95`），与旧版 AVC420（`4.79`）基本相同；当客户端上报 `WAN` 或 `broadband_high` 时，RFX 的清晰度优势基本消失。
  上述数据仅覆盖所测静态页与 FreeRDP 路径；文字观感仍受客户端设置影响（请开启 Retina/高分辨率选项，不要开启“适应窗口缩放”等本地重采样）。上线前需在实际使用的客户端（如 Jump Desktop）上确认 RFX 显示正常，如遇异常可设置 `RDP_CODEC=h264` 回退。
- 软件合成与 WebGL：Chrome 启用 `--disable-gpu-compositing` 并保留 SwiftShader，普通页面使用软件合成以降低 CPU 占用，WebGL/WebGL2 页面仍可使用（实测 `SystemInfo.getInfo` 返回 `webgl=enabled_readback`，后台标签页 WebGL2 着色器绘制并 `readPixels` 读回像素颜色一致）。
  以下数据由 [`tests/perf-bench-image.sh`](tests/perf-bench-image.sh) 在一次性容器 + FreeRDP 3.15 在线下实测（性能基线镜像为 `c26aa68` 构建的 `density-task2-final`，其 `image/` 与本地 `main` 完全一致，与清晰度基线 `c831ad4` 仅差 Chrome 155 vs 157；客户端实际收到帧率通过 125 Hz 轮询 FreeRDP 窗口中心 32px 竖条的 BLAKE2b 哈希变化测得）：
  - 连续滚动（长页含文字、SVG 图与 CSS 动画）：
    - `1280×720 @ 100%`（三组均滚动 `12,350 px` / 19 次手势，耗时 `15.24–15.60 s`）：`main_baseline`（H.264）页内 rAF `57.95 fps`（p95 `16.8 ms`）、客户端实收 `20.57 fps`、Chrome CPU `66.67 s`（`5.398 s / 1000 px`，GPU `62.52 s`）、`xrdp` `2.47 s`；`pre_5_1_rfx`（RFX 改前）rAF `59.81 fps`（p95 `16.7 ms`）、客户端实收 `22.70 fps`、Chrome CPU `66.95 s`（`5.421 s / 1000 px`）、`xrdp` `4.71 s`；`with_5_1_rfx`（加 `--disable-gpu-compositing`）rAF 降至 `50.00 fps`（p95 `20.1 ms`）、客户端实收 `21.40 fps`、Chrome CPU 降至 `6.75 s`（`0.547 s / 1000 px`，GPU `3.48 s`）、`xrdp` `4.17 s`。720p 下页内 rAF 从 `57.95–59.81 fps` 降至 `50.00 fps`，原因是 GPU 合成按 Chrome 自身 ~60 Hz 节拍，而软件合成跟随 X 显示器刷新率（容器内 `xrandr` 实测 `rdp0` 在 `1280x720` 与 `2560x1440` 均为 `50.00* Hz`）；RFX 下客户端实收帧率略有取舍（`22.70 → 21.40 fps`，仍高于 H.264 基线 `20.57 fps`），换取每千像素 Chrome CPU 下降约 90%。
    - `2560×1440 @ 200%`：`main_baseline`（`15.62 s` 滚 `9,750 px` / 15 次）rAF `14.95 fps`（p95 `66.8 ms`）、客户端实收 `5.13 fps`、Chrome CPU `58.37 s`（`5.987 s / 1000 px`）、`xrdp` `2.62 s`；`pre_5_1_rfx`（`15.27 s` 滚 `9,750 px` / 15 次）rAF `15.49 fps`（p95 `83.3 ms`）、客户端实收 `7.00 fps`、Chrome CPU `57.00 s`（`5.846 s / 1000 px`）、`xrdp` `3.53 s`；`with_5_1_rfx`（`15.65 s` 滚 `12,350 px` / 19 次）rAF `50.00 fps`（p95 `20.1 ms`）、客户端实收 `7.37 fps`、Chrome CPU `16.90 s`（`1.368 s / 1000 px`）、`xrdp` `4.07 s`。
  - 持续重绘 WebGL2（[`tests/perf-webgl.mjs`](tests/perf-webgl.mjs)，全屏 200 个带纹理动画三角形，RFX，`15.01 s`）：
    - `1280×720 @ 100%`（`1280×633` 画布）：改前 rAF `55.61 fps`（p95 `33.3 ms`）、客户端实收 `20.26 fps`、Chrome CPU `92.37 s`（GPU `91.43 s`）、`xrdp` `10.86 s`；改后（`enabled_readback`）rAF `49.93 fps`（p95 `20.1 ms`）、客户端实收 `20.66 fps`、Chrome CPU `46.11 s`（GPU `43.79 s`）、`xrdp` `10.80 s`。
    - `2560×1440 @ 200%`（`2560×1266` 画布）：改前 rAF `13.28 fps`（p95 `100.0 ms`）、客户端实收 `5.47 fps`、Chrome CPU `70.56 s`（GPU `70.14 s`）、`xrdp` `8.05 s`；改后 rAF `21.96 fps`（p95 `60.1 ms`）、客户端实收 `5.41 fps`、Chrome CPU `65.21 s`（GPU `62.62 s`）、`xrdp` `8.57 s`。

## Retina 与桌面比例

分辨率决定传输多少像素，桌面比例决定工具栏、标签页和网页的逻辑大小。
Auto 使用客户端实际发送的 RDP 桌面比例；不根据窗口大小猜设备。有效元数据缺失时回退 100%。
这是整个桌面的动态缩放，网页缩放保持原值，已打开的页面、草稿和滚动位置继续保留。

应用兼容性：Chrome 的像素密度会随桌面比例更新，但部分画布应用会缓存初次加载时的密度，
无法即时重绘出所需细节。这类应用需要单独验证；如需刷新，应先保存未完成的输入。
桌面比例功能不会自动刷新页面，也不代表所有应用的清晰度问题已经解决。

在 Chrome 上方按 **Ctrl+Alt+S** 打开桌面比例菜单：

| 选项 | 用途 |
| --- | --- |
| Auto | 跟随有效的客户端桌面比例 |
| 100% Phone compatibility | 手机兼容画布，例如 `640×1386`；横竖屏可用动态分辨率 |
| 150% Larger text | 在兼容画布上增大文字；窗口需容纳对应逻辑宽度 |
| 200% Mac Retina / 2x phone | 2x 画布，例如 `6016×3384` 对应约 `3008×1692` 逻辑桌面 |
| 300% Phone Retina | 3x 画布，例如 `1170×2532` 对应约 `390×844` 逻辑桌面 |

这些手机尺寸是合成示例，不代表自动识别到的手机型号。请在实际设备上检查工具栏和两侧边缘完整可达。
`640` 像素宽的兼容画布建议竖屏选 100%；150% 需容纳相应的逻辑宽度。
客户端的本地放大、适应窗口和捏合缩放还会再次重采样画面。菜单选项按客户端提示键记忆；提示键缺失时只对当前连接有效，其他客户端不会继承。
提示键用于保存偏好，不用于认证。选 Auto 可清除此客户端的手动覆盖。

手机上先用 Jump 的键盘/Keypad 发送 Ctrl+Alt+S；露出桌面背景时也可长按或双指轻点背景，
再选 Display scale。网页内部右键打开的是网页菜单。Jump 官方手势参考还说明：三指轻点切换键盘，
三指双击切换 iPhone 键盘/Keypad；具体输入模式可能改变手势行为，见
[官方手势说明](https://support.jumpdesktop.com/hc/en-us/articles/216423503-Getting-Started-Jump-Desktop-Controls-and-Gesture-Reference)。

真实 Jump 验收请依次检查：

1. Mac 开启 RDP 连接的 Retina/高分辨率选项（以当前版本实际界面为准），启用动态分辨率，
   网页缩放 100%；确认 2x 画布下工具栏和文字大小适当，窗口缩放/全屏切换后点击仍准确。
2. 同一页面填中英文草稿并滚动，断开 Mac，手机连接后检查草稿、滚动和标签页仍在。
   手机试兼容 100%、横屏 150% 和原生 300% 画布，
   确认左右边缘、工具栏及输入框完整可达。
3. 手机横竖屏切换，检查点击和中文输入，使用菜单改比例；返回 Mac 后确认其比例和页面状态。
4. 在相同文字逻辑大小下观察源端渲染与观看效果。自动化 FreeRDP 测试不等于 Jump 实机验收。
   4K 屏幕采用 macOS“看起来像 3008×1692”时，`6016×3384` 渲染仍会缩至物理 4K，
   最后这次重采样可能带来柔化；服务端比例无法消除它，也不保证肉眼锐度结果。

## 验证桌面比例

CI 和 release 在推送镜像前运行控制器单测及一次性真实 RDP/Chrome 集成测试。
本地可用 `bash tests/display-scale-image.sh <image> <private-evidence-dir>`，必须选择新的证据目录。
测试创建新容器和合成资料，不接入日常桌面；输出截图、逻辑布局、可信点击、进程身份及资源快照。
该夹具把 Xorg 日志放在已有 `/run/xrdp` 内存盘，避免容器 overlay 文件系统的写回节流阻塞图形服务；
重启前和清理前均导出日志并检查成功。镜像的生产日志路径及像素、输入、超时门槛不变。
设置 `DENSITY_VERIFY_LEGACY=1` 时，现有固定画布回归通过 `tests/verify-image.sh` 在独立一次性桌面执行，
避免其颜色坐标算法继承比例矩阵末尾的 300% 过渡状态；比例切换的输入和像素仍由矩阵验证。
固定重连验证压缩的 legacy 像素；因测试客户端 FreeRDP 在增大窗口后仍沿用初始 planar 解码边界，
一次性实时缩放夹具显式使用服务端未压缩位图，并保留已有 RFX/AVC 旋转测试。
这不改变镜像的编码策略，真实 Jump 的压缩旋转仍需实机验收。
源像素与解码像素比较只覆盖所测编码路径和相同画布，不证明 Jump、网络性能或最终屏幕的清晰度。

## 排障

```bash
docker compose logs --tail 100 browser-desktop
```

| 日志 | 处理 |
| --- | --- |
| `/run/xrdp must be a tmpfs` | 加 `--tmpfs /run/xrdp:rw,nosuid,nodev,size=16m,mode=0755` |
| `/dev/shm must be at least 1 GiB` | 加 `--shm-size 2g` |
| `Chrome sandbox unavailable` | 保留 `compose.yaml` 的 `security_opt`，或加 `--security-opt seccomp=seccomp/chrome.json` |
| `refusing to downgrade` | 资料由更新的 Chrome 写过，换用不低于该版本的镜像 |
| `missing RDP password file` | 指定的 `RDP_PASSWORD_FILE` 不存在 |
| `RDP password must be at least 20 characters` | 加长 `RDP_PASSWORD` 或密码文件内容，且不含冒号 |
| `set either RDP_PASSWORD or RDP_PASSWORD_FILE` | 两者只能设置一个 |
| `RDP_CODEC must be rfx or h264` | 将 `RDP_CODEC` 设为 `rfx` 或 `h264` |
| `must be writable by the desktop user` | 绑定挂载的宿主目录需允许 uid 1000 进入并写入（含各级父目录） |
