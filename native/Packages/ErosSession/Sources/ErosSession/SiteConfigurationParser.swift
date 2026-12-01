import Foundation
import SwiftSoup
import ErosCore
import ErosNetworking

struct ParsedSiteConfiguration {
    let page: SiteConfigurationPage
    let profileFields: [URLQueryItem]
    let settings: SiteConfigurationForm?
}

struct SiteConfigurationForm {
    struct Field {
        let value: SiteConfigurationField
        let indices: [Int]
    }

    let controls: [SiteConfigurationControl]
    let fields: [Field]
    let applyValue: String

    func submission(edits: [String: [String]]) throws -> [URLQueryItem] {
        var values = controls.map(\.values)
        let byID = Dictionary(uniqueKeysWithValues: fields.map { ($0.value.id, $0) })
        for (id, edit) in edits {
            guard let field = byID[id], field.value.accepts(edit) else { throw AppError.invalidInput }
            for index in field.indices {
                let control = controls[index]
                switch control.kind {
                case .text, .defaultCategory:
                    values[index] = edit
                case .check, .radio, .select:
                    values[index] = control.options.filter { $0.enabled && edit.contains($0.id) }.map(\.id)
                case .fixed:
                    throw AppError.invalidInput
                }
            }
        }
        return zip(controls, values).flatMap { control, values in
            values.map { URLQueryItem(name: control.name, value: Self.lineEndings($0)) }
        } + [URLQueryItem(name: "apply", value: applyValue)]
    }

    static func lineEndings(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: "\n")
             .replacingOccurrences(of: "\r", with: "\n")
             .replacingOccurrences(of: "\n", with: "\r\n")
    }
}

struct SiteConfigurationControl {
    enum Kind: Equatable {
        case fixed
        case defaultCategory
        case text(multiline: Bool, maximumLength: Int?)
        case check
        case radio
        case select(multiple: Bool)
    }

    let name: String
    let kind: Kind
    let enabled: Bool
    let options: [SiteConfigurationField.Option]
    let values: [String]
    var displayValues: [String]? = nil
    var placeholder: String? = nil
}

enum SiteConfigurationParser {
    static func parse(_ response: HTTPResponse, scope: SessionScope) throws -> ParsedSiteConfiguration {
        let url = SiteConfigurationEndpoint.url(for: scope.storage.site)
        guard response.finalURL == url, response.scope == scope else { throw AppError.staleSession }
        guard response.body.count <= 2_000_000, let html = String(data: response.body, encoding: .utf8) else {
            throw SiteConfigurationFailure.unknownForm
        }
        let document = try SwiftSoup.parse(html)
        let title = try document.title().lowercased()
        if try title == "just a moment..." || !document.select("#challenge-form, #cf-challenge-running").isEmpty() {
            throw SiteConfigurationFailure.challenge
        }
        if try !document.select("input[type=password], form[action*=bounce_login.php]").isEmpty() {
            throw AppError.authenticationRequired
        }
        let message = try document.body()?.text().lowercased() ?? ""
        if ["you must be logged in", "please log in", "you are not logged in"].contains(where: { message.hasPrefix($0) }) {
            throw AppError.authenticationRequired
        }
        if try message.hasPrefix("access denied") || message.hasPrefix("you do not have access") ||
            message == "sad panda" || !document.select("img[alt='Sad Panda']").isEmpty() {
            throw AppError.accessDenied
        }

        let profileForms = try document.select("form#profile_form")
        guard profileForms.size() == 1, let profileForm = profileForms.first(),
              try isPostForm(profileForm, to: url) else { throw SiteConfigurationFailure.unknownForm }
        let selects = try profileForm.select("select[name=profile_set]")
        guard selects.size() == 1, let select = selects.first(), !select.hasAttr("multiple") else {
            throw SiteConfigurationFailure.unknownForm
        }
        let canManage = try !isDisabled(select)
        let profiles = try profiles(select, canSelect: canManage)
        let settingsForms = try document.select("form").array().filter { form in
            guard form !== profileForm else { return false }
            let controls = try ownedControls(document, by: form)
            let names = Set(try controls.map { try $0.attr("name") })
            return names.isSuperset(of: ["uh", "xr", "favorite_0", "favorite_9"])
        }
        guard settingsForms.count == 1, let settingsForm = settingsForms.first else {
            throw SiteConfigurationFailure.unknownForm
        }
        let settings = try parseSettingsForm(settingsForm, in: document, url: url)
        let hiddenInputs = try ownedControls(document, by: profileForm).filter {
            try $0.tagName() == "input" && $0.attr("type").lowercased() == "hidden" && !isDisabled($0)
        }
        let profileFields = try hiddenInputs.compactMap { input -> URLQueryItem? in
            let name = try input.attr("name")
            guard !name.isEmpty, !["profile_action", "profile_set", "profile_name"].contains(name) else { return nil }
            return try URLQueryItem(name: name, value: input.attr("value"))
        }
        let fields = settings?.fields.map(\.value) ?? []
        let languages = try excludedLanguages(in: settingsForm, fields: fields)
        let excludedUploaderLimit = try uploaderLimit(in: settingsForm)
        let page = SiteConfigurationPage(scope: scope, profiles: profiles.options, selected: profiles.selected,
            defaultID: profiles.defaultID, canManage: canManage, fields: fields, languages: languages,
            excludedUploaderLimit: excludedUploaderLimit)
        return ParsedSiteConfiguration(page: page, profileFields: profileFields, settings: settings)
    }

