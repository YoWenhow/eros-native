import Foundation

struct SiteConfigurationLabels: Sendable {
    let group: SiteConfigurationGroup
    let title: String
    var help: String? = nil
    var options: [String: String] = [:]

    static func field(_ name: String) -> Self? {
        if let labels = fields[name] { return labels }
        if let category = defaultCategories[name] {
            return Self(group: .frontPageSearch, title: category)
        }
        if name.hasPrefix("favorite_"), let index = Int(name.dropFirst("favorite_".count)), (0...9).contains(index) {
            return Self(group: .favorites, title: "收藏夹 \(index)")
        }
        if name.hasPrefix("xl_"), Int(name.dropFirst(3)) != nil {
            return Self(group: .languages, title: "")
        }
        if name.hasPrefix("xn_"), let index = Int(name.dropFirst("xn_".count)), (1...50).contains(index) {
            return Self(group: .tagNamespaces, title: "")
        }
        return nil
    }

    static let defaultCategories = [
        "ct_doujinshi": "同人志", "ct_manga": "漫画", "ct_artistcg": "画师CG", "ct_gamecg": "游戏CG",
        "ct_western": "西方", "ct_non-h": "无H", "ct_imageset": "图集", "ct_cosplay": "Cosplay",
        "ct_asianporn": "亚洲色情", "ct_misc": "杂项"
    ]

    static let tagNamespaces = [
        "artist": "画师", "group": "社团", "parody": "原作", "character": "角色",
        "cosplayer": "角色扮演者", "female": "女性", "male": "男性", "mixed": "混合",
        "other": "其他", "reclass": "重新分类", "language": "语言", "temp": "临时"
    ]

    static let languages = [
        "Japanese": "日语", "English": "英语", "Chinese": "汉语", "Dutch": "荷兰语",
        "French": "法语", "German": "德语", "Hungarian": "匈牙利语", "Italian": "意大利语",
        "Korean": "韩语", "Polish": "波兰语", "Portuguese": "葡萄牙语", "Russian": "俄语",
        "Spanish": "西班牙语", "Thai": "泰语", "Vietnamese": "越南语", "Other": "其他"
    ]

