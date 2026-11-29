# 保留原生 zoom 的候选修复验证（2026-11-28）

## 结论

本轮没有找到可以安全送入生产的保留原生 zoom 的最小修复。

在最小工程中，hard scroll-edge、inline 根标题、限制 60 Hz，以及这些条件的组合，均未能消除变速返回末段的横移／封面缩回失步和导航栏不同步。新二进制的默认模式仍稳定复现，因此候选失败不是基线消失或采样条件变松。

本轮使用的公开 `ZoomNavigationTransition.zoom(sourceID:in:)` 未验证可用的末段速度、交互完成时机或动画曲线控制。继续通过私有边缘手势、转场速度或全局视图时序干预，不再是同等级别的最小、低风险修复。

## 对照方法

候选只加入 `native/Prototypes/ZoomIsolation`，生产 `native/Sources/ErosNative/` 未改。所有有效候选样本均在 iOS 27.3（24C5049f）、Reduce Motion 关闭、SwiftUI List＋原生 zoom、无 Tab 下，用同一 `return-decel.txt` 自动 HID：650 ms 减速、250 ms 停顿、90 ms 加速释放。

- 默认基线另用 `return-fast-2085.txt` 做极快释放，仍复现。
- `hard-edge-fast-01` 没有发生返回，不计作通过；随后连续变速样本有效并复现。
- 详情页显示当前 list、transition、edge、title 和 tab 参数，避免混组。
- 每个样本 RTP 0 缺包，完整原始 RTP、全部帧和实际命令保存在 ignored `native/dist/build252-zoom-isolation-fix-01/`。

启动形式：

```bash
pymobiledevice3 developer dvt launch \
  'org.erosnative.zoomprobe --hard-edge --inline-title' --userspace
```

## 候选结果

| 候选 | 样本 | 有效帧 | 结果 |
| --- | --- | ---: | --- |
| 默认 automatic edge＋large title | `baseline-fast-01` | 577 | 极快释放仍复现，基线有效 |
| 仅根页 hard-edge | `hard-edge-decel-01` | 584 | 复现，不能修复 |
| inline 根标题 | `inline-title-decel-01` | 581 | 复现；还丢失原大标题，不可接受为修复 |
| `CADisableMinimumFrameDurationOnPhone=false` | `60hz-decel-01` | 571 | 60 Hz 下仍复现 |
| 根页＋详情同时 hard-edge | `hard-both-decel-01` | 581 | 复现，覆盖详情 ScrollView 后仍无效 |
| 双侧 hard-edge＋inline title | `hard-inline-decel-01` | 534 | 组合仍复现，不能修复 |

可见关键区域：

- 默认基线：帧 241 的突变，以及 250–260 的列表／标题状态切换。
- 根页 hard-edge：帧 241–242、286–300。
- inline title：帧 241–242、286–302。
- 60 Hz：帧 252–253、295–311。
- 双侧 hard-edge：帧 243–244、288–302。
- 组合：帧 204–205、250–266。

这些样本都保留原生 `.zoom(sourceID:in:)` 和同一个封面 matched source，没有以 automatic、crossFade 或禁用返回手势替代。

## 构建标识

初始候选包（root hard-edge／inline-title）：

- unsigned `66815110960ef485636249ef77b1a03f07b554253246c97c2e87c1e14d14d552`
- signed `6f157468dbfc7fa8ea2fed2d0ff755188412189c3e1e51837ecd44aad62342ad`

60 Hz 包：

- unsigned `ce50c6e534f7dd23d9d443d37977cce81e6898930a98fac648624b58afcffe08`
- signed `c3c1f4ed16a3c31669afc0fffa67a26710bcc362665b1e43662e2102da3f9e93`

最终双侧 hard-edge／组合包：

- unsigned `97fdc64dd000e0f796860a8b81f509f86d06d79a31d1063513b9ef571cfb6930`
- signed `5fec37e3d089ebe301e790760f10af1fb430d68b8d21129709d16fc3fa817149`
- `ZoomIsolationApp.swift` SHA-256 `601ff5a54baa29e2954fa9f35ae7a4816b3e9eb8c8b802f536f2ecdc04c6173d`

三个未签名包均通过现有 IPA 结构核验，签名包使用同一独立 Bundle ID 和匹配描述文件。

## 生产建议与回归风险

1. **不应用这些候选。** 它们既改变外观或帧率，又没有修复目标问题，只会增加回归面。
2. 不把 hard-edge、inline-title、60 Hz 或组合描述成“有所改善”；完整帧仍显示目标失步。
3. 不把私有手势拦截、强制禁用系统交互、修改窗口／转场速度或额外遮罩当作下一步最小修复。这些做法会影响返回取消、二次点击、列表位置和返回代次保护，风险明显高于候选配置。
4. 最小工程和默认正样本作为后续取证材料保留。后来尝试的生产自定义转场已整体撤回。封面问题继续挂起。 [撤回记录](production-build266.md)
5. 27.3 已切回原 Eros Native 前台。生产 Build252、数据和源码未改，未提交或推送。
