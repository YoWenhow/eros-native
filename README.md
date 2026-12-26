# Ehako（えはこ）

Ehako 原名 Eros Native，是面向 iPhone 的 Eros FE 原生客户端，使用 SwiftUI 和 UIKit。支持画廊浏览与搜索、阅读与续读、收藏、下载和离线阅读。

## 1.20 (Build421)

- 项目更名为 Ehako（えはこ），保留 EH 图标。因技术架构调整，旧版无法直接更新，请重新安装。
- 支持本地历史搜索和下载筛选。在列表查看阅读进度，使用快速搜索接续浏览。
- 登录后自动同步账号资料，需要手动验证时使用「论坛验证」。改进请求错误处理，阅读器支持多帧 GIF 与 WebP。
- 新任务默认仍保存独立图片。可为新下载选择 CBZ，也可在本机将已有下载转为 CBZ 或还原为独立图片。

[下载 Build421 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build421)

## 1.10 (Build397)

- 逐页下载和归档下载都可以在半屏弹窗中选择或新建文件夹，新建后自动选中。逐页下载先选图片版本，再选保存位置。
- 原始档案和重采样档案并排显示。付费档案准备好后可直接下载。请求超时时保留大小，点右上角刷新即可重新核对，应用不会自动重复购买。
- 归档传输中断后，若服务器支持分段请求且能确认文件未变，继续下载时只补缺失部分。导入时若空间不足，会保留已下载的完整压缩包供重试。
- 调整列表下载状态的更新时机。在线阅读和逐页下载遇到部分临时网络故障时，可尝试其他可用的图片来源。
- 改进多层搜索编辑后的返回处理，减少列表入场动画的重复计算。
- 画廊评分移到信息栏，优先显示个人评分，未评分时显示网站均分。日期和分类移到阅读按钮上方。

[下载 Build397 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build397)

## 1.00 (Build393)

- 精简内部模块，清理不再使用的代码，归档旧演示和验收文件。
- 归档下载按网站当前报价操作。免费档案可直接下载，收费档案会在提交前再次核价。上次创建没有收到回执时，重新打开可查看新报价，应用不会自动重复提交。
- 修复退出阅读后历史列表仍显示旧页码的问题。长图加载时，进度条尽量留在可见区域。
- 修复首次打开阅读菜单时图像屏蔽操作不可用的问题。横屏双页中，窄图被屏蔽后可以直接在对应页解除。
- 修复导入标签词库时部分插图链接被重复转义的问题。已有词库可通过重新下载更新。

[下载 Build393 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build393)

## 0.90 (Build392)

- 加快冷启动时的资料库加载。页面允许使用缓存时，先显示可用列表，再在后台取回最新内容。需要联网的页面也能更早开始加载。
- 「设置 → 当前账号」新增账号复验周期，默认 24 小时，可按账号自定义或关闭。可查看上次验证时间并立即验证。关闭定期复验后，登录失效和权限变化仍会触发检查。
- 「当前账号」放大了头像，EH 和 EX 验证状态显示在用户名下方，上次验证时间跟随系统地区格式。

[下载 Build392 和 SHA256SUMS](https://github.com/YoWenhow/Ehako/releases/tag/build392)

## 签名与侧载

从 [GitHub Releases](https://github.com/YoWenhow/Ehako/releases) 下载未签名 IPA。此包适用于运行 iOS 27.0 或更新版本的 ARM64 iPhone。用自己的签名证书及描述文件签名后侧载。公开版的 Bundle ID 为 `org.ehako.app`。可用同一 Release 中提供的 SHA256SUMS 核对下载。

<a href="https://yowenhow.github.io/Ehako/sideload/#altstore-classic"><img alt="AltStore Classic" width="144" height="36" src="native/Distribution/badges/altstore-classic.png"></a>
<a href="https://yowenhow.github.io/Ehako/sideload/#sidestore"><img alt="SideStore" width="144" height="36" src="native/Distribution/badges/sidestore.png"></a>
<a href="https://yowenhow.github.io/Ehako/sideload/#feather"><img alt="Feather" width="144" height="36" src="native/Distribution/badges/feather.png"></a>

在 iPhone 点选客户端并打开对应 App 添加。也可复制下面的地址，在软件源页面手动添加。

```text
https://raw.githubusercontent.com/YoWenhow/Ehako/main/native/Distribution/source.json
```

## 从源码构建

构建环境使用 Swift 6.4.2、xtool 1.24.0 和 xtool 配置的 iOS 27.1 SDK。固定版本和发行文件校验值见 [工具链配置](native/Configuration/toolchain-lock.json)。在准备好工具链的 Linux 或 WSL 环境中，从仓库根目录执行以下命令。

    cd native
    bash scripts/build.sh release

未签名产物位于 native/dist/release/ErosNative-unsigned.ipa。在 native 目录运行以下命令可执行 Linux 包测试。

    bash scripts/test-linux.sh core persistence networking services session

## 许可证

本项目采用 [Apache License 2.0](LICENSE)。项目源自 [Eros FE](https://github.com/erosTeam/eros_fe)。随应用分发的第三方说明见 [ThirdPartyNotices](native/Sources/ErosNative/Resources/ThirdPartyNotices.txt)。
