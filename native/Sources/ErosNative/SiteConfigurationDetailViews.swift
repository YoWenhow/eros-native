import SwiftUI
import ErosCore
import ErosSession

struct SiteDefaultCategoryControls: View {
    let model: SiteConfigurationViewModel
    let fields: [SiteConfigurationField]
    let scope: SessionScope

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("默认显示类别")
                .accessibilityAddTraits(.isHeader)
            SearchCategoryTagGrid {
                ForEach(fields) { field in
                    if let category = Self.categoriesByField[field.id],
                       case .binaryToggle(let on, let off) = field.editor {
                        let selected = model.binarySelection(for: field, on: on, off: off, scope: scope)
                        SearchCategoryTag(category: category, selected: selected.wrappedValue, title: field.title) {
                            selected.wrappedValue.toggle()
                        }
                        .disabled(!field.canEdit)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .disabled(model.busy)
    }

    private static let categoriesByField = Dictionary(uniqueKeysWithValues: SearchCategory.allCases.map { category in
        let key = "ct_" + category.rawValue.lowercased().replacingOccurrences(of: " ", with: "")
        return (key, category)
    })
}

struct SiteFavoriteNames: View {
    let model: SiteConfigurationViewModel

    var body: some View {
        Form {
            Section {
                if let page = model.page {
                    ForEach(page.fields.filter { $0.id.hasPrefix("favorite_") }) { field in
                        HStack(spacing: 12) {
                            if let index = Int(field.id.dropFirst("favorite_".count)) {
                                Image(systemName: "diamond.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(Self.diamondColor(at: index))
                                    .frame(width: 20)
                                    .accessibilityHidden(true)
                            }
                            TextField(field.title, text: model.text(for: field, scope: page.scope))
                                .accessibilityLabel(field.title)
                        }
                        .disabled(model.busy || !field.canEdit)
                    }
                }
            } footer: {
                Text("可在此重命名网站收藏夹。")
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .navigationTitle("收藏夹分类")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func diamondColor(at index: Int) -> Color {
        let palette = [0x727272, 0xEA5350, 0xF18B46, 0xFBE655, 0x69EB77,
                       0xB5ED45, 0x59E8EB, 0x5146E6, 0x9B4BE9, 0xE757C0]
        let rgb = palette[index]
        return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                     green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct SiteExcludedLanguages: View {
    @Environment(\.appAccent) private var accent
    private typealias Column = SiteConfigurationLanguage.Column

    let model: SiteConfigurationViewModel
    @Environment(\.dynamicTypeSize) private var dynamicType
    @ScaledMetric(relativeTo: .footnote) private var columnWidth = 44.0

    var body: some View {
        Form {
            if let page = model.page {
                if dynamicType.isAccessibilitySize {
                    ForEach(page.languages) { language in
                        Section(language.title) {
                            ForEach(Column.allCases, id: \.self) { column in
                                if let binding = selection(for: column, in: language, scope: page.scope) {
                                    Toggle(column.rawValue, isOn: binding)
                                        .disabled(language.field(for: column)?.canEdit == false)
                                } else {
                                    LabeledContent(column.rawValue, value: "不可用").foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Section { instructions }
                } else {
                    Section {
                        HStack(spacing: 4) {
                            Spacer(minLength: 0)
                            ForEach(Column.allCases, id: \.self) { column in
                                Text(column.rawValue)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: columnWidth)
                            }
                        }
                        .accessibilityHidden(true)
                        ForEach(page.languages) { language in matrixRow(language, scope: page.scope) }
                    } footer: {
                        instructions
                    }
                }
            }
        }
        .disabled(model.busy)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .navigationTitle("排除语言")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var instructions: some View {
        Text("勾选要从图库列表和搜索结果中隐藏的语言。搜索条件无法让已排除的图库重新出现。")
    }

    private func matrixRow(_ language: SiteConfigurationLanguage, scope: SessionScope) -> some View {
        HStack(spacing: 4) {
            Text(language.title)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Column.allCases, id: \.self) { column in
                if let binding = selection(for: column, in: language, scope: scope) {
                    Button {
                        binding.wrappedValue.toggle()
                    } label: {
                        Image(systemName: binding.wrappedValue ? "checkmark.square.fill" : "square")
                            .foregroundStyle(binding.wrappedValue ? accent.resolvedTint : Color.secondary)
                            .font(.title3)
                            .frame(width: columnWidth, height: columnWidth)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(language.field(for: column)?.canEdit == false)
                    .accessibilityLabel("\(language.title)，\(column.rawValue)")
                    .accessibilityValue(binding.wrappedValue ? "已排除" : "未排除")
                } else {
                    Color.clear.frame(width: columnWidth, height: columnWidth)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical, -4)
    }

    private func selection(for column: Column, in language: SiteConfigurationLanguage, scope: SessionScope)
        -> Binding<Bool>? {
        if column == .all {
            let editable = language.fields.filter(\.canEdit)
            guard language.canSelectAll, !editable.isEmpty else { return nil }
            return Binding(
                get: { editable.allSatisfy { !model.values(for: $0).isEmpty } },
                set: { selected in
                    for field in editable {
                        if case .toggle(let checked) = field.editor {
                            model.edit(field, values: selected ? [checked] : [], scope: scope)
                        }
                    }
                }
            )
        }
        guard let field = language.field(for: column), case .toggle(let checked) = field.editor else { return nil }
        return Binding(
            get: { model.values(for: field).contains(checked) },
            set: { model.edit(field, values: $0 ? [checked] : [], scope: scope) }
        )
    }
}
