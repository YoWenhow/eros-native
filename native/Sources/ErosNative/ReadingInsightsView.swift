import SwiftUI
import ErosCore
import ErosServices

struct ReadingInsightsView: View {
    let services: AppContainer
    let scope: SessionScope
    @Environment(\.appAccent) private var accent
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var type
    @State private var revision = UUID()
    @State private var result: ReadingInsights?
    @State private var failed = false
    @State private var selectedYear: Int?
    @State private var expanded: String?
    @State private var calendar = Calendar.current
    @ScaledMetric(relativeTo: .caption) private var cell: CGFloat = 13
    private let gap: CGFloat = 4

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let result {
                    streak(result.currentStreak, longest: false)
                    if let longest = result.longerStreak { streak(longest, longest: true) }
                    Text("每日活动").font(.headline).accessibilityAddTraits(.isHeader)
                    activity(result)
                    Text("统计").font(.headline).accessibilityAddTraits(.isHeader)
                    monthly(result)
                    let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) :
                        AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                    layout {
                        metric("页数", key: \.pages, result: result)
                        metric("作者", key: \.artists, result: result)
                        metric("小时", key: \.hours, result: result)
                    }
                } else if failed {
                    ContentUnavailableView {
                        Label("无法读取阅读分析", systemImage: "chart.bar")
                    } actions: { Button("重试") { revision = UUID() }.appAccentTint() }
                } else { ProgressView().frame(maxWidth: .infinity).accessibilityLabel("正在加载阅读分析") }
            }
            .padding()
            .background(NativeMainScrollAnchor())
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("阅读分析").navigationBarTitleDisplayMode(.inline)
        .nativeTabPage()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in revision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in revision = UUID() }
        .onChange(of: phase) { if phase == .active { revision = UUID() } }
        .task(id: revision) { await load(revision) }
    }

    private func load(_ ticket: UUID) async {
        failed = false
        do {
            guard try await services.sessions.current().scope == scope else { throw AppError.staleSession }
            let local = Calendar.current
            let value = try await ReadingInsightsCalculator.load(owner: scope.storage.accountID,
                database: services.database, calendar: local, now: Date())
            guard try await services.sessions.current().scope == scope else { throw AppError.staleSession }
            guard !Task.isCancelled, ticket == revision else { return }
            calendar = local
            result = value
            if let selectedYear, value.years[selectedYear] == nil { self.selectedYear = nil }
        } catch {
            guard !Task.isCancelled, ticket == revision else { return }
            result = nil
            failed = true
        }
    }

    private func streak(_ days: Int, longest: Bool) -> some View {
        HStack(spacing: 14) {
            Image(systemName: longest ? "trophy.fill" : "flame.fill")
                .font(.title).foregroundStyle(accent.resolvedTint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(days == 0 ? "无当前趋势" : longest ? "最长连续阅读天数" : "当前趋势")
                    .font(.headline)
                if days > 0 { Text("\(days) 天").font(.title2.bold()).monospacedDigit() }
                else { Text("每天阅读，保持连续阅读记录。").font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .insightsCard()
        .accessibilityElement(children: .combine)
    }

    private func activity(_ value: ReadingInsights) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(spacing: gap) {
                ForEach(0..<7, id: \.self) { i in
                    Text(calendar.veryShortWeekdaySymbols[(calendar.firstWeekday - 1 + i) % 7])
                        .frame(height: cell)
                }
            }.foregroundStyle(.secondary).accessibilityHidden(true)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: gap) {
                    ForEach(0..<((value.days.count + 6) / 7), id: \.self) { week in
                        let start = week * 7
                        let day = value.days[start].date
                        VStack(spacing: gap) {
                            Color.clear.frame(width: cell, height: cell * 1.4).overlay(alignment: .leading) {
                                if calendar.component(.day, from: day) <= 7 {
                                    Text("\(calendar.component(.month, from: day))月").fixedSize()
                                        .foregroundStyle(.secondary).accessibilityHidden(true)
                                }
                            }
                            ForEach(start..<min(start + 7, value.days.count), id: \.self) { index in
                                let data = value.days[index]
                                RoundedRectangle(cornerRadius: cell * 0.23)
                                    .fill(data.count == 0 ? Color(uiColor: .tertiarySystemFill) :
                                        accent.resolvedTint.opacity(data.opacity))
                                    .frame(width: cell, height: cell)
                                    .accessibilityLabel(data.date.formatted(date: .complete, time: .omitted))
                                    .accessibilityValue("\(data.count) 本")
                            }
                        }
                    }
                }.padding(.trailing, cell * 2)
            }
            .defaultScrollAnchor(.trailing).scrollIndicators(.hidden)
        }
        .font(.caption).insightsCard()
    }

    private func monthly(_ value: ReadingInsights) -> some View {
        let bars = value.months(year: selectedYear)
        let maxBooks = max(bars.max() ?? 0, 1)
        let hasYears = value.years.count > 1
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("画廊").foregroundStyle(.secondary)
                    Text("\(bars.reduce(0, +)) 本").font(.title2.bold()).monospacedDigit()
                }
                Spacer()
                Text(selectedYear.map { String($0) + " 年" } ?? "所有时间").font(.subheadline)
                if hasYears {
                    Image(systemName: expanded == "年份" ? "chevron.up" : "chevron.down").font(.caption)
                }
            }
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(0..<12, id: \.self) { i in
                    VStack(spacing: 6) {
                        Color.clear.frame(height: 112).overlay(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 4).fill(accent.resolvedTint)
                                .frame(height: 112 * CGFloat(bars[i]) / CGFloat(maxBooks))
                        }
                        Text(i.isMultiple(of: type.isAccessibilitySize ? 3 : 1) ? String(i + 1) : "")
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .frame(height: cell * 1.4)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(i + 1) 月").accessibilityValue("\(bars[i]) 本")
                }
            }
            if hasYears, expanded == "年份" {
                Picker("年份", selection: $selectedYear) {
                    Text("所有时间").tag(Int?.none)
                    ForEach(value.years.keys.sorted(by: >), id: \.self) { year in
                        Text(String(year)).tag(Optional(year))
                    }
                }.pickerStyle(.menu).appAccentTint()
            }
        }
        .insightsCard()
        .contentShape(Rectangle())
        .onTapGesture { if hasYears { toggle("年份") } }
        .accessibilityAction(named: "选择年份") { if hasYears { toggle("年份") } }
    }

    private func toggle(_ name: String) { expanded = expanded == name ? nil : name }

    private func metric(_ name: String, key: KeyPath<ReadingInsights.Totals, Int>, result: ReadingInsights) -> some View {
        Button { toggle(name) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
                Text(result.all[keyPath: key], format: .number).font(.title3.bold())
                if expanded == name {
                    Divider()
                    Text("本月").foregroundStyle(.secondary)
                    Text(result.month[keyPath: key], format: .number)
                    Text("今年").foregroundStyle(.secondary)
                    Text(result.year[keyPath: key], format: .number)
                }
            }
            .font(.footnote).monospacedDigit().insightsCard()
        }
        .buttonStyle(.plain)
        .accessibilityHint(expanded == name ? "收起" : "展开本月与今年")
    }
}

private extension View {
    func insightsCard() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}
