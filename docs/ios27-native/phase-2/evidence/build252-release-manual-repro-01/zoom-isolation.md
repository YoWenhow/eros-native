# 原生 zoom 最小隔离工程验证（2026-11-28）

## 结论

**同类转场缺陷已经在不含任何 Eros 生产代码的独立最小 App 中，于 iOS 27.2.1 和 27.3 复现。**

最小正样本只使用公开 SwiftUI API：`NavigationStack(path:)`、封面 `matchedTransitionSource`、详情 `navigationTransition(.zoom)`、大标题／内联标题和 `ShareLink`。没有网络、业务模型、自定义返回观察器、path 完成回调、视口租约、TabView、显式 scroll-edge 配置或自定义手势。

因此，Eros 的 UIKit 表格、返回代次保护、列表 offset 恢复及业务状态不是该缺陷的必要触发条件。两台系统上的最小 zoom 均出现返回末段横移／封面缩回失步，以及大标题和详情导航控件不同步。证据支持系统 interactive zoom 的速度和完成时序，以及导航栏和 scroll-edge 合成参与。纯系统归因和具体私有实现仍未证实。

“纯 SwiftUI”在此处指工程只写公开 SwiftUI 结构，并不表示 SwiftUI List 和导航在系统内部不使用 UIKit。最小工程也没有证明 Eros 的每一个导航异常都必然只有一个原因；它证明的是与本次目标特征相同的缺陷可以脱离 Eros 独立发生。

## 工程与构建