    private static let fields: [String: Self] = [
        "uh": Self(group: .imageLoading, title: "H@H 加载方式",
            options: ["0": "任意客户端", "1": "仅默认端口的客户端", "2": "否（HTTPS）", "3": "否（HTTP）"]),
        "co": Self(group: .imageLoading, title: "H@H 区域",
            help: "网站根据检测到的位置分配 H@H 区域。使用代理或希望从其他区域加载图像时，可以手动选择。",
            options: ["": "自动检测", "NL": "欧洲", "US": "北美洲", "BR": "南美洲",
                      "JP": "亚洲", "AU": "大洋洲", "CN": "中国地区"]),
        "xr": Self(group: .imageSize, title: "水平分辨率",
            help: "网站在线阅读时通常会将图像重采样至桌面端 1280 像素或移动端 800 像素宽。",
            options: ["0": "自动", "1": "800x", "3": "1280x", "4": "1920x", "5": "2560x"]),
        "oi": Self(group: .imageSize, title: "图像加载优先级",
            help: "原图超过所选分辨率的宽度（自动除外），或大于 10 MiB（一年前发布的图库为 4 MiB）时，仍会加载重采样版本。",
            options: ["0": "优先加载重采样版本", "1": "优先加载原图"]),
        "rx": Self(group: .imageSize, title: "宽／横向（px）"),
        "ry": Self(group: .imageSize, title: "高／纵向（px）",
            help: "可限制浏览器中图像的最大显示尺寸，缩放不会重新采样。填 0 表示不限。"),
        "tl": Self(group: .galleryName, title: "默认标题",
            help: "许多图库同时提供英文或罗马音标题与日文标题。",
            options: ["0": "默认标题（英文／罗马音）", "1": "日文标题"]),
        "ar": Self(group: .archiver, title: "归档下载方式",
            help: "默认由您选择原始或重采样画质并确认费用，然后点击或复制下载链接。",
            options: ["0": "手动选择，手动下载", "1": "手动选择，自动下载",
                      "2": "原始画质，手动下载", "3": "原始画质，自动下载",
                      "4": "重采样画质，手动下载", "5": "重采样画质，自动下载"]),
        "dm": Self(group: .frontPageSearch, title: "首页和搜索页显示方式",
            options: ["3": "最小化", "4": "最小化 + 关注标签", "0": "紧凑 + 标签",
                      "2": "扩展", "1": "缩略图"]),
        "pp": Self(group: .frontPageSearch, title: "搜索范围指示器",
            options: ["0": "普通", "1": "禁用"]),
        "xn_0": Self(group: .optionalUI, title: "在图库详情页启用缩略图选择器",
            help: "部分旧版界面元素默认关闭，可以在此重新启用。"),
        "fs": Self(group: .favorites, title: "默认排序",
            options: ["0": "按图库最近更新时间", "1": "按收藏时间"]),
        "rc": Self(group: .searchResultCount, title: "每页结果数",
            help: "适用于索引和搜索页面。增加每页结果数量需要 Hath Perk「页面扩大」。",
            options: ["0": "25 个", "1": "50 个", "2": "100 个",
                      "25": "25 个", "50": "50 个", "100": "100 个"]),
        "lt": Self(group: .thumbnailSettings, title: "悬停加载缩略图",
            help: "适用于网站首页的最小化和紧凑列表模式。",
            options: ["0": "鼠标悬停时", "1": "页面加载时"]),
        "ts": Self(group: .thumbnailSettings, title: "缩略图大小",
            options: ["0": "自动", "2": "小图", "1": "普通"]),
        "tr": Self(group: .thumbnailSettings, title: "缩略图行数",
            help: "可为访问的图库设定默认缩略图大小和行数。",
            options: ["0": "4", "1": "8", "2": "20", "3": "40"]),
        "tp": Self(group: .coverScaling, title: "封面缩放（%）",
            help: "网站采用缩略图或扩展列表模式时，可在 75% 至 150% 之间调整图库封面大小。"),
        "ru": Self(group: .ratings, title: "星级颜色",
            help: "默认 2 星及以下为红色，2.5 至 4 星为绿色，4.5 至 5 星为蓝色。可填写五个字母，每个字母对应一颗星。R、G、B、Y 分别代表红、绿、蓝、黄。"),
        "wt": Self(group: .tagWatching, title: "订阅阈值",
            help: "在「我的标签」中给关注的标签设置正权重。最近上传的图库达到此权重总和时会出现在「订阅」中，范围为 0 至 9999。"),
        "ft": Self(group: .tagFiltering, title: "过滤阈值",
            help: "可在「我的标签」中用负权重过滤标签。图库的标签权重总和低于此值时会被过滤，范围为 −9999 至 0。"),
        "tf": Self(group: .filterRemovalCount, title: "显示过滤数量",
            help: "在网页上显示自定义过滤器从当前页面移除的图库数量。",
            options: ["0": "是", "1": "否"]),
        "xu": Self(group: .uploaders, title: "上传者用户名",
            help: "每行填写一个用户名。这些上传者的图库会从列表及搜索结果中隐藏。"),
        "vp": Self(group: .viewport, title: "虚拟宽度（px）",
            help: "网站通常根据移动设备的 DPI 自动计算。缩略图比例为 100% 时，常用宽度为 640 至 1400 px。"),
        "cs": Self(group: .comments, title: "评论排序",
            options: ["0": "最早的评论", "1": "最近的评论", "2": "分数最高"]),
        "sc": Self(group: .comments, title: "显示评论投票数",
            options: ["0": "悬停或点击时", "1": "总是"]),
        "tb": Self(group: .tags, title: "图库标签排序",
            options: ["0": "按字母排序", "1": "按标签权重"]),
        "pn": Self(group: .thumbnailLabels, title: "缩略图标签",
            help: "在图库详情页的缩略图下方显示。",
            options: ["0": "无", "1": "仅页码", "2": "页码 + 名称"]),
        "qb": Self(group: .multiPageViewer, title: "总是使用多页查看器",
            help: "关闭后，仍可从网站手动启动多页查看器。",
            options: ["0": "否", "1": "是"]),
        "ms": Self(group: .multiPageViewer, title: "显示样式",
            help: "左对齐与居中对齐仅在图像宽于浏览器时缩小。适应宽度会始终将图像缩放到浏览器宽度。",
            options: ["0": "左对齐", "1": "居中对齐", "2": "居中并适应宽度"]),
        "mt": Self(group: .multiPageViewer, title: "缩略图侧栏",
            options: ["0": "显示", "1": "隐藏"])
    ]
}
