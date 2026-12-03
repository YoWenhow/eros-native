# Eros Native

Eros Native 是面向 iPhone 的 Eros FE 原生客户端，使用 SwiftUI 和 UIKit。支持画廊浏览与搜索、阅读与续读、收藏、下载和离线阅读。

## 0.30 (Build300)

- 资料库和搜索的筛选、分类展示更新，新增快速搜索预设与相似画廊入口。
- EH 和 EX 可分别使用各自的站点配置。我的标签支持切换和管理标签集。
- 应用设置新增剪贴板读取、单点网站收藏和「优先使用 120 Hz」开关。
- 修复阅读页加载条的移动表现，以及同页重试短暂显示上一次加载进度的问题。
- 调整高刷新率下的列表和阅读交互。下载列表减速末段仍在观察。
- 「优先使用 120 Hz」默认关闭，持续 120 Hz 呈现仍待验收。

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
