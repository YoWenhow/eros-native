import SwiftUI
import ErosCore

struct SearchJumpSheet: View {
    let isCurrent: @MainActor () -> Bool
    let onJump: @MainActor (GallerySearchPosition.Target, GallerySearchPosition.Direction) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.timeZone) private var timeZone
    @State private var mode: Mode = .date
    @State private var date = Date()
    @State private var amount = ""
    @State private var unit: GallerySearchPosition.Unit = .days
    @State private var direction: GallerySearchPosition.Direction = .older
    @State private var pending: Jump?
    @State private var errorMessage: String?

    private enum Mode: Hashable { case date, offset }
    private struct Jump {
        let id = UUID()
        let target: GallerySearchPosition.Target
        let direction: GallerySearchPosition.Direction
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private var target: GallerySearchPosition.Target? {
        switch mode {
        case .date:
            let day = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = day.year, let month = day.month, let day = day.day else { return nil }
            return .date(year: year, month: month, day: day)
        case .offset:
            let value = amount.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let count = Int(value), (1...GallerySearchPosition.maximumOffset).contains(count) else { return nil }
            return .offset(count, unit)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("定位方式", selection: $mode) {
                    Text("指定日期").tag(Mode.date)
                    Text("按时间偏移").tag(Mode.offset)
                }
                .pickerStyle(.segmented)
                Section {
                    if mode == .date {
                        DatePicker("日期", selection: $date, displayedComponents: .date)
                            .environment(\.calendar, calendar)
                    } else {
                        TextField("数量", text: $amount).keyboardType(.numberPad)
                        Picker("单位", selection: $unit) {
                            Text("天").tag(GallerySearchPosition.Unit.days)
                            Text("周").tag(GallerySearchPosition.Unit.weeks)
                            Text("月").tag(GallerySearchPosition.Unit.months)
                            Text("年").tag(GallerySearchPosition.Unit.years)
                        }
                    }
                }
                Section {
                    Picker("方向", selection: $direction) {
                        Text(mode == .date ? "日初" : "较新").tag(GallerySearchPosition.Direction.newer)
                        Text(mode == .date ? "日末" : "较旧").tag(GallerySearchPosition.Direction.older)
                    }.pickerStyle(.segmented)
                } footer: {
                    Text(mode == .date ? "按网站日期定位到所选日的日初或日末。" : "从当前页的边界向较新或较旧的结果跳转。")
                }
                if pending != nil { ProgressView("正在定位…") }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.secondary)
                }
            }
            .disabled(pending != nil)
            .navigationTitle("跳转至日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转") {
                        guard pending == nil, let target, isCurrent() else { return }
                        errorMessage = nil
                        pending = Jump(target: target, direction: direction)
                    }
                    .disabled(target == nil || pending != nil)
                }
            }
        }
        .task(id: pending?.id) {
            guard let pending else { return }
            defer {
                if self.pending?.id == pending.id { self.pending = nil }
            }
            guard isCurrent() else { return }
            do {
                try await onJump(pending.target, pending.direction)
                try Task.checkCancellation()
                if isCurrent() { dismiss() }
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                errorMessage = switch error as? AppError {
                case .invalidInput, .parseMismatch: "这个方向没有可用的页锚点。请选择另一方向或指定日期。"
                case .rateLimited: "网站请求太频繁，请稍后重试。"
                default: "暂时无法定位，请检查连接后重试。"
                }
            }
        }
    }
}
