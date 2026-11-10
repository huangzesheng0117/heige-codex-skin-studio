---
name: heige-codex-skin-studio
description: 在 Windows 上安装、应用、切换和维护 4 套自定义 Codex Desktop 主题；也可从本地图片创建新主题。用户提到 Codex 换肤、主题、皮肤主图、叛逆的物语、圆焰、见泷原放课后或名侦探光之美少女时使用。
---

# HeiGe Codex Skin Studio

目标是在 Windows 11 Codex Desktop 上快速安装和维护自定义主题。不要修改 `app.asar`、MSIX 安装目录、应用二进制或签名资源；全部效果通过仅监听本机回环地址的 CDP 实时注入。

## 新电脑首次安装

优先使用以下任一入口：

1. 用户下载了 GitHub 仓库：双击仓库根目录的 `install.bat`。
2. 用户下载了 Release 中的 `.skill`：将它作为 ZIP 解压，双击解压目录中的 `scripts\install.bat`。
3. Codex 正在直接执行本 Skill：运行本 Skill 目录下的 `scripts\install.ps1`。

安装器会：

- 将运行文件复制到 `%USERPROFILE%\.codex\heige-codex-skin-studio`。
- 优先使用可选的 `runtime\node.exe`，不存在时使用 Codex 自带 Node，最后回退到系统 Node。
- 默认应用 `madoka-notebook`（叛逆的物语）。
- 默认启用当前 Windows 用户的后台自动加载，保留官方 ChatGPT 入口，不创建另一套桌面启动入口。

只复制文件、不启动 Codex时使用 `-SkipApply`；应用主题但不注册自动加载时使用 `-SkipAutoLoad`。

v1.1.0 的 `.skill` 与 Windows `.zip` 安装包包含相同运行文件。新电脑需要已安装官方 Codex Desktop；优先使用其内置 Node，若客户端不包含兼容 Node，则需用户安装 Node.js 22 或更新版本。

本说明描述当前主分支。已发布的 v1.1.0 附件尚未包含后续的官方唯一入口恢复、冷启动与开机隐藏窗口识别、图片解码超时分类修复；需要这些改进时使用当前仓库 ZIP，不要把源码更新等同于旧 Release 附件已更新。

如果当前会话没有启用调试端口，安装器不会关闭它。即使即时应用失败，也会完成自动加载注册，并以非零退出码明确提示“主题设置待完成”。向用户说明文件安装与主题生效的区别，交由用户通过系统托盘菜单完全退出 ChatGPT（关闭窗口可能仅隐藏到后台），再从官方 ChatGPT 入口启动。后台为新会话补齐端口时可能正常重开一次，应向用户说明。不要因这个提示强制结束应用，也不要在健康校验前宣称主题已生效。

## 内置 4 套主题

按菜单顺序：

| 主题 ID | 显示名称 |
| --- | --- |
| `madoka-after-school-2k` | 见泷原放课后 |
| `madoka-notebook` | 叛逆的物语 |
| `madohomu` | 圆焰 |
| `moonlight-crystal-2k` | 名侦探光之美少女 |

四套主题均包含背景、配色和新建任务装饰；魔法少女主题使用漫画功能卡片，名侦探主题使用案件卷宗式功能卡片。

## 应用和切换主题

安装目录：

```text
C:\Users\<当前用户>\.codex\heige-codex-skin-studio
```

应用指定主题：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\apply.ps1" `
  -Theme "madoka-notebook"
```

应用后，其余主题可从 Codex 右上角 🎨 菜单即时切换，也可选择“原生界面”。

## 自动加载

启用或更新重启后的默认主题：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\enable-auto-load.ps1" `
  -Theme "madoka-notebook" -Port 9341
```

关闭自动加载：

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\disable-auto-load.ps1"
```

用户只使用官方 ChatGPT 入口，官方自启保持原设置；主题登录任务只启动监视器。旧主题快捷方式仅在确认为本项目创建时移除，此前修改的官方自启仅在仍匹配本项目写入值时按备份恢复。

自动加载器每 15 秒检查主窗口主题健康，按窗口修复异常，尊重手动切换和暂停；失败时指数退避并限制注入频率。仅新启动、没有端口且通过多次探测确认的会话允许正常退出并按最新官方包重开一次，不强制结束应用。维护时已有会话、长期运行、未知身份、带调试参数或曾连接成功的会话受保护；重开记录跨监视器重载保留。

## 暂停皮肤

```powershell
& "$env:USERPROFILE\.codex\heige-codex-skin-studio\scripts\windows\pause.ps1"
```

暂停只移除实时注入的样式、菜单和装饰，不修改 Codex 官方文件。

## 用户给了一张图片

1. 确认图片是非空的 PNG、JPG、JPEG 或 WebP。
2. 使用安装目录内的运行时探测函数调用 CLI：

```powershell
$root = "$env:USERPROFILE\.codex\heige-codex-skin-studio"
. (Join-Path $root "scripts\windows\lib\common.ps1")
$node = Get-NodeRuntime -AppPath (Get-CodexApp)
& $node (Join-Path $root "src\cli.mjs") create `
  --image "C:\绝对路径\hero.webp" --name "主题名"
```

3. 从返回 JSON 中读取主题 `id`，再通过 `apply.ps1 -Theme "主题-id"` 应用。

通过页面菜单上传的“自定义图片”保存在 Codex 当前用户的 `localStorage`；如果要跨电脑分发，应使用 CLI 创建正式主题并把生成的主题目录加入仓库。

## 用户只给了创意描述

先使用当前环境可用的 `imagegen` 技能生成完整横向 UI 主图。画面应为左侧导航和底部输入区预留可读空间，不要把按钮、菜单文字或聊天内容烘焙进图片。获得本地图片路径后继续执行“用户给了一张图片”。

图片生成不可用时，请用户提供本地图片，不要要求额外 API Key。

## 验证与排障

在仓库目录运行：

```powershell
npm test
```

查看运行状态：

```powershell
$root = "$env:USERPROFILE\.codex\heige-codex-skin-studio"
. (Join-Path $root "scripts\windows\lib\common.ps1")
$node = Get-NodeRuntime -AppPath (Get-CodexApp)
& $node (Join-Path $root "src\cli.mjs") status --port 9341
```

自动加载日志位于：

```text
%APPDATA%\HeiGeCodexSkinStudio\auto-load.log
```

## 边界

- 维护和验证目标是 Windows 11、MSIX 版 Codex Desktop。
- CDP 固定监听 `127.0.0.1`，默认端口 `9341`。
- Codex 完整重载 renderer 后，由自动加载器或 `apply.ps1` 重新注入。
- 不修改 MSIX、`app.asar`、应用二进制或签名资源。
- 本发行版不包含旧版 macOS 启动脚本、Miku 宠物或上游旧主题。
