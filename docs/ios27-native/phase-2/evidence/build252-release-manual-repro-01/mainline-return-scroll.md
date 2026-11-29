# Build252 基线的列表拖动修复与封面返回证据

日期为 2026-11-29。权威仓库为 WSL Debian `./`，分支 `codex/ios27-native`，基线 `4508be0dbc35cdf8488b7caed43c20a972acff1f`。

## 返回后不能立即滚动

**已通过用户真机验收。** `LibraryFeedTableController.scrollViewWillBeginDragging` 在真实用户拖动开始时清空 `navigationViewport` 与 `scheduledViewportRestore`。`maintainNavigationViewport` 此后找不到租约。已注册的导航完成和排队恢复回调仍按原 UUID 校验，旧回调也无法覆盖后续 push 创建的新租约。

Build270 在同一已下载封面、同一 `firstRow=6`、Reduce Motion 关闭时记录到，首个用户偏移 `1207.666667` 被视口租约写回 `1187.333333`，共重写 16 次。UIKit 返回完成后的对照组重写 0 次。两组保存偏移相差 `3.666667 pt`。 WSL 本地记录见 `native/dist/build270-return-scroll-diagnosis-01/runtime/FORMAL.md`。

Build271 在相同拖动边界释放租约。历史候选立即拖动组的偏移从 `1187.666667` 到 `1208`，重写 0 次。用户确认该候选解决了返回后不能立即滑动。 WSL 本地记录见 `native/dist/build271-viewport-drag-release-01/VERIFICATION.md`。

### 初次源码核验

- 基线 Swift 6.4.2 语法解析与 `git diff --check` 均退出 `0`。
- 修订后，`swiftc -frontend -parse native/Sources/ErosNative/LibraryFeedTable.swift` 和 `swiftc -frontend -parse -D DEBUG native/Sources/ErosNative/LibraryFeedTable.swift` 均退出 `0`。`git diff --check` 退出 `0`。
- `git diff --name-only HEAD -- native` 仅列出 `LibraryFeedTable.swift`。读取 `Info.plist` 得到 `CFBundleVersion=252`。修订后 Swift 文件 SHA-256 为 `e2ef096099cdb667dbb126d982e3a949071f21e6071dad5341b38978075c31fc`。

### Build272 构建、签装与数据核对

- 以 Build252 的列表修订为基线，把 `CFBundleVersion` 提升至 `272`，应用版本为 `0.20`。两份构建清单均核对了 746 项输入。冻结清单 SHA-256 为 `4275e34008faea326e9c598448bfe629048ae0df0c9430d14834973a9c8125c2`。
- `swift test --package-path native/Packages/ErosServices --skip-update --force-resolved-versions --jobs 4 --filter BoundNavigationReturnTests` 退出 `0`，8 项通过。Debug 和 Release 的 `xtool dev build`、`verify-ipa.py`、构建清单核验均退出 `0`。 WSL 本地记录见 `native/dist/build272-mainline-return-scroll-01/build-checks.json`。

| 核验产物 | SHA-256 |
| --- | --- |
| Debug 未签名 IPA | `8ddca17ec73dc022e20d6212090b2f0d77a8b64a00988b4eed7bde24f4a24c44` |
| Release 未签名 IPA | `7c2ed91bfd574ccc6edbfe55b9cf72d9d812b64be4207d51ded67a4778a762ca` |
| Release 原身份签名 IPA | `94fa4abe584393f71e3982c14008c0c4d4e8e79388f4de3236490b06ab28d4dc` |

- Release 复用 Build252 的开发证书、描述文件、应用与团队身份、钥匙串组和完整 entitlements。签名后核对了后台任务标识、Mach-O 节与包内资源。iOS 27.3（24C5049f）原配对设备覆盖安装命令退出 `0`，系统读回 Build272 与原签名身份。 WSL 本地记录见 `native/dist/build272-mainline-return-scroll-01/device-release-01/signed-release.json`、`native/dist/build272-mainline-return-scroll-01/device-release-01/rechecked-install-readback.json`。
- 安装前及两次安装后读回均为 109,114 个持久路径、106,849 个下载路径，路径增缺为 0。64 个下载抽样、数据库及附属文件、偏好文件的 SHA-256 一致。5 个 SQLite 库的完整性和外键检查通过。下载库计数一致，为 1,675 个任务、106,864 页、11 个文件夹。采用只读核对，未生成数据备份。 WSL 本地记录见 `native/dist/build272-mainline-return-scroll-01/device-release-01/rechecked-data-readback.json`。
- 安装服务报告的容器 UUID 改变，首次脚本因要求路径完全相同而退出 `1`。独立复核以同一已安装应用身份和实际数据清单为准，退出 `0`，两次安装后清单及哈希均与安装前一致。保留首次输出和复核记录。 WSL 本地记录见 `native/dist/build272-mainline-return-scroll-01/device-release-01/container-path-review.json`。

以上交付核验覆盖安装、版本、应用身份和数据。

<a id="phase2-build272-device-acceptance"></a>

### Build272 真机验收（2026-11-29）

**用户实测通过。** 用户在 iOS 27.3 上运行 Release Build272，确认从画廊详情返回后可以立即滑动列表。

## 快速或变速返回的封面缩回失步和标题交叠

**挂起（用户要求）。** Build271 上用户确认该现象仍存在。以下样本和隔离工程保留作后续取证入口。

- 原签名 Release252 的 `release252-manual-04` 在 iOS 27.3 录到两次缩回短末段。帧 `0050–0056`、`0172–0176` 记录详情快速离屏，帧 `0053` 与 `0175` 可见顶部露底和标题交叠。 WSL 本地记录见 `docs/ios27-native/phase-2/evidence/build252-release-manual-repro-01/README.md`。
- 变速返回的正样本 `after-state-01` 帧 `0371–0374` 记录末段缩回失步和标题交叠。`decel-pause-01` 另覆盖减速、停顿、再加速释放。 WSL 本地记录见 `docs/ios27-native/phase-2/evidence/build252-release-manual-repro-01/reacceleration.md`。
- 独立 `ZoomIsolation` 用公开 SwiftUI `NavigationStack`、`matchedTransitionSource`、原生 `.zoom` 和系统标题，在 iOS 27.2.1 与 27.3 复现同类异常。最小 UIKit 表格路径也复现。27.3 的极快与变速样本关键帧分别为 `250–256` 与 `278–299`。 WSL 本地记录见 `docs/ios27-native/phase-2/evidence/build252-release-manual-repro-01/zoom-isolation.md`。

证据支持系统 interactive zoom 的速度和完成时序，以及导航栏和 scroll-edge 合成参与。纯系统归因、具体私有实现及公开 API 的末段速度控制均未证实。原始录像、逐帧图像和采样哈希存于 WSL 的 `native/dist/` 原证据目录。
