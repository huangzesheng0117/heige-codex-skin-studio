# Windows 部署与维护说明

适用环境：Windows 11、MSIX 版 Codex Desktop。

## 目录角色

### 源码目录

用户从 GitHub 下载或克隆的目录，是唯一应长期维护和提交的项目源：

```text
<任意目录>\heige-codex-skin-studio
```

### 运行目录

安装器复制出的实际运行副本：

```text
%USERPROFILE%\.codex\heige-codex-skin-studio
```

运行目录没有 `.git`，会在重新安装时整体替换，不应在其中保存无法回写源码目录的修改。

安装器必定复制：

```text
package.json
src\
themes\
scripts\
```

`runtime\` 是可选开发运行时。GitHub 下载版没有该目录时，安装器不会报错；运行时探测依次尝试：

1. 安装目录中的 `runtime\node.exe`。
2. Codex Desktop 自带 Node。
3. 系统 PATH 中的 Node。

`docs\`、`backups\`、`tmp\`、`output\` 和 `.git\` 不复制到运行目录。

## 当前主题

| 主题 ID | 菜单名称 |
| --- | --- |
| `madoka-after-school-2k` | 见泷原放课后 |
| `madoka-notebook` | 叛逆的物语 |
| `madohomu` | 圆焰 |
| `moonlight-crystal-2k` | 名侦探光之美少女 |

开发源主题目录：

```text
<仓库>\themes
```

运行时主题目录：

```text
%USERPROFILE%\.codex\heige-codex-skin-studio\themes
```

## 安装与同步

仓库根目录双击：

```text
install.bat
```

或执行：

```powershell
& ".\install.ps1"
```

默认行为：

1. 原子更新运行目录。
2. 应用 `madoka-notebook`。
3. 注册并启动当前用户自动加载。

仅同步文件：

```powershell
& ".\install.ps1" -SkipApply
```

应用但不启用自动加载：

```powershell
& ".\install.ps1" -SkipAutoLoad
```

使用其他默认主题：

```powershell
& ".\install.ps1" -Theme "moonlight-crystal-2k"
```

## 自动加载

计划任务名称：

```text
HeiGeCodexSkinAutoLoad
```

任务在当前用户登录时启动，并在异常退出后自动重试。当前会话无权创建计划任务时，
安装器自动改用用户启动文件夹中的同名快捷方式，并由本地守护脚本重新拉起异常退出的监视器。
用户登录时快捷方式由 Windows Explorer 启动；在当前会话中启用自动加载时，脚本通过本机 WMI
进程提供程序创建独立的守护进程。两条路径都独立于 ChatGPT 的进程生命周期，因此退出或更新
ChatGPT 不会连带终止自动加载器。
重新注册时会移除旧版 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` 中的同名启动项。

登录入口只启动后台监视器，不主动打开应用，不传 `-LaunchOnStart`。用户只使用官方 ChatGPT 入口，
官方 MSIX 自启保持原设置。旧版新增的桌面 `Codex (Theme)` 入口会在确认为本项目创建时移除；
此前禁用的官方自启仅在设置仍匹配本项目写入值时按备份恢复，不覆盖用户后续更改。

状态目录：

```text
%APPDATA%\HeiGeCodexSkinStudio
```

常见文件：

| 文件 | 用途 |
| --- | --- |
| `auto-load.log` | 自动加载、重启和注入日志 |
| `auto-load.pid` | 当前监视器进程 ID |
| `auto-load-supervisor.pid` | 启动文件夹回退模式的守护进程 ID |
| `auto-load.stop` | 请求监视器退出的临时标记 |
| `auto-load.disabled` | 请求守护进程退出的临时标记 |
| `auto-load.defer-pids` | 仅在维护时延迟当前 Codex 会话的一次性进程列表 |
| `auto-load.recovery.json` | 进程身份、单次重开记录、已连接保护和跨监视器重载的预算 |
| `native-startup-backup.json` | 旧方案的官方自启备份，仅用于安全恢复，不再新增禁用操作 |
| `injector.log` | CLI 注入日志 |
| `state.json` | CLI 状态 |
| `themes\` | 通过 CLI 创建的用户主题 |

监视器默认每 2 秒检查调试连接、每 15 秒检查实际主窗口主题。检查包含背景解码、背景样式是否生效、
内容区是否遮挡背景，以及样式/菜单是否唯一；自动忽略宠物、辅助窗口和隐藏的历史页面。

### 离线加载和界面就绪

从监视器规则 `policy=12` 起，启动日志包含 `stages=base,full`。沿用官方 ChatGPT 入口和原有本机连接。图片和配色从本机读取，无需等待联网事件。

1. 主页面的 `head` 和 `#root` 出现后，先写入单独的基础样式 `heige-codex-skin-base`，显示所选主题的本地背景和配色。此时没有换肤菜单或消息卡片，监视器不会据此判断完整主题已通过。
2. 主内容区可用并稳定至少 1.2 秒后，在同一轮页面代码执行中启用完整样式和菜单，移除基础样式。首页和会话页继续使用各自的渐变。遇到页面切换时重新确认文档，遵守暂停与原生界面选择。

