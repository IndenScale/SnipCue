# SnipCue

**One selection. Screenshots and recordings.**

框选一次，随手截录。

SnipCue 是一款 Mac 菜单栏截图和录屏工具。把灵感贴在画布旁，录下说不清的交互细节，也可以让 Agent 操作指定的应用，录一段 Demo。

[下载 0.10.0 公开预览版](https://github.com/IndenScale/SnipCue/releases/download/v0.10.0/SnipCue-0.10.0-macos-arm64.dmg) · [发布说明](https://github.com/IndenScale/SnipCue/releases/tag/v0.10.0) · [官网](https://indenscale.github.io/SnipCue/) · [使用指南](https://indenscale.github.io/SnipCue/guide.html)

适用于 **Apple 芯片 Mac，macOS 15 或更新版本**。安装包使用 Apple Development 证书签名，尚未经过 Apple 公证。安装步骤与 SHA-256 见[版本说明](RELEASE_NOTES.md)。

## 从一个选区开始

按 **⇧⌘5** 拖动框选、点选窗口，或按 **⌘A** 选择当前屏幕。

| 按键 | 操作 |
| --- | --- |
| **P** | 把带标注和马赛克的选区贴在屏幕上。按 ⇧P 原位贴图。拖动边框缩放，双击关闭。贴图保留原剪贴板内容。 |
| **O** | 用本机 Vision 提取文字，识别成功后复制到剪贴板。OCR 读取原图，请单独检查敏感文字。 |
| **⇧L** | 自动滚动截长图，再按一次暂停或继续。滚轮或触控板可随时接手。 |
| **L** | 手动上下或左右滚动截长图。在 Chrome 中对准 X 帖子图片时，联网采集整组原图，按原始尺寸拼接成 PNG。 |
| **R** | 立即静音录制，再按一次结束并保存、复制 MP4。点击缩略图裁剪。 |
| **⇧R** | 选择麦克风、系统声音、指针和画质后开始录制。 |

## 让 Agent 接手

- 把录屏粘贴给能读视频的 Agent，附一句你发现的问题。
- [通过 MCP 接入](https://indenscale.github.io/SnipCue/guide.html#agent)后，按应用授权窗口采集与操作。授权后，Agent 可以操作受支持的原生控件，并录制无声演示。安装 SnipCue 不会自动配置 Agent。
