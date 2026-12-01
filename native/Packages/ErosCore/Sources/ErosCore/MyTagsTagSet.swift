import Foundation
import SwiftSoup

public enum MyTagsTagSetAction: Codable, Equatable, Sendable {
    case create(name: String)
    case rename(name: String)
    case setEnabled(Bool)

    public var name: String? {
        switch self {
        case .create(let name), .rename(let name): name
        case .setEnabled: nil
        }
    }

    public func normalized() throws -> Self {
        guard let name else { return self }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { throw AppError.invalidInput }
        if case .create = self { return .create(name: trimmed) }
        return .rename(name: trimmed)
    }

    fileprivate var formAction: String {
        switch self {
        case .create: "create"
        case .rename: "rename"
        case .setEnabled: "update"
        }
    }
}

public enum MyTagsTagSetRejection: Error, Equatable, Sendable {
    case collectionLimit
    case createUnavailable
    case actionUnavailable
    case invalidName
}

public struct MyTagsTagSetForm: Sendable {
    public let scope: SessionScope
    public let setID: String
    public let action: MyTagsTagSetAction
    public let url: URL
    public let fields: [String: String]
}

extension MyTagsWriteParser {
    public func tagSetForm(
        _ response: HTTPResponse,
        scope: SessionScope,
        setID: String,
        action: MyTagsTagSetAction
    ) throws -> MyTagsTagSetForm {
        let action = try action.normalized()
        try MyTagsIdentity.validate(setID, allowZero: true)
        let document = try tagSetDocument(response, scope: scope)
        let options = try document.select("#tagset_outer select[onchange] > option").array()
        let selected = options.filter { $0.hasAttr("selected") }
        guard selected.count <= 1, let option = selected.first ?? options.first,
              try option.attr("value") == setID,
              try options.filter({ try $0.attr("value") == setID }).count == 1 else { throw AppError.parseMismatch }

        let forms = try document.select("form#tagset_form").array()
        guard forms.count <= 1 else { throw AppError.parseMismatch }
        guard let form = forms.first else {
            throw try tagSetNotice(document) ?? unavailableTagSetAction(action, collectionCount: options.count)
        }
        guard try form.attr("method").lowercased() == "post",
              try form.attr("enctype").isEmpty || form.attr("enctype").lowercased() == "application/x-www-form-urlencoded",
              try document.select("[form=tagset_form]").isEmpty() else { throw AppError.accessDenied }
        let raw = try form.attr("action")
        let url = raw.isEmpty ? response.finalURL : try ParsingPolicy().siteURL(raw, base: response.finalURL, site: scope.storage.site)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard url == response.finalURL, url.port == nil, url.fragment == nil,
              query.isEmpty ? setID == "1" : query == [URLQueryItem(name: "tagset", value: setID)] else { throw AppError.accessDenied }

        let pattern = #"^\s*(?:return\s+)?do_tagset_"# + action.formAction + #"\(\s*\)\s*;?\s*(?:return\s+false;?)?\s*$"#
        let candidateControls = try document.select("input[onclick], button[onclick], a[onclick], input#tagset_enable[onchange]").array()
        let available = try candidateControls.contains { control in
            guard formIsActive(control) else { return false }
            let related = control.parents().array().contains { $0 === form || $0.id() == "tagset_outer" }
            guard related else { return false }
            return try ["onclick", "onchange"].contains {
                try control.attr($0).range(of: pattern, options: .regularExpression) != nil
            }
        }
        guard available else { throw try tagSetNotice(document) ?? unavailableTagSetAction(action, collectionCount: options.count) }

        var fields: [String: String] = [:]
        var names = Set<String>()
        var enableControl = false
        for control in try form.select("input[name], select[name], textarea[name], button[name]").array() where formIsActive(control) {
            let name = try control.attr("name")
            let type = try control.attr("type").lowercased()
            if control.tagName() == "button" || ["button", "submit", "reset", "image"].contains(type) { continue }
            guard names.insert(name).inserted, names.count <= 12 else { throw AppError.parseMismatch }
            let value = try control.attr("value")
            guard value.utf8.count <= 4096, value.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw AppError.parseMismatch
            }
            switch name {
            case "tagset_action":
                guard control.id() == name, type == "hidden" else { throw AppError.parseMismatch }
                fields[name] = action.formAction
            case "tagset_name":
                guard control.id() == name, type == "hidden" else { throw AppError.parseMismatch }
                fields[name] = action.name ?? value
            case "tagset_enable":
                guard control.id() == name, type == "checkbox" else { throw AppError.parseMismatch }
                let checkedValue = control.hasAttr("value") ? value : "on"
                guard ["on", "1"].contains(checkedValue) else { throw AppError.parseMismatch }
                enableControl = true
                if case .setEnabled(let enabled) = action {
                    if enabled { fields[name] = checkedValue }
                } else if control.hasAttr("checked") {
                    fields[name] = checkedValue
                }
            case "tagcolor", "tagset_color":
                guard control.tagName() == "input", control.id() == "tagcolor",
                      ["", "text", "hidden", "color"].contains(type) else { throw AppError.parseMismatch }
                fields[name] = value
            case "tagset":
                guard type == "hidden", value == setID else { throw AppError.parseMismatch }
                fields[name] = value
            case "csrf", "csrf_token", "_token":
                guard type == "hidden" else { throw AppError.parseMismatch }
                fields[name] = value
            default:
                throw AppError.parseMismatch
            }
        }
        guard fields["tagset_action"] != nil, action.name == nil || fields["tagset_name"] != nil else { throw AppError.parseMismatch }
        if case .setEnabled = action, !enableControl { throw MyTagsTagSetRejection.actionUnavailable }
        return MyTagsTagSetForm(scope: scope, setID: setID, action: action, url: url, fields: fields)
    }

    public func tagSetRejection(_ response: HTTPResponse, scope: SessionScope) throws -> MyTagsTagSetRejection? {
        try tagSetNotice(tagSetDocument(response, scope: scope))
    }

    private func tagSetDocument(_ response: HTTPResponse, scope: SessionScope) throws -> Document {
        guard response.body.count <= 8 * 1024 * 1024, response.finalURL.path == "/mytags",
              response.finalURL.port == nil, response.finalURL.fragment == nil else { throw AppError.accessDenied }
        return try HTMLParsing.document(response, context: RequestContext(scope: scope, queryID: response.requestID), policy: ParsingPolicy())
    }

    private func formIsActive(_ control: Element) -> Bool {
        !control.hasAttr("disabled") && !control.parents().array().contains {
            $0.tagName() == "fieldset" && $0.hasAttr("disabled")
        }
    }

    private func unavailableTagSetAction(_ action: MyTagsTagSetAction, collectionCount: Int) -> MyTagsTagSetRejection {
        if case .create = action {
            return collectionCount >= 10 ? .collectionLimit : .createUnavailable
        }
        return .actionUnavailable
    }

    private func tagSetNotice(_ document: Document) throws -> MyTagsTagSetRejection? {
        for notice in try document.select("#tagset_error, .tagset_error, #messagebox, .d > p").array() {
            let text = try notice.text().lowercased().replacingOccurrences(of: "tagset", with: "tag set")
            guard text.utf8.count <= 512, text.contains("tag set") else { continue }
            let exceeded = ["reached", "exceeded"].contains(where: text.contains) &&
                ["maximum", "quota", " limit"].contains(where: text.contains)
            if exceeded || ["too many tag sets", "cannot create any more", "can only have"].contains(where: text.contains) {
                return .collectionLimit
            }
            if ["invalid tag set name", "tag set name is too long", "tag set name cannot"].contains(where: text.contains) {
                return .invalidName
            }
            if ["do not have permission", "not allowed", "requires a gold star"].contains(where: text.contains) {
                return text.contains("creat") ? .createUnavailable : .actionUnavailable
            }
        }
        return nil
    }
}
