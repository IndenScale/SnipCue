# SnipCue 0.10.0 · 公开预览版

按 **⇧⌘5** 框选一次，再选择截图、贴图、提取文字、截长图或录屏。

## 这次更新了什么

- **按 R 立即静音录制。** 再按一次结束，完整 MP4 自动保存并复制。在输入框内请用 **⌃⌥R** 或工具栏结束。要录讲解或系统声音，按 **⇧R** 或点击录制按钮再选择。
- **录完直接裁剪。** 点击右下角缩略图，拖动黄色手柄，按空格预览。用 **⌘C** 复制选段，或用 **⌘S** 另存，原片保留。
- **长图支持横向和纵向滚动。** 按 **⇧L** 自动滚动，按 **L** 手动滚动。截取并排图片时，框住整排并避开变化的侧栏，逐张翻页，等画面稳定后再继续。动态内容仍可能误收，完成前请检查预览。
- **精简设置。** 移除应用内的录制分析和模型配置，保留本机 Vision 文字识别和 MCP 接入。

截图上的马赛克不会遮盖录制的实时画面或 OCR 读取的原文。录制系统声音时，其他应用的声音也可能被录入。

## 下载与安装

适用于 **Apple 芯片 Mac，macOS 15 或更新版本**。版本 0.10.0，构建号 19。

1. 下载 [SnipCue-0.10.0-macos-arm64.dmg](https://github.com/IndenScale/SnipCue/releases/download/v0.10.0/SnipCue-0.10.0-macos-arm64.dmg)，打开镜像。
2. 退出旧版 SnipCue，并停止正在使用 SnipCue 的 MCP 客户端连接，把 SnipCue.app 拖到「应用程序」。复制完成后弹出镜像。
3. 从「应用程序」打开 SnipCue，按提示检查屏幕录制和辅助功能权限。

本版使用 Apple Development 证书签名，**未经 Developer ID 签名和 Apple 公证**。首次打开时 macOS 可能阻止启动。请核对来源和下方校验值，参阅 [Apple 关于打开应用的说明](https://support.apple.com/zh-cn/102445)。

DMG SHA-256

```text
c7cd17ec4d734cb3b960c59c2edfa2f7773c0f197767dd96416c88ded442e611
```

[官网](https://indenscale.github.io/SnipCue/) · [使用指南](https://indenscale.github.io/SnipCue/guide.html) · [Agent 接入](https://indenscale.github.io/SnipCue/guide.html#agent)