    private static func profiles(_ select: Element, canSelect: Bool) throws
        -> (options: [SiteConfigurationProfile], selected: SiteConfigurationProfile, defaultID: String) {
        let rows = try select.select("option").array()
        guard (1...128).contains(rows.count) else { throw SiteConfigurationFailure.unknownForm }
        var profiles: [SiteConfigurationProfile] = []
        var ids: Set<String> = []
        var selected: [String] = []
        var defaults: [String] = []
        let marker = "(Default)"
        for row in rows {
            let id = try row.attr("value")
            guard SiteConfigurationEndpoint.isProfileID(id), ids.insert(id).inserted else {
                throw SiteConfigurationFailure.unknownForm
            }
            var name = try row.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if name.hasSuffix(marker) {
                defaults.append(id)
                name = String(name.dropLast(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if row.hasAttr("selected") { selected.append(id) }
            guard !name.isEmpty, name.utf8.count <= 512 else { throw SiteConfigurationFailure.unknownForm }
            let enabled = try !isDisabled(row)
            profiles.append(SiteConfigurationProfile(id: id, name: name, canSelect: canSelect && enabled))
        }
        // Both sites label the built-in profile without a suffix when it is
        // the default. A marked profile takes precedence after changing the default.
        let builtInDefault = profiles.first { $0.id == "1" && $0.name == "Default Profile" }?.id
        let onlyProfile = profiles.count == 1 ? profiles.first?.id : nil
        guard defaults.count <= 1, selected.count <= 1,
              let defaultID = defaults.first ?? builtInDefault ?? onlyProfile else {
            throw SiteConfigurationFailure.unknownForm
        }
        let current = selected.first.flatMap { id in profiles.first { $0.id == id } } ??
            profiles.first(where: \.canSelect) ?? profiles[0]
        return (profiles, current, defaultID)
    }

    private static func parseSettingsForm(_ form: Element, in document: Document, url: URL) throws -> SiteConfigurationForm? {
        guard try isPostForm(form, to: url) else { return nil }
        let elements = try ownedControls(document, by: form)
        let applies = try elements.filter { try $0.attr("name") == "apply" }
        if applies.count > 1 { return nil }
        let applyValue: String
        if let apply = applies.first {
            guard try !isDisabled(apply), !apply.hasAttr("formaction"), !apply.hasAttr("formmethod"),
                  !apply.hasAttr("formenctype") else { return nil }
            applyValue = try apply.attr("value")
        } else {
            // The existing client submits this marker even when the submit control is unnamed.
            applyValue = "apply"
        }

        var labels: [String: String] = [:]
        for label in try document.select("label[for]").array() {
            labels[try label.attr("for")] = try label.text()
        }
        var controls: [SiteConfigurationControl] = []
        for element in elements {
            let name = try element.attr("name")
            if name.isEmpty || name == "apply" { continue }
            guard name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !["profile_action", "profile_set", "profile_name"].contains(name) else { return nil }
            let type = try element.attr("type").lowercased()
            let tag = element.tagName()
            if tag == "button" || ["submit", "image", "reset", "button"].contains(type) { continue }
            let enabled = try !isDisabled(element)
            if type == "file", enabled { return nil }
            controls.append(try parseControl(element, name: name, type: type, enabled: enabled, labels: labels))
        }
        let indices = Dictionary(grouping: controls.indices, by: { controls[$0].name })
        let fields = indices.values.sorted { $0[0] < $1[0] }.compactMap { indices in
            makeField(controls, indices: indices)
        }
        return SiteConfigurationForm(controls: controls, fields: fields, applyValue: applyValue)
    }

    private static func parseControl(_ element: Element, name: String, type: String, enabled: Bool,
                                     labels: [String: String]) throws -> SiteConfigurationControl {
        let tag = element.tagName()
        if tag == "select" {
            let multiple = element.hasAttr("multiple")
            let rows = try element.select("option").array()
            let options = try rows.map { option in
                let label = try option.text()
                let value = try option.hasAttr("value") ? option.attr("value") : label
                return try SiteConfigurationField.Option(id: value, title: label.isEmpty ? value : label,
                                                         enabled: enabled && !isDisabled(option))
            }
            let marked = rows.indices.filter { rows[$0].hasAttr("selected") }
            let implicitSelection = options.firstIndex(where: \.enabled) ?? rows.indices.first
            let selected = multiple ? marked : [marked.last ?? implicitSelection].compactMap { $0 }
            let values = selected.filter { options[$0].enabled }.map { options[$0].id }
            return SiteConfigurationControl(name: name, kind: .select(multiple: multiple), enabled: enabled,
                options: options, values: values, displayValues: selected.map { options[$0].id })
        }
        if type == "checkbox" || type == "radio" {
            let value = try element.hasAttr("value") ? element.attr("value") : "on"
            let wrapped = element.parents().array().first { $0.tagName() == "label" }
            let label = try labels[element.id()] ?? wrapped?.text() ?? element.parent()?.ownText() ?? ""
            let option = SiteConfigurationField.Option(id: value, title: label.isEmpty ? value : label, enabled: enabled)
            let displayed = element.hasAttr("checked") ? [value] : []
            return SiteConfigurationControl(name: name, kind: type == "checkbox" ? .check : .radio, enabled: enabled,
                options: [option], values: enabled ? displayed : [], displayValues: displayed)
        }
        let multiline = tag == "textarea"
        let value = try multiline ? element.text(trimAndNormaliseWhitespace: false) : element.attr("value")
        if type == "hidden" {
            let isCategory = try (value == "0" || value == "1") && isDefaultCategoryControl(element, name: name)
            return SiteConfigurationControl(name: name, kind: isCategory ? .defaultCategory : .fixed,
                enabled: enabled, options: [], values: enabled ? [value] : [], displayValues: [value])
        }

        let maximumLength = try Int(element.attr("maxlength")).flatMap { $0 >= 0 ? $0 : nil }
        return SiteConfigurationControl(name: name, kind: .text(multiline: multiline, maximumLength: maximumLength),
            enabled: enabled && !element.hasAttr("readonly"), options: [], values: enabled ? [value] : [],
            displayValues: [value], placeholder: try element.hasAttr("placeholder") ? element.attr("placeholder") : nil)
    }

    private static func isDefaultCategoryControl(_ element: Element, name: String) throws -> Bool {
        guard SiteConfigurationLabels.defaultCategories[name] != nil, element.tagName() == "input",
              let parent = element.parent(), try element.id() == name,
              try element.parents().array().contains(where: { try $0.id() == "catsel" }) else { return false }

        // The site uses a clickable sibling to edit this hidden form value.
        return try parent.children().array().contains {
            try $0.tagName() == "div" && $0.id() == "\(name)_div" && $0.hasAttr("onclick")
        }
    }

    private static func makeField(_ controls: [SiteConfigurationControl], indices: [Int]) -> SiteConfigurationForm.Field? {
        let presented = indices.filter { controls[$0].kind != .fixed }
        guard let index = presented.first, let labels = SiteConfigurationLabels.field(controls[index].name) else { return nil }
        let control = controls[index]
        let name = control.name
        if SiteConfigurationLabels.defaultCategories[name] != nil,
           control.kind != .defaultCategory || indices.count != 1 { return nil }

        let entries = presented.map { controls[$0] }
        let values = entries.flatMap { $0.displayValues ?? $0.values }
        let options = entries.flatMap(\.options).map { option in
            SiteConfigurationField.Option(id: option.id, title: labels.options[option.id] ?? option.title, enabled: option.enabled)
        }
        guard Set(options.map(\.id)).count == options.count else { return nil }
        let editor: SiteConfigurationField.Editor
        switch control.kind {
        case .text(let multiline, let maximumLength) where entries.count == 1:
            editor = .text(multiline: multiline, maximumLength: maximumLength)
        case .defaultCategory:
            // The submitted flag represents exclusion rather than the checked state in the UI.
            editor = .binaryToggle(on: "0", off: "1")
        case .check where entries.count == 1:
            editor = .toggle(options[0].id)
        case .check where entries.allSatisfy({ $0.kind == .check }):
            editor = .choice(options, multiple: true)
        case .radio where entries.allSatisfy({ $0.kind == .radio }) && values.count <= 1:
            editor = .choice(options, multiple: false)
        case .select(let multiple) where entries.count == 1:
            editor = .choice(options, multiple: multiple)
        default:
            return nil
        }

        var title = labels.title
        if labels.group == .tagNamespaces {
            guard control.kind == .check, let option = options.first, option.title != option.id else { return nil }
            title = SiteConfigurationLabels.tagNamespaces[option.title.lowercased()] ?? option.title
        }
        let canEdit = entries.contains(where: \.enabled) && (options.isEmpty || options.contains(where: \.enabled))
        let value = SiteConfigurationField(id: name, title: title, group: labels.group, help: labels.help,
            placeholder: control.placeholder, editor: editor, canEdit: canEdit, values: values)
        return SiteConfigurationForm.Field(value: value, indices: presented)
    }

    private static func ownedControls(_ document: Document, by form: Element) throws -> [Element] {
        try document.select("input, select, textarea, button").array().filter { control in
            if control.hasAttr("form") { return try !form.id().isEmpty && control.attr("form") == form.id() }
            return control.parents().array().first { $0.tagName() == "form" } === form
        }
    }

    private static func isDisabled(_ element: Element) throws -> Bool {
        if element.hasAttr("disabled") { return true }
        let parents = element.parents().array()
        for parent in parents where parent.hasAttr("disabled") {
            if parent.tagName() == "optgroup" { return true }
            if parent.tagName() == "fieldset" {
                let legend = parent.children().array().first { $0.tagName() == "legend" }
                if let legend, parents.contains(where: { $0 === legend }) { continue }
                return true
            }
        }
        return false
    }

    private static func isPostForm(_ form: Element, to url: URL) throws -> Bool {
        let action = try form.attr("action").trimmingCharacters(in: .whitespacesAndNewlines)
        let target = action.isEmpty ? url : URL(string: action, relativeTo: url)?.absoluteURL
        let enctype = try form.attr("enctype").lowercased()
        return try form.attr("method").lowercased() == "post" && target == url &&
            ["", SiteConfigurationEndpoint.contentType, "multipart/form-data"].contains(enctype)
    }

    private static func excludedLanguages(in form: Element, fields: [SiteConfigurationField]) throws
        -> [SiteConfigurationLanguage] {
        let rows = try form.select("#xlasel table tr").array()
        guard let header = rows.first,
              try header.children().array().map({ try $0.text() }) == ["", "Original", "Translated", "Rewrite", "All"] else {
            return []
        }
        let toggles = fields.filter { field in
            if case .toggle = field.editor { return field.group == .languages }
            return false
        }
        let available = Dictionary(uniqueKeysWithValues: toggles.map { ($0.id, $0) })
        var seen: Set<String> = []
        return try rows.dropFirst().compactMap { row in
            let cells = row.children().array()
            guard cells.count == 5 else { return nil }
            let language = try cells[0].text()
            guard !language.isEmpty, seen.insert(language).inserted else { return nil }

            let columns = try cells[1..<4].map { cell -> SiteConfigurationField? in
                let inputs = try cell.select("input[type=checkbox][name^=xl_]")
                guard inputs.size() == 1, let input = inputs.first() else { return nil }
                return try available[input.attr("name")]
            }
            let members = columns.compactMap { $0 }
            guard !members.isEmpty, Set(members.map(\.id)).count == members.count else { return nil }
            let all = try cells[4].select("input[type=checkbox]").first()
            let canSelectAll = try all.map { try !$0.hasAttr("name") && !isDisabled($0) } ?? false
            return SiteConfigurationLanguage(id: language, title: SiteConfigurationLabels.languages[language] ?? language,
                original: columns[0], translation: columns[1], rewrite: columns[2], canSelectAll: canSelectAll)
        }
    }

    private static func uploaderLimit(in form: Element) throws -> Int? {
        let input = try form.select("textarea[name=xu]").first()
        let counts = try input?.parent()?.nextElementSibling()?.select("strong").array() ?? []
        guard counts.count == 2, let limit = try Int(counts[1].text()), limit > 0 else { return nil }
        return limit
    }
}
