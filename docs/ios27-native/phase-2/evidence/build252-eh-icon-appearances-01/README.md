# Build252 主屏幕图标外观

Build251 的 IPA 只包含 AppIcon.png，Info.plist 只配置 CFBundleIconFile。上一轮的 SpringBoard 接口只读回主图，无法证明外观会切换。用户在原机实测多个档位仍显示同一主图。

## 修复与验包

将确认的七笔 EH SVG 制作为 AppIcon.icon，并编译 Default、Dark 和 Mono 三组图层栈。透明和色调的浅／深效果由 iOS 基于 Mono 实时渲染。xtool 将 Assets.car 和回退图放到 App 根目录，由 CFBundleIcons 注册主图。 [图标源码和编译方式](../../../../../native/Resources/AppIconArtwork/README.md) · [Apple Icon Composer](https://developer.apple.com/documentation/xcode/creating-your-app-icon-using-icon-composer)

Debug、Release 均包含相同的图标目录。验包读取了三个实际图层栈、七个笔画和主图标配置。旧 Build251 包仍可做历史验包，要求分层资源时会拒绝它。分发审计更新资源清单后重新核验原构建产物及原签名件，IPA 内容与此前构建一致。

## 真机覆盖与复测

原配对 iPhone 使用同一签名身份从 Build251 覆盖到 Build252。按要求仅做安装前后读回核验。108,980 个持久路径一致，其中 106,849 个下载路径一致。数据库、偏好和 64 个下载文件抽样的哈希一致，5 个 SQLite 库的完整性及外键检查通过。

在同一主屏幕文件夹逐档查看默认、深色、透明浅／深及色调浅／深，以实际桌面截图确认图标随档位变化。测试后恢复原「深色／自动」。 六档截图裁切 · [验证记录](verification.json)

完整构建、签装和截图日志留在忽略目录 native/dist/build252-eh-icon-appearances-01。
