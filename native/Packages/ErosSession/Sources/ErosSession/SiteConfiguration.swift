import Foundation
import ErosCore

public struct SiteConfigurationProfile: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let canSelect: Bool
}

public enum SiteConfigurationGroup: String, Sendable {
    case imageLoading = "图像加载设置"
    case imageSize = "图像大小设置"
    case galleryName = "图库显示名称"
    case archiver = "归档设置"
    case frontPageSearch = "首页 / 搜索设置"
    case optionalUI = "可选 UI 元素"
    case favorites = "收藏"
    case searchResultCount = "搜索结果数"
    case thumbnailSettings = "缩略图设置"
    case coverScaling = "封面缩放"
    case ratings = "评分"
    case tagWatching = "标签订阅阈值"
    case tagFiltering = "标签过滤阈值"
    case filterRemovalCount = "显示过滤数量"
    case tagNamespaces = "排除标签命名空间"
    case languages = "排除语言"
    case uploaders = "排除上传者"
    case viewport = "移动端虚拟宽度"
    case comments = "图库评论"
    case tags = "图库标签"
    case thumbnailLabels = "图库缩略图标签"
    case multiPageViewer = "多页查看器"
}

public struct SiteConfigurationField: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let enabled: Bool
    }

    public enum Editor: Equatable, Sendable {
        case text(multiline: Bool, maximumLength: Int?)
        case toggle(String)
        case binaryToggle(on: String, off: String)
        case choice([Option], multiple: Bool)
    }

    public let id: String
    public let title: String
    public let group: SiteConfigurationGroup
    public let help: String?
    public let placeholder: String?
    public let editor: Editor
    public let canEdit: Bool
    public let values: [String]

    func accepts(_ values: [String]) -> Bool {
        guard canEdit else { return false }
        switch editor {
        case .text(let multiline, let maximumLength):
            guard values.count == 1, let value = values.first,
                  value.utf8.count <= 65_536, !value.contains("\0") else { return false }
            if !multiline, value.rangeOfCharacter(from: .newlines) != nil { return false }
            return maximumLength.map { value.utf16.count <= $0 } ?? true
        case .toggle(let checkedValue):
            return values.isEmpty || values == [checkedValue]
        case .binaryToggle(let on, let off):
            return values == [on] || values == [off]
        case .choice(let options, let multiple):
            return (multiple || values.count == 1) && Set(values).count == values.count &&
                Set(values).isSubset(of: Set(options.filter(\.enabled).map(\.id)))
        }
    }

    func hasSameCapability(as other: Self) -> Bool {
        id == other.id && editor == other.editor && canEdit == other.canEdit
    }
}

public struct SiteConfigurationLanguage: Equatable, Identifiable, Sendable {
    public enum Column: String, CaseIterable, Sendable {
        case original = "原始"
        case translation = "翻译"
        case rewrite = "改写"
        case all = "所有"
    }

    public let id: String
    public let title: String
    public let original: SiteConfigurationField?
    public let translation: SiteConfigurationField?
    public let rewrite: SiteConfigurationField?
    public let canSelectAll: Bool

    public var fields: [SiteConfigurationField] {
        [original, translation, rewrite].compactMap { $0 }
    }

    public func field(for column: Column) -> SiteConfigurationField? {
        switch column {
        case .original: original
        case .translation: translation
        case .rewrite: rewrite
        case .all: nil
        }
    }
}

public struct SiteConfigurationPage: Equatable, Sendable {
    public let scope: SessionScope
    public let profiles: [SiteConfigurationProfile]
    public let selected: SiteConfigurationProfile
    public let defaultID: String
    public let canManage: Bool
    public let fields: [SiteConfigurationField]
    public let languages: [SiteConfigurationLanguage]
    public let excludedUploaderLimit: Int?

    func at(_ scope: SessionScope) -> Self {
        Self(scope: scope, profiles: profiles, selected: selected, defaultID: defaultID,
             canManage: canManage, fields: fields, languages: languages,
             excludedUploaderLimit: excludedUploaderLimit)
    }
}

public enum SiteConfigurationChange: Sendable {
    case select(String)
    case create(String)
    case rename(String)
    case makeDefault
    case delete
    case save([String: [String]])
}

public enum SiteConfigurationFailure: Error, Equatable, Sendable {
    case challenge
    case unknownForm
    case staleForm
    case busy
    case unconfirmed
}