若首次等待达到 90 秒而基础背景仍在，监视器将保留它并继续检查。日志 `BASE wait` 的 `waiting-root` 表示尚无可绘制的页面根节点，`eligible` 表示可以加载基础样式，`active` 表示基础样式已存在。单独等待基础阶段时约每 5 秒复查一次，实际时刻还受轮询间隔影响。页面重建后可按窗口补载，不触发额外重开。客户端尚未创建页面或本机端口不可用时，程序只能等待。

### 桌面代理兼容

默认关闭。此选项供已启用 Windows 本地代理、且需要让桌面端的 Node 网络请求使用该代理的用户使用。四套主题的本地加载和断网恢复均独立于此选项。

安装当前主分支后，可在 PowerShell 中查看设置。命令只管理当前用户的偏好，不会启动或重启应用。

```powershell
$proxyTool = Join-Path $env:USERPROFILE '.codex\heige-codex-skin-studio\scripts\windows\set-desktop-proxy.ps1'
& $proxyTool -Mode Status
```

根据实际使用的服务，从下表选择一条命令。

| 目的 | 命令 |
| --- | --- |
| 只接受 FlyClash | `& $proxyTool -Mode FlyClash` |
| 只接受 Diodos | `& $proxyTool -Mode Diodos` |
| 关闭兼容并删除偏好 | `& $proxyTool -Mode Disable` |

偏好文件 `%APPDATA%\HeiGeCodexSkinStudio\desktop-proxy.provider` 仅保存服务名称，重装主题时保留。状态命令只表示所选服务。变更从下次主题程序需要启动官方 MSIX 客户端时生效。照常使用官方 ChatGPT 入口即可，无需额外快捷方式。已经运行的进程保留原有环境。

启用时，程序从 Windows 的手动代理设置中读取单一 IPv4 回环地址和端口，检查独占该监听地址的 Mihomo 进程是否属于所选的运行中服务，并核对 Microsoft Store 应用包、清单和官方应用执行别名。它仅在检查通过后为新进程及其子进程传入 `HTTPS_PROXY`、`NO_PROXY`、`NODE_USE_ENV_PROXY`。这些变量可能影响子进程的 HTTPS 请求，程序不会修改系统代理、用户环境变量或监视器的环境。

程序保留回环地址和链路本地地址的直连规则，并转换已识别的私有 IPv4 网段例外。`<local>` 不会完整映射到所有无域名后缀的主机名，依赖这类主机名直连时请保持关闭。若已有代理环境变量、存在 PAC 地址、例外列表有未知规则、服务未就绪或官方别名校验失败，程序沿用原生激活流程。两种服务不会自动互相替代。

监视器重开应用时，日志中的 `env=process-only` 表示已按选项启动，`using original activation` 表示已回退。两者都不表示外网连接已通过验证。

### 启动与恢复