独立源码位于 `native/Prototypes/ZoomIsolation/`。本节的依赖、参数和哈希描述的是当时 Release 0.1.0 Build 1 的最小复现。该目录现存的 Build265 是后续接入真实表格的独立探针。 [Build265 本地工程与证据](real-library.md#phase2-build265-local-prototype)

- `Package.swift`：仅 iOS 27 SwiftPM App，无第三方或 Eros package 依赖。
- `ZoomIsolationApp.swift`：合成渐变封面和文本，40 个固定项目。
- 默认：SwiftUI List＋zoom，无 Tab。
- `--uikit-table`：仅将列表替换为最小 `UIViewControllerRepresentable`／`UITableView`。
- `--automatic`：仅将详情转场替换为 `.automatic`，用于诊断对照，不是正式修复。
- `--tab` 已实现但本轮未使用，因为无 Tab 的基线已经复现，不需要继续增加变量。

该轮基线源码 SHA-256（后续修复候选及其新哈希见 `zoom-fix-candidates.md`）：

- `Package.swift`：`d3607e60c39b7c436daf48bd9ae13422f6b1ea4f9c131fbc60bfaeb9d1b57cbf`
- `ZoomIsolationApp.swift`：`ac598cb544cea56eb1794d5798ef4892104537adeb68d82aec85d94fdd9e23c5`
- `Configuration/Info.plist`：`63e0ce1f5f0dcdf41908b3a3001fb899b2374a7a1110ecf563d2402034201fdf`

该轮基线未签名 IPA 结构核验 PASS，SHA-256 `d03b6302cd30d3af0a6fd9354c799e4e609aaafeee9401fb4f8efdea4ddd665a`。独立签名 Bundle ID 为 `org.erosnative.zoomprobe`，签名 IPA SHA-256 `9123b5f4cebe848ff0ccd26da977d5886c4a387f2c4fef88ecc63ea814e386cb`，描述文件同时包含两台设备。

27.2.1 的 SwiftUI／automatic 首轮样本使用表格按钮修正前的签名包 `8aae40499e247b836b13f104d276c5252bdd1d4624c4388a62f30f4898f2f12b`。后续修正只在 UIKit 单元格补上与 SwiftUI List 相同的 Button；SwiftUI 和 automatic 路径未改变。修正后的包用于 UIKit 及 27.3 的全部样本。

## 设备矩阵

两台均关闭 Reduce Motion，使用 Release 0.1.0 Build 1 和合成封面。

| 系统 | 模式与样本 | 操作 | 帧完整性 | 结果 |
| --- | --- | --- | --- | --- |
| 27.2.1（24B156） | SwiftUI zoom，`swiftui-zoom-02` | 用户真实触摸变速返回 | 745 帧，0 缺包 | 复现目标几何与标题失步 |
| 27.2.1 | SwiftUI automatic，`swiftui-automatic-02` | 用户真实触摸 | 894 帧，0 缺包 | 普通左右转场，未出现 zoom 的封面缩回失步 |
| 27.2.1 | UIKit table＋zoom，`uikit-zoom-01` | 用户真实触摸变速返回 | 671 帧，0 缺包 | 同样复现，未改变纯 SwiftUI 结论 |
| 27.3（24C5049f） | SwiftUI zoom，`swiftui-zoom-ios273-hid-01` | 自动 HID 近右侧极快释放 | 585 帧，0 缺包 | 复现目标几何与标题失步 |
| 27.3 | SwiftUI zoom，`swiftui-decel-ios273-01` | 自动 HID 减速→停顿→突然加速 | 586 帧，0 缺包 | 同条件稳定复现 |

`swiftui-zoom-01` 未进入详情，`swiftui-automatic-01` 未发生有效返回，均不计作阴性样本。27.2.1 的自动 HID 未被边缘识别器稳定接受，所以该系统的有效对照使用真实触摸；27.3 上原 `x=2085` 极快 HID 和 `x=0` 连续变速 HID 均确认有效，无需人工补触。

## 关键画面与原始证据

原始 RTP、所有 PNG 帧、连续帧差分、完整画面拼图、启动参数及脚本哈希位于 ignored：

`native/dist/build252-zoom-isolation-01/runtime/`

- 27.3 极快释放：`swiftui-zoom-ios273-hid-01` 帧 250–256。详情快速向右退出并缩小，列表已经显现，详情导航标题和返回／分享控件处于另一阶段；随后封面落到列表项目。
- 27.3 连续变速：`swiftui-decel-ios273-01` 帧 278–299。大号 Library 与 Detail 导航控件混用，详情面板向右退出而不是连续稳定地缩回封面。
- 27.2.1 纯 SwiftUI：`swiftui-zoom-02` 的列表／详情状态和顶部控件序列显示同类失步。
- 27.2.1 UIKit：`uikit-zoom-01` 帧 444–458 可见大号 Library 已出现，详情返回／分享控件仍残留，详情面板在右侧缩退。
- automatic：`swiftui-automatic-02` 帧 450–495 为普通左右滑动和标题转场，最终导航状态稳定，没有 zoom 的封面几何末段。

手工录像没有触摸事件轨迹，因此后续再次进入详情不单独归因于系统自动重入，可能是用户继续操作。结论只依据每次返回过程中的同帧几何和导航状态，不夸大未记录的触点。

27.3 的两条 HID 脚本、实际命令和脚本 SHA-256 分别保存在对应 `*-capture-command.json`。极快释放使用 `return-fast-2085.txt`；连续变速使用 `return-decel.txt` 和 `steps=1001`，曲线为 650 ms 减速、250 ms 停顿、90 ms 加速。

样本 RTP SHA-256：

- `swiftui-zoom-02`：`9b26fec00eafc29359b171dae2d1ef7bbef2f29674a71038e4c986bf3f2c0233`
- `swiftui-automatic-02`：`47511336074b3331324cd4bc0e7c34e6ebafc9a1030bc3d242988216afb17f37`
- `uikit-zoom-01`：`8580cfea7c52843cd1aff816fc9654621b1eeacb7962038ac4ee3a1b09372cbc`
- `swiftui-zoom-ios273-hid-01`：`0abcd5461ef8b64c7faaabd97edcf3664cfed97b460739baccb91da1ab4c8895`
- `swiftui-decel-ios273-01`：`cf23c7fd76f8e568fb3a3043308551f4b4892455fbbf11062f2f2b0239c444f5`

## 证据归档与挂起状态

- 最小工程和原始合成录像可作为 Apple 反馈附件；不含真实资料库、账号或生产数据。
- 本轮没有实施正式修复。crossFade／automatic 仅证明转场类型与几何异常的关系，不作为符合交互要求的解决方案。
- 仍未建立一个既保留原生封面 zoom、又能可靠规避系统末段失步的 App 侧最小补丁。不能用此前的 path binding、固定延时、遮罩或全局状态改动冒充修复。
- 该轮结束时，27.3 切回生产 Build252 前台，独立 App 留在设备上。封面缩回和标题交叠现按用户决定挂起。 [当前状态](../../STATUS.md#phase2-build252-return-scroll-mainline)
