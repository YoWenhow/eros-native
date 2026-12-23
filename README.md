# Eros Native

Eros Native 是面向 iPhone 的 Eros FE 原生客户端，使用 SwiftUI 和 UIKit。支持画廊浏览与搜索、阅读与续读、收藏、下载和离线阅读。

## 1.10 (Build397)

- 逐页下载和归档下载都可以在半屏弹窗中选择或新建文件夹，新建后自动选中。逐页下载先选图片版本，再选保存位置。
- 原始档案和重采样档案并排显示。付费档案准备好后可直接下载。请求超时时保留大小，点右上角刷新即可重新核对，应用不会自动重复购买。
- 归档传输中断后，若服务器支持分段请求且能确认文件未变，继续下载时只补缺失部分。导入时若空间不足，会保留已下载的完整压缩包供重试。
- 调整列表下载状态的更新时机。在线阅读和逐页下载遇到部分临时网络故障时，可尝试其他可用的图片来源。
- 改进多层搜索编辑后的返回处理，减少列表入场动画的重复计算。
- 画廊评分移到信息栏，优先显示个人评分，未评分时显示网站均分。日期和分类移到阅读按钮上方。

[下载 Build397 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build397)

## 1.00 (Build393)

- 精简内部模块，清理不再使用的代码，归档旧演示和验收文件。
- 归档下载按网站当前报价操作。免费档案可直接下载，收费档案会在提交前再次核价。上次创建没有收到回执时，重新打开可查看新报价，应用不会自动重复提交。
- 修复退出阅读后历史列表仍显示旧页码的问题。长图加载时，进度条尽量留在可见区域。
- 修复首次打开阅读菜单时图像屏蔽操作不可用的问题。横屏双页中，窄图被屏蔽后可以直接在对应页解除。
- 修复导入标签词库时部分插图链接被重复转义的问题。已有词库可通过重新下载更新。

[下载 Build393 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build393)

## 0.90 (Build392)

- 加快冷启动时的资料库加载。页面允许使用缓存时，先显示可用列表，再在后台取回最新内容。需要联网的页面也能更早开始加载。
- 「设置 → 当前账号」新增账号复验周期，默认 24 小时，可按账号自定义或关闭。可查看上次验证时间并立即验证。关闭定期复验后，登录失效和权限变化仍会触发检查。
- 「当前账号」放大了头像，EH 和 EX 验证状态显示在用户名下方，上次验证时间跟随系统地区格式。

[下载 Build392 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build392)

## 0.80 (Build391)

- 在「设置」中新增「阅读分析」，可查看每日阅读活动、连续阅读天数，以及每月的阅读本数、页数、作者数和时长。统计从本版开始保存在本机，清空阅读历史会保留分析数据。
- 下载列表支持暂停或继续当前列表中的所有适用任务。多选后可批量继续、暂停或取消任务，长按菜单也重新排列了常用操作。
- 画廊没有评论时居中显示「暂无评论」。长按标签打开说明后，可从半屏上拉至全屏。
- 设置中的屏蔽规则入口改名为「本地屏蔽」。在查看 Cookie、存储空间、管理本地词库等页面再次轻点「设置」，会返回上一级。

[下载 Build391 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build391)

## 0.70 (Build390)

- 已完成的下载可导出 EPUB，含画廊资料页。新下载随目录保存画廊详情和原文标签，已有下载可从「更新下载信息」补齐。
- 从画廊详情点按上传者可直接搜索。支持本地屏蔽上传者和评论作者，可在本地屏蔽规则中停用。
- 标签说明提供独立的「显示 R18 图片」和「显示 R18G 图片」开关，默认都关闭。
- 页面缓存可单独查看用量、设定限额和清理。近期已缓存的详情可在断网时重新打开。下拉可真实刷新详情，并恢复失败的缩略图。

[下载 Build390 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build390)

## 0.60 (Build384)

- 修复画廊详情缩略图加载失败后下拉无法重试的问题。下拉会重试失败的缩略图，已加载的图片继续显示。

[下载 Build384 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build384)

## 0.60 (Build383)

- 在「应用设置 → 高级」的「读取剪贴板」下方新增「清理剪贴板」，默认关闭。开启后，从剪贴板提示打开的画廊详情加载成功时清空剪贴板，保留等待期间新复制的内容。

[下载 Build383 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build383)

## 0.60 (Build382)

- 搜索可按日期或偏移定位，也可从系统相册选图发起图片搜索。
- 快速搜索支持保存当前关键词与筛选条件、输入候选提示，以及在当前结果页切换预设。
- 优化搜索菜单、历史分隔线和详情返回时的搜索框状态。
- 详情和阅读器支持屏蔽相似图片，详情长按缩略图时只预览图片，更新屏蔽规则时只替换命中的缩略图。
- 我的标签保存成功后自动关闭编辑面板，右上菜单提供选择和批量操作，标签集和标签行菜单使用应用强调色。
- 画廊信息改用可向下关闭的大弹窗，字段值使用应用强调色。
- 改善资料库从画廊详情返回后标题叠在首项封面上的问题，并移除列表中重新显示本地屏蔽命中项的入口。

[下载 Build382 和 SHA256SUMS](https://github.com/YoWenhow/eros-native/releases/tag/build382)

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