- 官方新启动且未启用端口的会话，由监视器与退出辅助程序共用原生主窗口判定，再预检查 GUI 与 Restart Manager 就绪状态，才可正常退出并带主题端口重开一次。
- 交互启动要求可响应的可见 Chrome 主窗口；官方开机后台启动允许尚未显示的主窗口，但必须仍处于启动后 180 秒内，且当前官方包的本 PID 日志已确认同一个主窗口就绪、页面路由挂载。仅有隐藏窗口或进程存在不算就绪。
- 启动证据按 UTC 日期读取，校验精确 PID、创建时刻、官方安装路径与同用户会话，并限制文件数量和读取量。日志缺失、格式变化或窗口无响应时保留应用并记录原因，不强制退出。
- 首次可信观测在进程启动后 120 秒内的会话可进入冷启动等待，最多等至启动后 180 秒；等待窗口期间不消耗退出次数。窗口需连续稳定，就绪后仍有连续 CDP 失败才能处理。
- 预检查不发送退出请求。实际处理若因就绪状态变化返回明确的 `not-ready` 且证明 `shutdownAttempted=false`，仅撤销当前匹配预约；真实退出请求失败或结果不确定不退还次数。
- 窗口模式或句柄变化会重新累计稳定观察；预检查与实际退出都核对预期模式、句柄，防止沿用过期窗口状态。输入法等辅助窗口不能充当主窗口或绕过隐藏启动证据。
- 长期运行会话、未知进程身份、已有调试参数或曾成功连接的会话受保护。维护时保留当前会话，交由用户手动完全退出后从官方入口启动。
- 每个进程身份只尝试正常退出一次，全局限制为 5 分钟 3 次，记录持久化避免监视器重载重置预算；退出失败不强制杀进程。
- 调试端口启动等待最长约 45 秒。主窗口稳定要求适用于完整主题。
- 后台基础补载和完整修复分别限制为 5 分钟最多 3 次。连接或执行失败后按 15、30、60、120 秒退避，单纯等待主区域出现不消耗修复次数。
- 健康检查为发现、连接和读取窗口状态共分配 12 秒，状态辅助程序最迟 16 秒退出。后台修复单个窗口仍限定在 45 秒内。超时只结束对应的辅助程序，保留 ChatGPT 会话。
- 首次加载等待主窗口稳定，初始时限为 30 秒。在本轮发现过主窗口且尚未就绪时，每次可延长 30 秒，最多等待 90 秒。加载辅助程序总时限为 110 秒，包含准备资源和应用主题的时间。已就绪的窗口无需额外等待。
- 正常退出辅助程序有独立期限，使用 Restart Manager 且不启用强制结束选项；PID、创建时刻、路径或用户会话不匹配时拒绝处理。
- 新安装路径出现时立即重新确认官方包，不等周期缓存到期。瞬时子进程元数据缺失会暂停自动重开并记录 PID/缺项，但不阻断已连接的主题健康检查。
- `WINDOW` 日志记录可见/隐藏启动模式、就绪原因和证据来源，按相关主窗口状态变化去重；不再仅靠“无主窗口句柄”推断应用尚未加载。
- 持续检查尊重当前手动选择的主题、原生界面和暂停意图，仅修复对应异常窗口，不覆盖其他健康窗口。
- 一个窗口尚未就绪时，先处理其他已就绪的异常窗口，再对剩余问题记录原因并退避。
- 仅在实际主窗口健康校验通过后记录成功；健康状态未变化时不重复刷日志。
- 图片检查区分 `hero-decode-timeout`（等待中）、`hero-load-failed`（加载失败）与 `hero-decode-failed`（解码失败）。同一文档和图片复用检查，等待超时后仍可读取稍后完成的结果。
- `HEALTH WAIT` 分别记录解码等待、主窗口未就绪和连接超时。仅有解码超时时保留原检查，不重复注入或消耗修复次数。切换主题或图片会使过期检查失效。窗口连接异常按阶段记录 `probe` 和可用的耗时，相同原因按首次、第 3 次、此后每 5 次汇总。结构或图片确实损坏时仍按原预算修复。
- 首次注入验证失败保留最后有效图片诊断，后续辅助程序超时单独报告；超时或单次健康结果均不能作为成功。

手动运行 `apply.ps1` 默认不会关闭已运行的应用。安装或维护后的当前会话若没有端口，请从托盘菜单
真正退出，再通过官方 ChatGPT 入口启动。监视器为这个新会话补齐端口时，窗口可能消失再出现一次。
Windows 下关闭窗口可能只隐藏应用；无需创建或使用另一套启动快捷方式。

自动加载器会优先启动当前用户已安装的最高版本 `OpenAI.Codex` MSIX 包，并在自身进程范围内忽略继承的
`CODEX_CLI_PATH`。因此 ChatGPT 会自行选择该安装包内置的 Codex 引擎，桌面应用升级后无需在皮肤工具中
硬编码新的引擎版本或 WindowsApps 路径。这个保护不会修改终端或用户/系统级环境变量。

## 日常维护

应用主题：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\apply.ps1" `
  -Theme "madohomu"
```

修改重启默认主题：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\enable-auto-load.ps1" `
  -Theme "moonlight-crystal-2k" -Port 9341
```

关闭自动加载：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\disable-auto-load.ps1"
```

