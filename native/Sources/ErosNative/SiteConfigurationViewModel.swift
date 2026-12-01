import Foundation
import Observation
import ErosCore
import ErosSession

@MainActor @Observable
final class SiteConfigurationViewModel {
    @ObservationIgnored private let service: SiteConfigurationService
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ticket: UUID?
    @ObservationIgnored private var attemptedScope: SessionScope?
    private(set) var scope: SessionScope?
    private var lastPage: SiteConfigurationPage?
    private(set) var edits: [String: [String]] = [:]
    private(set) var busy = false
    private(set) var needsReload = false
    private(set) var message: String?

    init(service: SiteConfigurationService) { self.service = service }

    var page: SiteConfigurationPage? {
        guard let scope, let lastPage, lastPage.scope.storage == scope.storage,
              lastPage.scope.generation >= scope.generation else { return nil }
        return lastPage
    }

    var hasChanges: Bool { !edits.isEmpty }

    func observe(_ next: SessionScope?) {
        if next?.storage != scope?.storage {
            stop()
        }
        scope = next
        loadIfNeeded()
    }

    func stop() {
        task?.cancel()
        task = nil
        ticket = nil
        attemptedScope = nil
        scope = nil
        lastPage = nil
        edits = [:]
        busy = false
        needsReload = false
        message = nil
    }

    func values(for field: SiteConfigurationField) -> [String] { edits[field.id] ?? field.values }

    func edit(_ field: SiteConfigurationField, values: [String], scope: SessionScope) {
        guard !busy, field.canEdit, page?.scope == scope else { return }
        edits[field.id] = values == field.editableValues ? nil : values
    }

    func discard() {
        edits = [:]
    }

    func reload() {
        guard let scope = page?.scope ?? scope else { return }
        run(scope: scope, keepingDraft: true) { try await $0.load(scope: scope) }
    }

    func refreshAfterWeb(scope: SessionScope, selectedID: String?) {
        guard scope == (page?.scope ?? self.scope) else { return }
        run(scope: scope, keepingDraft: false) { try await $0.refreshAfterWeb(scope: scope, selectedID: selectedID) }
    }

    func change(_ change: SiteConfigurationChange) {
        guard let page, !needsReload else { return }
        let success: String
        switch change {
        case .select: success = "已切换配置"
        case .create: success = "已新建配置"
        case .rename: success = "已改名"
        case .makeDefault: success = "已设为默认配置"
        case .delete: success = "已删除配置"
        case .save: success = "已保存"
        }
        run(scope: page.scope, keepingDraft: false, success: success) { try await $0.change(change, page: page) }
    }

    private func loadIfNeeded() {
        guard let scope, page == nil, attemptedScope != scope, !busy else { return }
        reload()
    }

    private func run(scope: SessionScope, keepingDraft: Bool, success: String? = nil,
                     work: @escaping @Sendable (SiteConfigurationService) async throws -> SiteConfigurationPage) {
        guard !busy, scope.storage == self.scope?.storage else { return }
        busy = true
        attemptedScope = scope
        message = nil
        let ticket = UUID()
        self.ticket = ticket

        task = Task { [weak self, service] in
            defer {
                if let self, self.ticket == ticket {
                    self.busy = false
                    self.ticket = nil
                    self.task = nil
                    self.loadIfNeeded()
                }
            }
            do {
                let page = try await work(service)
                guard !Task.isCancelled, let self, self.ticket == ticket, let scope = self.scope,
                      scope.storage == page.scope.storage, scope.generation <= page.scope.generation else { return }
                self.replacePage(page, keepingDraft: keepingDraft)
                self.needsReload = false
                self.message = success
            } catch is CancellationError {
            } catch AppError.staleSession {
            } catch {
                guard !Task.isCancelled, let self, self.ticket == ticket,
                      self.scope?.storage == scope.storage else { return }
                self.needsReload = self.needsReload || (error as? SiteConfigurationFailure) == .unconfirmed ||
                    (error as? SiteConfigurationFailure) == .staleForm
                self.message = Self.message(for: error)
            }
        }
    }

    private func replacePage(_ page: SiteConfigurationPage, keepingDraft: Bool) {
        if keepingDraft, let lastPage, lastPage.scope.storage == page.scope.storage, lastPage.selected.id == page.selected.id {
            let fields = Dictionary(uniqueKeysWithValues: page.fields.map { ($0.id, $0) })
            let previous = Dictionary(uniqueKeysWithValues: lastPage.fields.map { ($0.id, $0.editor) })
            edits = edits.filter { id, values in
                guard let field = fields[id] else { return false }
                return field.canEdit && field.editor == previous[id] && field.editableValues != values
            }
        } else {
            edits = [:]
        }
        lastPage = page
    }

    private static func message(for error: any Error) -> String {
        switch error {
        case AppError.authenticationRequired: "请先验证当前站点的登录状态。"
        case AppError.accessDenied: "当前站点拒绝了请求，或该配置受到保护。"
        case AppError.rateLimited: "网站请求过于频繁，请稍后再试。"
        case AppError.invalidInput: "请检查输入的名称或设置值。"
        case SiteConfigurationFailure.challenge: "网站要求浏览器验证。"
        case SiteConfigurationFailure.unknownForm: "网站返回了无法识别的设置表单。"
        case SiteConfigurationFailure.staleForm: "网站配置或可用选项已变化，请重新读取。"
        case SiteConfigurationFailure.busy: "本站配置正在处理，请稍后重新读取。"
        case SiteConfigurationFailure.unconfirmed: "暂时无法确认保存结果。请先重新读取网站设置。"
        default: "暂时无法读取或保存站点设置，请重试。"
        }
    }
}

private extension SiteConfigurationField {
    var editableValues: [String] {
        guard case .choice(let options, _) = editor else { return values }
        let allowed = Set(options.filter(\.enabled).map(\.id))
        return values.filter(allowed.contains)
    }
}
