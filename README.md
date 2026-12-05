# Eros Native

Eros Native 是面向 iPhone 的 Eros FE 原生客户端，使用 SwiftUI 和 UIKit。支持画廊浏览与搜索、阅读与续读、收藏、下载和离线阅读。

## 0.50 (Build349)

- 资料库、搜索和网站收藏支持可关闭的自动续页，追加内容随列表展开。启用日文标题时，首屏和续页直接显示解析后的标题。本地收藏、历史和下载离线显示已保存的标题。
- 浏览、关注、热门和各期排行榜按本地屏蔽规则过滤。规则开关在保存期间保持文字稳定。
- 详情内容按加载顺序展开，缩略图向下追加。标签和分享共用玻璃胶囊，盖在内容上的顶部模糊去掉分界线。
- 新增应用强调色和自定义颜色。列表、网格和瀑布流在菜单中各有图标。
- 下载组与文件夹更快显示内容。详情根据归档状态显示「归档中」或「已归档」。

[下载 Build349 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build349)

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
