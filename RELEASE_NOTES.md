# SnipCue 0.9.0 · 公开预览版

框选要截的内容，按 **⇧L** 向下滚动。把鼠标移到工具栏，页面会继续滚动。再按一次 **⇧L** 或点「暂停滚动」，就能查看整张长图。

## 这次更新了什么

- **滚得慢一些，步子小一些。** 自动滚动会逐渐加速，常规选区每秒最多请求 120 点位移。小选区会再放慢，拼接跟不上时也会减速。
- **鼠标可以自由移动。** 滚轮事件只发给选区中心对应的窗口。用滚轮、触控板滚动或拖动内容时，自动滚动会暂停。切换应用、移动窗口或页面停住时，已有内容会保留。
- **预览保持稳定。** 自动滚动时，预览固定在原处，向下增长。到屏幕边缘后跟随最新内容，暂停后显示全图。按 **⌘E** 继续标注，或按 **⌘Return** 完成。
- **贴图也有改进。** 从 0.7.0 升级后，默认按 **P** 将贴图排在屏幕一角，按 **⇧P** 原位贴图。拖动边框或四角缩放，点顶部图钉切换停靠状态。截图时默认隐藏贴图，可在设置中单独开启。

自动滚动需要辅助功能权限。遇到多栏页面，请把选区中心放在要滚动的那一栏。部分应用可能忽略自动滚动或自行调整速度，随时可以手动继续。要上下或左右手动截长图，框选后按 **L**。

## 下载与安装

适用于 **Apple 芯片 Mac，macOS 15 或更新版本**。版本 0.9.0，构建号 18。

1. 下载 [SnipCue-0.9.0-macos-arm64.dmg](https://github.com/IndenScale/SnipCue/releases/download/v0.9.0/SnipCue-0.9.0-macos-arm64.dmg)，打开镜像。
2. 退出旧版 SnipCue，把 SnipCue.app 拖到「应用程序」。复制完成后弹出镜像。
3. 从「应用程序」打开 SnipCue，按提示检查屏幕录制和辅助功能权限。

本版使用 Apple Development 证书签名，**未经 Developer ID 签名和 Apple 公证**。首次打开时 macOS 可能阻止启动。请核对来源和下方校验值，参阅 [Apple 关于打开应用的说明](https://support.apple.com/zh-cn/102445)。

DMG SHA-256

```text
c2ffefae02fc99590c72d7fad199eec3c532871c0228d50e16e7f6396df1d874
```

[官网](https://indenscale.github.io/SnipCue/) · [使用指南](https://indenscale.github.io/SnipCue/guide.html) · [Agent 接入](https://indenscale.github.io/SnipCue/guide.html#agent)
