# SnipCue 0.7.0 · 公开预览版

**For you. And your agents.**

一张截图可以贴在画布旁。一段录屏可以把「切回来，收藏没了」这句话里没说清的操作，完整地演给 Agent 看。

## 从 0.1.2 升级

- **一个截图入口。** 按 ⇧⌘5，拖动框选、点选窗口，或按 ⌘A 选取当前屏幕。默认不再接管 ⇧⌘3 和 ⇧⌘4。选区内可标注、打码、按 O 提取原图文字，或按 L 滚动截长图。
- **按 P 贴图。** 标注和马赛克随图保留。可以贴多张、拖动、滚轮缩放，双击关闭。贴图不会自动保存，也不会覆盖剪贴板。
- **按 R 录下操作。** 可选麦克风、系统声音、指针和点击提示。结束后预览，复制视频文件或保存为 MP4。录制的是实时画面，截图中的马赛克不会遮住视频。
- **把问题交给 Agent。** 可把视频发给支持视频输入的 Agent。也可以在录制预览里点「分析录制」，将材料交给选定的服务。操作时间线需单独勾选。服务可能使用云端模型并保留会话。
- **让 Agent 录 Demo。** 通过 MCP 为指定应用授权后，Agent 可以录制窗口。另行授权操作后，Agent 还可以操作受支持的原生控件。MCP 录制输出无声 MP4。

## 下载与安装

适用于 **Apple 芯片 Mac，macOS 15 及以上**。版本 0.7.0，构建号 13。

1. 下载 [SnipCue-0.7.0-macos-arm64.dmg](https://github.com/IndenScale/SnipCue/releases/download/v0.7.0/SnipCue-0.7.0-macos-arm64.dmg)，打开镜像。
2. 退出旧版 SnipCue，把 SnipCue.app 拖到「应用程序」，复制完成后弹出镜像。
3. 从「应用程序」启动 SnipCue，按提示检查屏幕录制和辅助功能权限。

本版沿用 SnipCue 本地签名，**未经 Apple Developer ID 签名和公证**。首次打开时 macOS 可能阻止启动。请核对来源和下方校验值，参阅 [Apple 关于打开应用的说明](https://support.apple.com/zh-cn/102445)。

DMG SHA-256

```text
08f3dddf317cf8669c195180c0e80c8c1c64d431af8ab93314d8b4dd3f6de42b
```

[官网](https://indenscale.github.io/SnipCue/) · [使用指南](https://indenscale.github.io/SnipCue/guide.html) · [Agent 接入](https://indenscale.github.io/SnipCue/guide.html#agent)
