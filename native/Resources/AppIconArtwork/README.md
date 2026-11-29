# EH 液态玻璃图标 · 圆头版

六个成品 SVG 均为 1024 × 1024 的方形画布，E 由四笔组成，H 由三笔组成。每笔的两端均为半圆，横竖相接处相互叠合。默认和深色采用紫色底和彩色玻璃。透明浅色和透明深色使用带 Alpha 通道的中性玻璃底。着色浅色和着色深色以紫色作为系统着色的示例。预览图用圆角显示主屏幕效果，SVG 画布保留完整方形。

## 用 Icon Composer 制作系统图标

1. 将 icon-composer-layers 文件夹里的七个纯色 SVG 按编号从后到前放入 iOS 的 1024 × 1024 画布。它们保留了在同一画布上的原始位置。01 为 E 长竖笔，02–03 为 H 的两条长竖笔，04–06 为 E 横笔，07 为 H 中横笔。
2. 默认背景可设为左上至右下的紫色渐变，颜色依次为 #AB75F1、#7444CA、#492694。深色背景可用 #32204E、#211433、#150D26。
3. 为各组使用 Individual 模式，在 Icon Composer 中应用 Liquid Glass。用表中颜色设置各笔画的 Dark 和 Mono。可以从 80% 的笔画不透明度开始预览，调整叠合处的透光感。
4. 在 Mono 预览中切换浅色、深色和着色。实际圆角、实时高光和折射由系统生成。[Apple 的 Icon Composer 指南](https://developer.apple.com/documentation/xcode/creating-your-app-icon-using-icon-composer)

| 笔画 | Default | Dark | Mono |
| --- | --- | --- | --- |
| 01 E 长竖 | #FF778D | #DB6880 | #DCDCDC |
| 02 H 左长竖 | #9BE673 | #88C46B | #FFFFFF |
| 03 H 右长竖 | #6FCBFF | #63ADDF | #FFFFFF |
| 04 E 上横 | #FFC371 | #DBA769 | #FFFFFF |
| 05 E 中横 | #F5E26F | #D2C167 | #FFFFFF |
| 06 E 下横 | #FA89D7 | #D677BE | #DCDCDC |
| 07 H 中横 | #67E9E3 | #5CC6C8 | #FFFFFF |

外观和画布规格参考 [Apple《采用 Liquid Glass》](https://developer.apple.com/cn/documentation/technologyoverviews/adopting-liquid-glass) 与 [App 图标设计指南](https://developer.apple.com/design/human-interface-guidelines/app-icons/)。

## 原生应用资源

AppIcon.icon 是原生分层源，带有三组笔画颜色和默认、深色、Mono 配置。Mono 用于 iOS 的透明与色调模式。六份成品 SVG 是外观参考图。

WSL 中使用 Pendia 的独立 actool，以 Swift 6.4.2 编译 tools/darwin-tools 子包，并让 rsvg-convert 2.60.0 在 PATH 中可用。编译器的仓库提交为 2f8c889ea4469a45ae8c93a0786d78608c8f4488，AssetKit 锁定于 705ce2f2b797835cf4bac65e0dff1e9ca37ba0bf。 [固定编译器源码](https://github.com/Pendia/Omarchy-Apple-Dev/tree/2f8c889ea4469a45ae8c93a0786d78608c8f4488/tools/darwin-tools)

从 native 目录编译至新的输出目录，核对 partial.plist 的 CFBundleIcons，替换 AppIconCatalog 中的两个产物。

    actool Resources/AppIconArtwork/AppIcon.icon --compile /path/to/output --platform iphoneos --target-device iphone --app-icon AppIcon --minimum-deployment-target 27.0 --output-partial-info-plist /path/to/output/partial.plist

旧式回退仍可在 WSL 以 python3 scripts/generate-icon.py 重生成。
