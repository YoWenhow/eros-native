import SwiftUI

struct AppAcknowledgementsView: View {
    private struct Credit: Identifiable {
        let name: String
        let repository: String
        let contribution: String

        init(_ name: String, _ repository: String, _ contribution: String) {
            self.name = name
            self.repository = repository
            self.contribution = contribution
        }

        var id: String { repository.lowercased() }
        var url: URL { URL(string: "https://github.com/" + repository)! }
    }

    private static let credits: [Credit] = {
        let entries: [Credit] = [
            .init("Eros FE", "erosTeam/eros_fe", "原项目及站点交互参考"),
            .init("E-HentaiViewer", "kayanouriko/E-HentaiViewer", "原项目的 iOS 界面参考"),
            .init("EhViewer", "seven332/EhViewer", "原项目的站点交互参考"),
            .init("JHenTai", "jiangtian616/JHenTai", "下载分组、会话、阅读和标签参考"),
            .init("EhTagTranslation/Database", "EhTagTranslation/Database", "可选标签翻译数据"),
            .init("EhSyringe", "EhTagTranslation/EhSyringe", "站点设置用语参考"),
            .init("Aidoku", "Aidoku/Aidoku", "原生分页和封面转场参考"),
            .init("photo_view", "jiangtian616/photo_view", "JHenTai 使用的分页布局参考"),
            .init("MJRefresh", "CoderMJLee/MJRefresh", "下拉刷新行为参考"),
            .init("React Native", "react/react-native", "iOS 刷新控件参考"),
            .init("SwiftSoup", "scinfu/SwiftSoup", "随应用分发的 HTML 解析依赖"),
            .init("ZIPFoundation", "weichsel/ZIPFoundation", "随应用分发的 ZIP 依赖"),
            .init("GlobalRefresh-PiP", "Yoroin/GlobalRefresh-PiP", "刷新率与画中画的真机对照"),
            .init("gallery-dl", "mikf/gallery-dl", "原图地址变动的协议参考"),
            .init("xtool", "xtool-org/xtool", "Linux 与 WSL 的构建工具"),
            .init("OpenAppleMacros", "xtool-org/OpenAppleMacros", "构建 SDK 使用的 Swift 宏"),
            .init("Omarchy-Apple-Dev", "Pendia/Omarchy-Apple-Dev", "应用图标目录编译工具"),
            .init("AltStore Classic", "altstoreio/AltStore", "侧载软件源格式和加源协议"),
            .init("SideStore", "SideStore/SideStore", "侧载软件源兼容性和加源协议"),
            .init("Feather", "claration/feather", "侧载软件源解析和加源协议")
        ]
        var seen: Set<String> = []
        return entries.sorted {
            if $0.name.count != $1.name.count { return $0.name.count < $1.name.count }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }.filter { seen.insert($0.id).inserted }
    }()

    var body: some View {
        List {
            ForEach(Self.credits) { credit in
                Link(destination: credit.url) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: credit.name).appAccentForeground()
                        Text(verbatim: credit.contribution).font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
                .background(NativeMainScrollAnchor())
            }
        }
        .navigationTitle("致谢").navigationBarTitleDisplayMode(.inline)
        .nativeTabPage(returnsToParent: true)
    }
}
