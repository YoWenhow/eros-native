# 真实 LibraryFeedTable 接入验证（Build264–265，2026-11-28）

## 结果

**Build265 已在 iOS 27.2.1 上用真实生产 `LibraryFeedTable` 和 `LibraryTabActions` 完成自动验收。**

封面展开／缩回、极快与变速返回、取消、返回途中另一项、立即滚动、tab 返回／回顶／刷新、进场中反向和 Reduce Motion 均通过。全部操作由自动 HID 完成，无需人工补触。

这仍是在独立 Bundle ID 中使用合成画廊数据，不是生产修复或生产签装完成。

## 真实源码与接线

以下生产文件原样复制到独立 target，记录的哈希对应当时的 Build252 生产输入。

- `LibraryFeedTable.swift`：`6dd5f57bda7495152f583d81982b579967bb38cf5344c746f20de3ea69bfde00`
- `LibraryTabActions.swift`：`d961ad17e0452a02616e592f5cc1b67920672ae9a39e8f8eb5e629dc69b15047`
- `NativePageScroll.swift`：`a3e5f0467ab27ebdb42cfa1c2d155744953a9c404a5ebb9ffdca6e9852c3e368`
- `NativeUITrace.swift`：`1183f3928714c6abcf5b7de0910fc4433004fc7553326076592d238a5612e93d`

`NativeNavigationPage.swift` 保留生产 `nativeNavigationPage(containing:)` 的同一 responder-chain 实现，不带入其余无关页面代码。包依赖使用现有 ErosCore／ErosServices 和锁定依赖，没有升级 SDK、xtool 或第三方包。

探针构造合法 `GallerySummary`、`SessionScope` 和 `LibraryFeedRow.gallery`，使用真实 diffable 快照、刷新循环、滚动补偿和 `LibraryRootListActions.prepareNavigation()`。根标题、真实 UIKit 封面和自定义底栏均可正常显示。

探针 manifest 不使用额外的全局 `defaultIsolation(MainActor)`，避免改变生产 `LibraryFeedRow.ID` 的 Hashable 隔离继承语义；显式 `@MainActor` 边界保留。

## 修正记录

- Build264：真实表格首次编译和进入详情成功，但发现 pendingItem 在 `didShow` 内提交时，`transitionCoordinator` 仍可能非空，导致另一项导航滞留；极快未触发样本不计作通过。
- Build265：pendingItem 在下一主线程轮次提交，另一项和后续立即滚动通过。该改动仅存在于独立探针。

## Build265 自动验收

全部样本位于 ignored `native/dist/build265-real-library-01/runtime/`，均 RTP 0 缺包，实际命令、脚本和哈希保留。

| 场景 | 样本 | 帧数 | 结果 |
| --- | --- | ---: | --- |
| 展开＋连续变速缩回 | `real-decel-01` | 669 | 完整缩回真实封面 |
| 展开＋极快释放 | `real-enter-fast-01` | 625 | 完整返回，无异常加速 |
| 交互返回中途取消 | `real-cancel-01` | 642 | 详情与标题栏恢复 |
| 返回途中点击另一项 | `real-return-tap-01` | 575 | 下一主线程轮次打开第 3 项 |
| 返回后立即滚动 | `real-return-scroll-01` | 553 | 立即可滚动，已到后续项目 |
| 当前资料库 tab 单击回顶 | `real-tab-scroll-top-01` | 456 | 返回真实列表顶部 |
| 当前资料库 tab 双击刷新 | `real-tab-refresh-01` | 454 | 系统 UIRefreshControl 出现并完成 |
| 详情中点当前资料库 tab | `real-tab-return-01` | 672 | 返回根页，无持续异常状态 |
| 进场中反向并点击另一项 | `real-enter-reverse-01` | 628 | 最终打开第 3 项，无嵌套错误 |
| Reduce Motion 附加组 | `real-reduce-motion-01` | 676 | 透明度交接；完成后恢复 False |

双击刷新的中间帧明确出现系统刷新控件，不能只凭最后静止帧判断。最终设备读回探针 Build265，生产 Build252 保持原签名身份并已恢复前台。

## 构建与来源

- Debug unsigned：`aad4010fafe3c8f7e188193d0a52a9ed642ab59f1b346dfd65ce7123a625ea06`
- Release unsigned：`4cdb284abfd7b4b28aa2ebb099c20ec38cf98ba45558f189806085f5298dbba8`
- Release signed：`fa8cc6cdd0a066b1d90fcce6c42c9182bc29e097700f6875cb0855c236db01b7`
- `HostedZoom.swift`：`73c2d1461ef79650edb2af800614d7b140a79aa5a9441dedc3fb614641e5e7e1`
- `CustomZoom.swift`：`7f572fb3421a79569362a71edf1e5bfb3172d154bf521e68bde758f8d18f9681`

Debug、Release 和未签名 IPA 结构核验均 PASS，签名身份与独立 Bundle ID 匹配。

<a id="phase2-build265-local-prototype"></a>

## 本地留存工程（2026-11-30 核对）

当前 `native/Prototypes/ZoomIsolation/` 的版本标识是 0.20 Build265。该独立 SwiftPM target 使用 ErosCore 与 ErosServices。Build272 的构建输入清单没有纳入这个目录。

本页哈希对应历史 Build265 测试快照。公开工程采用通用应用标识。

`xtool/.xtool-tmp/Package.swift` 与 `xtool/.xtool-tmp/Sources/ErosNative-App/stub.c` 来自 xtool 的临时构建目录。公开归档排除这两项生成文件。原始录像、签名产物和日志保留在 WSL 本地的忽略目录。

## 独立探针的历史验证边界

本轮已覆盖真实表格和 tab 状态，但以下仍为 **NOT_RUN**：

- 真实账号／来源、网络加载、图片解码、动态封面更新与源封面离屏。
- 全部 `OnlineRoute`、深链、其他详情入口和进程恢复。
- `NativeReturnObserver`、`BoundNavigationReturn` 与生产迟到回调的代次保护。
- 生产 Debug／Release 构建、签名安装、数据读回及用户交互验收。

这一轮验证范围为独立探针。后续 Build266–269 的全局方案被撤回，Build272 仅交付生产列表的首次拖动修复。 [全局方案回退](production-build266.md) · [Build272 验收](mainline-return-scroll.md#phase2-build272-device-acceptance)

生产源码、数据和原 Build252 未改，未提交或推送。
