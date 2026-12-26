import SwiftUI

/// A menu Picker hands its option titles to UIKit, which draws them using the system menu color.
/// Keep the current value and the expanded rows in SwiftUI so both use the same secondary style.
struct DownloadSheetPicker<Value: Hashable>: View {
    struct Option: Identifiable {
        let id: Value
        let title: String
        let symbol: String
    }

    let title: LocalizedStringKey
    let selection: Value
    let options: [Option]
    let select: (Value) -> Void
    @State private var expanded = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let current = options.first { $0.id == selection }
        Button {
            expanded = true
        } label: {
            LabeledContent {
                HStack(spacing: 5) {
                    Text(verbatim: current?.title ?? "").lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .popover(isPresented: $expanded) {
                    ViewThatFits(in: .vertical) {
                        rows.fixedSize(horizontal: false, vertical: true)
                        ScrollView { rows }
                    }
                    .frame(width: 260)
                    .presentationCompactAdaptation(.popover)
                }
            } label: {
                Text(title)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: current?.title ?? ""))
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { expanded = false }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(options) { item in
                Button {
                    expanded = false
                    if isEnabled { select(item.id) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.symbol).frame(width: 22).accessibilityHidden(true)
                        Text(verbatim: item.title).multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        if item.id == selection {
                            Image(systemName: "checkmark").fontWeight(.semibold).accessibilityHidden(true)
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.id == selection ? .isSelected : [])
            }
        }
        .padding(.vertical, 6)
    }
}
