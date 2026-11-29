# 二期增补开发规划

**当前交付 · Build272 真机验收通过（2026-11-29）。** 用户在 iOS 27.3 上确认从画廊详情返回后可以立即滑动资料库列表。快速或变速返回时的封面缩回失步和标题交叠继续挂起。 [§116 主线交付](#phase2-build272-return-scroll-acceptance) · [二期状态](STATUS.md#phase2-build252-return-scroll-mainline) · [验收与交付记录](evidence/build252-release-manual-repro-01/mainline-return-scroll.md#phase2-build272-device-acceptance)

<a id="phase2-build250-detail-title-progress"></a>

## 109. Build250 资料库详情标题与阅读进度（2026-11-26）

基于恢复的 Build248 定向修复两项显示。资料库将列表已有源标题带入详情，日文优先时等待尚未确定的日文标题。详情按钮跟随账号与画廊对应的已提交进度。Debug、Release 和相关回归通过，Release250 原身份覆盖安装及数据核验通过。

在原 iPhone 对照同一画廊，已复现 Build248 的原标题短暂显示和「继续 65」滞留问题。Build250 首个可读详情标题为日文，从第 65 页关闭阅读器后原详情显示「继续 65」，再打开回到第 65 页。资料库 tab 返回保持列表位置。用户确认 Build250 的两项修复符合预期。状态更新为已完成并验证。 验证与安装记录

### 0.20 (Build250) 公开发布（2026-11-26）

已将经过脱敏检查的原生源码快照和首发标签推送到公开仓库。IPA 以 Build250 验收源码为基线重建，版本字段为 0.20。在 GitHub 公开下载后核对 SHA-256 一致。 [GitHub Release](https://github.com/YoWenhow/eros-native/releases/tag/v0.20) · 脱敏与发布证据

<a id="phase2-build251-eh-app-icon"></a>

## 110. Build251 EH 圆头玻璃图标（2026-11-26）

E 合并为一竖三横，H 合并为两竖一横，七笔两端均为半圆。采用批准的默认 SVG 渲染 1024 × 1024 主图。安装包使用 xtool PNG 入口，验证只覆盖主图。后续真机发现其他档位也显示主图，见 §111。六种 SVG 和七个笔画层归档到原生源码。

Debug 和 Release 验包确认主图字节一致。原配对 iPhone 已同身份覆盖 Build250 至 Build251，安装前后数据库、偏好、下载路径及下载抽样核验通过。SpringBoard 已读回新版主图。 [Build251 验证证据](evidence/build251-eh-app-icon-01/README.md)

<a id="phase2-build252-eh-icon-appearances"></a>

## 111. Build252 修复主屏幕 EH 图标外观切换（2026-11-26）

确认 Build251 实际使用单 PNG，补齐 Icon Composer 图层、Assets.car、回退图和 CFBundleIcons 注册。编译、验包和分发审计覆盖实际资源及三套原生外观。原配对 iPhone 已按原签名覆盖 Build252，安装前后仅做数据读回核验。默认、深色、透明浅／深、色调浅／深的实际主屏幕显示已逐档核验。 [Build252 构建、覆盖安装和外观记录](evidence/build252-eh-icon-appearances-01/README.md)


<a id="phase2-build263-library-hosting"></a>

## 112. 资料库 SwiftUI hosting 适配探针 Build253–263（2026-11-28）

在进入探针阶段前，原签名 Build252 已取得快速或变速返回的封面缩回失步、标题交叠，以及返回后列表不能立即滑动的实机样本。公开 SwiftUI 最小工程在 iOS 27.2.1 与 27.3 复现了封面和标题失步，最小 UIKit 表格路径同样复现。保留原生 zoom 的 scroll-edge、标题及帧率候选均未解决该现象。 [手动复现与后续证据索引](evidence/build252-release-manual-repro-01/README.md)

先确认 iOS 27.3 已恢复原生产 0.20 Build252 前台，再在 iOS 27.2.1 上逐版验证独立资料库适配探针。最终 Build263 以 SwiftUI 列表／详情和 `UIViewRepresentable` 真实封面锚点接入自定义 UIKit percent-driven 转场，不依赖 representable 外观回调或 accessibility 猜测 frame。自动 HID 覆盖展开／缩回、极快与变速返回、取消、返回途中另一项、立即滚动和进场中反向；Reduce Motion 附加组仅做透明度交接，完成后恢复关闭。 [完整修正链、构建哈希与原始证据](evidence/build252-release-manual-repro-01/hosting-zoom.md)

本卡只记录独立探针，不表示生产 Build253 已交付。真实 LibraryFeedTable、全部路由、tab、BoundNavigationReturn、生产签装与数据核验仍为 NOT_RUN。生产源码和 Build252 未改，未提交或推送。


<a id="phase2-build265-real-library"></a>

## 113. 真实 LibraryFeedTable 与 tab 适配探针 Build264–265（2026-11-28）

在独立 Build263 hosting 基础上接入生产 `LibraryFeedTable`、`LibraryTabActions`、真实 `LibraryFeedRow.gallery` 和 `prepareNavigation()`，使用现有 ErosCore／ErosServices 及原样导航页归属实现。Build264 发现 pendingItem 在 didShow 内遇到非空 transitionCoordinator 而滞留；Build265 延至下一主线程轮次提交后，27.2.1 自动 HID 的核心转场、取消、另一项、立即滚动、tab 返回／回顶／刷新、进场中反向及 Reduce Motion 均通过。 [真实表格修正链、样本与哈希](evidence/build252-release-manual-repro-01/real-library.md)

生产源文件未改，复制件已逐哈希核对。真实网络内容、全部路由、BoundNavigationReturn、生产签装与数据核验仍为 NOT_RUN；本卡不是生产 Build265 修复交付。未提交或推送。

<a id="phase2-build266-269-cover-zoom-rollback"></a>

## 114. Build266–269 全局封面导航试验与回退（2026-11-28 至 29）

Build266 在生产导航控制器上试验自定义 animator 和 percent-driven 手势，完成过核心路由的自动采样。Build267–268 用于当时授权的恢复库和 owner 会话映射，Build269 调整了 transform。用户最终确认返回过快、缩回不完整，且下载文件夹返回根页时的动画和右滑手势丢失。整套全局方案被否决并撤回。 [生产试验与回退证据](evidence/build252-release-manual-repro-01/production-build266.md)

当时 iOS 27.2.1 恢复原签名 Release252，恢复数据与 owner 映射保留，原文件夹返回动画和右滑手势重新核对通过。封面缩回失步与标题交叠按用户决定挂起。

<a id="phase2-build270-271-return-scroll-candidate"></a>

## 115. Build270–271 返回后首次拖动的诊断与候选（2026-11-29）

Build270 将 RTP、HID 和 App 单调时钟对齐。同一已下载封面的立即拖动组已进入真实表格，但视口租约在 UIKit 返回完成前覆盖首次用户偏移，记录 16 次重写。返回完成后的对照组重写 0 次，两组保存偏移差为 `3.666667 pt`。提前提交 `path` 是否足以造成阻塞仍未证实。

Build271 在 `scrollViewWillBeginDragging` 清空视口租约与待执行恢复，立即拖动组重写降为 0 次。用户确认列表问题解决，同时确认封面末段失步仍存在。该候选和 DEBUG 遥测随后撤回，生产基线一度恢复 Build252。 [候选、验收与冻结交接](evidence/build271-viewport-drag-release-01/HANDOFF.md)

<a id="phase2-build272-return-scroll-acceptance"></a>

## 116. Build272 返回后立即滑动主线交付与验收（2026-11-29）

**已完成并验证。** 基于 Build252 接回真实拖动开始时释放视口租约与待执行恢复的局部改动。8 项导航返回回归通过，Debug、Release 和签名 Release IPA 核验通过。iOS 27.3 原配对设备同身份覆盖安装，持久路径、下载抽样、数据库和偏好经安装前后读回一致。

用户在 iOS 27.3 确认 Release Build272 从画廊详情返回后可以立即滑动列表。修复与验收已在 `codex/ios27-native` 本地提交为 `da72d34d`。快速或变速返回的封面缩回失步和标题交叠继续挂起。 [Build272 验收与交付证据](evidence/build252-release-manual-repro-01/mainline-return-scroll.md#phase2-build272-device-acceptance)
