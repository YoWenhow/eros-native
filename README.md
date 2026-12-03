# Eros Native

Eros Native 是面向 iPhone 的 Eros FE 原生客户端，使用 SwiftUI 和 UIKit。支持画廊浏览与搜索、阅读与续读、收藏、下载和离线阅读。

## 0.40 (Build304)

- 资料库、搜索、收藏和阅读历史新增网格与瀑布流样式。从搜索结果或网站收藏的详情返回时，可回到原浏览位置。
- 主题切换立即生效，可单独隐藏画廊详情标签。列表标签、类别徽标和工具栏图标也已更新。
- 新增条漫自动检测和前台常亮选项。识别出的条漫可直接以连续纵向模式打开。
- 从评论、剪贴板和系统打开画廊链接时优先使用当前站点，解析失败后可以原地重试。
- 逐页下载的文件夹弹层可上拉至全屏。画廊详情显示归档状态，报价页按实际档位显示。
- 网站确认评分后，画廊详情和评分弹窗会立即更新已评分状态。
- 新增「关于应用」，可查看版本、检查更新和阅读致谢。应用日志增加了更多业务结果和稳定错误码。

[下载 Build304 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build304)

## 签名与侧载

从 [GitHub Releases](https://github.com/YoWenhow/eros-native/releases) 下载未签名 IPA。此包适用于运行 iOS 27.0 或更新版本的 ARM64 iPhone。用自己的签名证书及描述文件签名后侧载，后续覆盖升级沿用相同的签名身份和 Bundle ID。公开版的 Bundle ID 为 `org.erosnative.app`。可用同一 Release 中提供的 SHA256SUMS 核对下载。

<a href="https://yowenhow.github.io/eros-native/sideload/#altstore-classic"><img alt="AltStore Classic" width="144" height="36" src="native/Distribution/badges/altstore-classic.png"></a>
<a href="https://yowenhow.github.io/eros-native/sideload/#sidestore"><img alt="SideStore" width="144" height="36" src="native/Distribution/badges/sidestore.png"></a>
<a href="https://yowenhow.github.io/eros-native/sideload/#feather"><img alt="Feather" width="144" height="36" src="native/Distribution/badges/feather.png"></a>

在 iPhone 点选客户端并打开对应 App 添加。也可复制下面的地址，在软件源页面手动添加。

```text
https://raw.githubusercontent.com/YoWenhow/eros-native/main/native/Distribution/source.json
```

## 从源码构建

构建环境使用 Swift 6.4.2、xtool 1.24.0 和 xtool 配置的 iOS 27.1 SDK。固定版本和发行文件校验值见 [工具链配置](native/Configuration/toolchain-lock.json)。在准备好工具链的 Linux 或 WSL 环境中，从仓库根目录执行以下命令。

    cd native
    bash scripts/build.sh release

未签名产物位于 native/dist/release/ErosNative-unsigned.ipa。在 native 目录运行以下命令可执行 Linux 包测试。

    bash scripts/test-linux.sh core persistence networking services session

## 许可证

本项目采用 [Apache License 2.0](LICENSE)。项目源自 [Eros FE](https://github.com/erosTeam/eros_fe)。随应用分发的第三方说明见 [ThirdPartyNotices](native/Sources/ErosNative/Resources/ThirdPartyNotices.txt)。
