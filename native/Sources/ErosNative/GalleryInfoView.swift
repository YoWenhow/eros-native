import SwiftUI
import UIKit
import ErosCore
import ErosServices

struct GalleryInformation: Identifiable {
    enum Field: String, CaseIterable {
        case galleryID = "画廊编号"
        case token = "画廊令牌"
        case url = "画廊链接"
        case englishTitle = "英文标题"
        case japaneseTitle = "日文标题"
        case cover = "封面链接"
        case category = "分类"
        case uploader = "上传者"
        case posted = "发布日期"
        case language = "语言"
        case pages = "页数"
        case fileSize = "文件大小"
        case favoriteCount = "收藏次数"
        case favorited = "是否已收藏"
        case favoriteGroup = "网站收藏夹"
        case ratingCount = "评分人数"
        case rating = "平均评分"
        case torrentCount = "种子数量"
    }

    struct WebsiteFavorite {
        let isFavorite: Bool
        let groupTitle: String?
    }

    let detail: GalleryDetail
    let url: URL?
    var id: GalleryReference { detail.summary.reference }

    func value(for field: Field, websiteFavorite: WebsiteFavorite? = nil) -> String? {
        let summary = detail.summary
        let sourceTitles = detail.sourceTitles ?? summary.sourceTitles
        let metadata = detail.infoMetadata
        switch field {
        case .galleryID: return String(id.key.galleryID.value)
        case .token: return id.token.value
        case .url: return url?.absoluteString
        case .englishTitle: return sourceTitles?.gn
        case .japaneseTitle: return sourceTitles?.gj
        case .cover: return summary.coverURL?.absoluteString
        case .category: return summary.category
        case .uploader: return summary.uploader
        case .posted: return summary.postedAt?.formatted(Self.timestampStyle)
        case .language: return metadata?.language
        case .pages: return summary.pageCount.map { String($0.value) }
        case .fileSize: return metadata?.fileSize
        case .favoriteCount: return metadata?.favoriteCount.map { String($0.value) }
        case .favorited: return websiteFavorite.map { $0.isFavorite ? "是" : "否" }
        case .favoriteGroup: return websiteFavorite?.groupTitle
        case .ratingCount: return metadata?.ratingCount.map { String($0.value) }
        case .rating: return summary.rating?.formatted(.number.precision(.fractionLength(0...2)))
        case .torrentCount: return metadata?.torrentCount.map { String($0.value) }
        }
    }

    private static let timestampStyle = Date.VerbatimFormatStyle(
        format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian))
}

private struct GalleryInfoMetric: Identifiable {
    let field: GalleryInformation.Field
    let value: String?
    let unit: String?
    var id: GalleryInformation.Field { field }

    var accessibilityText: String {
        let description = if let value {
            [value, unit].compactMap { $0 }.joined(separator: " ")
        } else {
            field == .language ? (unit ?? "暂无") : "暂无"
        }
        return "\(field.rawValue) \(description)"
    }
}

enum GalleryInfoValueFormat {
    private static let languageCodes = [
        "japanese": "ja", "english": "en", "chinese": "zh", "simplified chinese": "zh",
        "traditional chinese": "zh", "dutch": "nl", "french": "fr", "german": "de",
        "hungarian": "hu", "italian": "it", "korean": "ko", "polish": "pl",
        "portuguese": "pt", "russian": "ru", "spanish": "es", "thai": "th", "vietnamese": "vi"
    ]
    private static let chinese = Locale(identifier: "zh_Hans")

    static func language(_ raw: String?) -> (value: String?, unit: String?) {
        guard let raw else { return (nil, nil) }
        var words = raw.lowercased().split(whereSeparator: \.isWhitespace)
        if words.last == "tr" || words.last == "rw" { words.removeLast() }
        let language = words.joined(separator: " ")
        switch language {
        case "n/a", "na": return ("N/A", "不适用")
        case "speechless": return ("N/A", "无对白")
        case "other": return (nil, "其他语言")
        default: break
        }
        guard let code = languageCodes[language] else { return (nil, nil) }
        return (code.uppercased(), code == "zh" ? "汉语" : chinese.localizedString(forLanguageCode: code))
    }

    static func fileSize(_ raw: String?) -> (value: String?, unit: String?) {
        guard let raw, let unitStart = raw.firstIndex(where: \.isLetter) else { return (raw, nil) }
        let value = raw[..<unitStart].trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.last?.isNumber == true else { return (raw, nil) }
        return (value, String(raw[unitStart...]))
    }
}

struct GalleryInfoBar: View {
    let information: GalleryInformation
    let open: () -> Void
    @Environment(\.displayScale) private var displayScale

