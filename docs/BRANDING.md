# Untitled 品牌与图标

产品名 **Untitled**，仓库名 `untitled`。软件用途由用户持续定义。只开发 macOS，视觉采用黑白与不规则的「裂变」图形。

用户已选择 `design/branding/untitled/icon-options-04/i-rupture.png`。它由内置图片模型生成，原始提示词在同目录 `prompts.txt` 的 I 方案。其余方案保留作设计记录。

- `Resources/Brand/AppIcon.png`：所选原图的逐字节副本，不重绘、不重新生成图形。
- `Resources/AppIcon.icns`：`scripts/build-icon.sh` 用 macOS sips / iconutil 缩放封装，包含 16–1024 像素标准尺寸。
- Info.plist 声明 `AppIcon`；命令行打包重新生成 ICNS，Xcode Resources 复制已提交的同一资源。

```bash
./scripts/build-icon.sh
./scripts/build-app.sh debug
```

显示名、窗口、应用菜单、构建产物使用 Untitled。Dock 和 Finder 使用应用品牌图标。界面使用 Apple SF Symbols，菜单栏采用 `scribble`。新仓库链接、Schema 和后续 Release 地址使用 `tietiezhi-1216/untitled`。

工程、package / module / target / scheme、二进制、数据目录、Keychain 与音频驱动统一使用 Untitled 命名；应用标识为 `com.untitled.app`，内置插件为 `com.untitled.*`，环境变量为 `UNTITLED_*`。默认导出目录为 `~/Pictures/Untitled`，历史数据按[迁移说明](IDENTITY-MIGRATION.md)处理，不以旧身份继续运行。作者署名、真实仓库地址及已发布 Release 的 URL / SHA-256 不改写。