暂停当前皮肤：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\pause.ps1"
```

## 状态检查

检查端口：

```powershell
Test-NetConnection 127.0.0.1 -Port 9341
```

列出主题：

```powershell
$root = "$env:USERPROFILE\.codex\heige-codex-skin-studio"
. (Join-Path $root "scripts\windows\lib\common.ps1")
$node = Get-NodeRuntime -AppPath (Get-CodexApp)
& $node (Join-Path $root "src\cli.mjs") list
```

查看注入状态：

```powershell
& $node (Join-Path $root "src\cli.mjs") status --port 9341
```

查看最近日志：

```powershell
Get-Content "$env:APPDATA\HeiGeCodexSkinStudio\auto-load.log" -Tail 100
```

## 维护原则

### 更新后的画面验收

自动加载日志中的 `HEALTH OK` 表示窗口通过了常规主题检查。可见页面的画面验收单独记录在 `%APPDATA%\HeiGeCodexSkinStudio\auto-load.visual-acceptance.json`。记录包含实际运行的官方包版本、主题、页面类型和验收结果。打开首页或已有会话后，监视器会为该页面安排检查。

| 状态 | 含义 |
| --- | --- |
| `passed` | 在该页面选到足够的背景采样点，最终显示颜色与参考图相符。 |
| `pending` | 仍需观察。例如窗口在后台、正在解码，或当前布局的留白不足。 |
| `needs-adaptation` | 检查发现布局问题或持续色差。结合该版本的原因记录复现，再为该布局补充兼容规则和回归用例。 |
| `unsupported` | 该主题尚无运行时颜色基准，继续使用常规健康检查。 |

“见泷原放课后”使用 v1.1.1 的柔光效果。检查按窗口尺寸和裁切位置绘制主图，再按首页或会话页的规则叠加根节点的两层渐变和主面板的一层渐变。样本需要覆盖不同颜色，明显色差须连续两次出现才记为待适配。其他内置主题有自己的渐变，使用独立浏览器的像素回归验证预期效果。

从监视器规则 `policy=11` 起，启动日志包含 `visual=windows-margin-pixels`。监视器通过页面结构选择左右留白中 4～6 个安全点，排除消息、文字、菜单和控件。短时运行的隐藏辅助程序按显示缩放将这些点对应到桌面坐标，使用 Windows `GetPixel` 逐点读取。监视器会核对前台窗口的进程、启动时间、句柄、尺寸、位置及采样点遮挡情况。取色前后还会核对页面、主题及留白是否仍然一致。日志仅保存状态、原因、样本数和误差等摘要。

窗口失焦、被遮挡、尺寸不稳定或取色程序不可用时，分别可能记录 `window-inactive`、`window-occluded`、`viewport-unsettled` 或 `reader-unavailable`。监视器会等待复查，保留已有告警，不会退回客户端截图、重启应用或仅因取不到颜色而重新注入。在线检查不调用裁剪截图接口。完整画面回归仅在独立浏览器的模拟页面上运行。

客户端升级、回退或重新启动时会重建本次验收记录。主题监视器单独重载时会核对主题与检查规则的内容摘要，再决定能否复用已有结果。历史结果可以在 `auto-load.log` 中搜索 `VISUAL`。检查只保存诊断摘要。

- 监视器从首次未能联系窗口起计时。失联满 60 秒后重新收到状态，会记录 `VISUAL recheck` 和失联秒数，并在受影响的首页和会话页分别可见时重新比色。短暂断连保留原结果。每轮最多检查一个页面。
- 确认颜色或样式异常后，复查间隔逐次为 1、5、15、30 分钟，之后保持每 30 分钟一次。页面隐藏时等待，弹窗遮挡等无法得出结论时保留原告警。同一页面通过比色后，记录恢复为 `passed` 并停止定期复查。色差本身不触发注入或重启。
- `WATCHER started` 中的 `studio` 读取安装目录的 `package.json`，`policy` 表示监视器规则版本。维护时同步项目的 `package.json`，并核对文件哈希。日志采用 UTF-8，历史乱码行保留原样。

### 2026-09 主内容区兼容

`26.908.4834.0` 使用 CSS Modules 生成主内容区类名，不再提供旧版 `.main-surface`。
主题以 `[data-app-shell-main-surface]` 识别新版主内容区，并保留旧版类名兼容；
背景透明渐变、对话页装饰根节点和装饰定位规则必须同时支持两种结构。
不要硬编码 `_MainContentSurface_...` 的构建哈希，也不要把全局 `--color-surface`
改成透明，以免影响菜单、弹窗等原生界面。

如果配色和卡片仍在但背景变白，检查主内容区的计算背景色以及 `#root` 的背景图片。
从 `26.1218.5643.0` 起还要检查 `[data-app-shell-surface-backing="true"]` 的 `::before`。
该底板可能位于多层 `display: contents` 容器中。保留其 `::after` 描边，避免全局修改伪元素。
调试端口已开启时，可通过 CLI `apply` 热更新；它不执行应用重启。

针对已运行应用的浏览器回归检查（仅创建并销毁离屏测试 iframe）：

```powershell
$env:HEIGE_TEST_CDP_PORT = '9341'
node --test test/surface-compatibility.browser.test.mjs
Remove-Item Env:\HEIGE_TEST_CDP_PORT
```

覆盖四套内置主题与自定义背景模板、新旧主内容区、首页和已有对话页，以及恢复原生界面。

### 常规检查

- 先在源码目录修改，再运行测试和安装脚本同步。
- 每次主题修改后检查新建任务页和已有对话页。
- 背景和装饰保持原始比例。
- 修改默认主题时同步检查 `src\constants.mjs`、安装脚本和自动加载参数。
- Codex 升级后优先检查 `auto-load.log` 和 `127.0.0.1:9341`。
- 不修改 MSIX、`app.asar`、应用二进制或签名资源。