    private var metrics: [GalleryInfoMetric] {
        let language = GalleryInfoValueFormat.language(information.value(for: .language))
        let size = GalleryInfoValueFormat.fileSize(information.value(for: .fileSize))
        return [
            .init(field: .favoriteCount, value: information.value(for: .favoriteCount), unit: "次"),
            .init(field: .language, value: language.value, unit: language.unit),
            .init(field: .ratingCount, value: information.value(for: .ratingCount), unit: "人"),
            .init(field: .pages, value: information.value(for: .pages), unit: "页"),
            .init(field: .fileSize, value: size.value, unit: size.unit)
        ]
    }

    var body: some View {
        let metrics = metrics
        Button(action: open) {
            GalleryInfoColumns {
                ForEach(metrics) { metric in
                    VStack(spacing: 4) {
                        columnLine(metric.field.rawValue, font: .caption2)
                        columnLine(metric.value ?? "—", font: .headline.monospacedDigit())
                        columnLine(metric.unit ?? " ", font: .caption2)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .padding(.horizontal, 4)
                    .overlay(alignment: .trailing) {
                        if metric.id != metrics.last?.id {
                            Rectangle().fill(Color(uiColor: .separator))
                                .frame(width: 1 / displayScale)
                                .padding(.vertical, 4)
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("画廊信息")
        .accessibilityValue(metrics.map(\.accessibilityText).joined(separator: "，"))
        .accessibilityHint("打开完整画廊信息")
    }

    private func columnLine(_ value: String, font: Font) -> some View {
        let text = Text(verbatim: value).font(font).lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        return ViewThatFits(in: .horizontal) {
            text
            text.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).clipped()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct GalleryInfoColumns: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let count = CGFloat(subviews.count)
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = proposed
        } else {
            width = (subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0) * count
        }
        let column = ProposedViewSize(width: width / count, height: nil)
        let height = subviews.map { $0.sizeThatFits(column).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let width = bounds.width / CGFloat(subviews.count)
        let column = ProposedViewSize(width: width, height: bounds.height)
        for (index, subview) in subviews.enumerated() {
            let point = CGPoint(x: bounds.minX + CGFloat(index) * width, y: bounds.minY)
            subview.place(at: point, anchor: .topLeading, proposal: column)
        }
    }
}

struct GalleryInfoView: View {
    let information: GalleryInformation
    let websiteFavorites: RemoteFavoriteEditorModel?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appAccent) private var accent
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copyFeedback: UUID?
    private static let minimumRowHeight: CGFloat = 33
    private static let copyMessage = "已复制到剪贴板"

    private var websiteFavorite: GalleryInformation.WebsiteFavorite? {
        guard let form = websiteFavorites?.form else { return nil }
        return GalleryInformation.WebsiteFavorite(isFavorite: form.isFavorite, groupTitle: form.selectedGroupTitle)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(GalleryInformation.Field.allCases, id: \.self) { field in
                        Group {
                            if let value = information.value(for: field, websiteFavorite: websiteFavorite) {
                                Button { copy(value) } label: {
                                    infoRow(field, value: value)
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("复制此项")
                            } else {
                                infoRow(field, value: nil)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(field.rawValue)
                                    .accessibilityValue("暂无")
                            }
                        }
                        .listRowInsets(.vertical, 6)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .environment(\.defaultMinListRowHeight, Self.minimumRowHeight)
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("画廊信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if copyFeedback != nil {
                Label(Self.copyMessage, systemImage: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .accessibleGlass(in: Capsule(), interactive: false)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(reduceMotion ? .opacity : .offset(y: 8).combined(with: .opacity))
            }
        }
        .task(id: copyFeedback) {
            guard let ticket = copyFeedback else { return }
            do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
            guard !Task.isCancelled, copyFeedback == ticket else { return }
            withAnimation(.easeOut(duration: 0.18)) { copyFeedback = nil }
        }
    }

    private func infoRow(_ field: GalleryInformation.Field, value: String?) -> some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return layout {
            Text(field.rawValue).font(.subheadline.weight(.medium))
                .fixedSize(horizontal: !stacked, vertical: true)
            Text(verbatim: value ?? "—").font(.subheadline)
                .foregroundStyle(value == nil ? Color.secondary : accent.resolvedTint)
                .multilineTextAlignment(stacked ? .leading : .trailing)
                .frame(maxWidth: .infinity, alignment: stacked ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: Self.minimumRowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func copy(_ value: String) {
        UIPasteboard.general.string = value
        withAnimation(.easeOut(duration: 0.18)) { copyFeedback = UUID() }
        AccessibilityNotification.Announcement(Self.copyMessage).post()
    }
}
