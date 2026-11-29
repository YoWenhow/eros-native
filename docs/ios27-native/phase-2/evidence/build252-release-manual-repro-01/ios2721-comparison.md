# iOS 27.2.1 跨版本对照（2026-11-28）

## 设备、包与对照条件

- 新配对设备读回 iOS **27.2.1（24B156）**，开发者模式已启用，配对有效。
- 调试服务读回 `REDUCE_MOTION = False`，未开启“减弱动态效果”。
- 安装并读回 Eros Native **0.20 Build252**。使用与原设备恢复时完全相同的 Release 签名 IPA，SHA-256 为 `49819371c78922207956f732e0b282c97110ac1ba7d41584921dab109aa8cac5`；对应未签名包为 `c64f7193f9462fa4ced6c11f78ded93b3299ec9ccc37b86dee4d65002481d595`。
- 原描述文件已经包含新设备，证书、Team、Keychain 和 entitlements 无需改变，没有重新签名或修改描述文件。
- 权威源码仍为 `codex/ios27-native`、HEAD `4508be0dbc35cdf8488b7caed43c20a972acff1f`，本轮没有修改 native 源码。
- 使用同一资料库来源，封面已加载。重启后资料库发生网络刷新，因此跨系统比较以相同 Build、默认原生 zoom、相同资料库布局及相同手势类型为条件，不声称所有封面项目始终相同。

安装、启动、辅助功能读回及失败记录保存在 ignored `native/dist/build252-ios2721-comparison-01/`。设备 UDID 不写入公开文档。

## 有效手工样本

正式结论只使用用户直接在触摸屏上完成的 `manual-decel-01`，不把自动 HID 的未触发样本当作 App 阴性结果。

实际采样与解码命令：

```bash
native/dist/build242-native-ui-01/environment/venv/bin/python \
  native/dist/build252-ios2721-comparison-01/tools/record.py \
  manual-decel-01 wait.txt 30
native/dist/build242-native-ui-01/environment/venv/bin/python \
  native/dist/build252-ios2721-comparison-01/tools/decode-video.py manual-decel-01
```

`wait.txt` 不注入触摸。录像命令、脚本 SHA-256 和完整参数保存在 `manual-decel-01-capture-command.json`，原始 RTP 为 `runtime/manual-decel-01.private.rtp`。

- RTP SHA-256：`f0ddf74f29d51d1239307ae40374e8a1432d95c4ce204e725496b9fbe368f000`。
- 30 秒录像，RTP 0 缺包；1,195 个 access units，解码 1,195 帧。
- 录像中可见 5 次有效详情返回，突变区域分别从帧 495、706、858、997、1126 附近开始。五次均出现相同的转场末段失步，而非只出现一次。

第一组完整帧：

| 帧 | 相对录像时间 | 画面事实 |
| --- | ---: | --- |
| 494 | 8.267 s | 详情仍稳定显示。 |
| 495–498 | 8.283–8.333 s | 返回末段突然开始，详情快速向右退出并缩小，列表同时显现。 |
| 500 | 8.367 s | 顶部大号“资料库”已出现，详情导航栏的返回／分享控件仍残留，顶部可见黑色底层。 |
| 502–516 | 8.400–8.633 s | 详情面板继续向右离开，未形成连续、稳定地缩回封面的末段；标题和导航控件与列表大号标题处于不一致阶段。 |

后续四组在帧 706–714、858–866、997 附近及 1126 附近重复相同的横移、缩回失步和标题栏交叠。完整帧、顶部裁剪图及连续帧差分均保留在同一 `runtime/`；这些图片包含真实资料库内容，只作为私有诊断证据。

## 自动 HID 尝试的边界

- 旧脚本的 `x=2085` 起点在这台设备上未触发返回。
- `x=0` 的 1.2 秒慢速拖动可以触发返回；自定义极快曲线及减速→停顿→加速曲线未被边缘手势识别器稳定接受。
- `fast-01b`、`slow-01`、`fast-edge-01`、`decel-edge-01`、`decel-clean-01b`、`fast-standard-01` 等不能记作“异常未复现”。
- 慢速 HID 样本还出现返回后的再次进入。由于自动触摸释放与人工触摸并不等价，该现象不纳入本次跨系统 App 结论，需单独验证。
- 首次录像因重启后 Developer Disk Image 未挂载而失败；自动挂载成功后才取得有效录像。失败日志均保留。

## 能支持与不能支持的结论

1. **同一 Build252 的异常不是 iOS 27.3 独有。** 在 27.2.1 的人工变速返回中，也取得横移为主、封面缩回与列表显现失步、顶部标题交叠及露底的同帧正样本。
2. 两台系统均出现，强烈支持原生 interactive zoom 与 UIKit 导航栏／scroll-edge 的系统合成路径参与原因，而不是仅由 27.3 的单一系统回归造成。
3. 跨系统对照仍包含生产 App 的 matched source、导航层级和 scroll-edge 配置。后续公开 SwiftUI 最小工程也复现了同类现象，证实该现象可脱离 Eros 业务代码独立发生。纯系统归因和具体私有实现仍未证实。 [最小复现](zoom-isolation.md)
4. 本轮没有验证crossFade、额外遮罩、固定等待或全局 binding 能修复问题，也没有实施正式修复。默认原生封面 zoom、列表位置和返回代次保护保持原状。
