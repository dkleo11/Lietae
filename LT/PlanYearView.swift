import SwiftUI

/// 每月汇总（年视图用）
struct MonthStat: Equatable {
    var planTotal = 0
    var planDone = 0
    var recorded: TimeInterval = 0
}

/// 年计划表：Q1–Q4 四栏，每栏三个月份入口
struct PlanYearView: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.horizontalSizeClass) private var hSize

    @State private var year: Date
    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "date", ascending: true)])
    private var allPlanItems: FetchedResults<PlanItem>

    @State private var yearEvents: [TimeEvent] = []
    @State private var monthNotes: [Date: String] = [:]
    /// 跨天/回前台的渲染刷新令牌（「今年」高亮与今日入口用）
    @Environment(\.scenePhase) private var scenePhase
    @State private var dayTick = 0

    init(year: Date) {
        _year = State(initialValue: LTData.yearStart(of: year))
    }

    private var months: [Date] {
        (0..<12).map { LTData.addMonths(year, $0) }
    }

    private var isThisYear: Bool {
        LTData.iso.component(.year, from: year) == LTData.iso.component(.year, from: Date())
    }

    private var monthStats: [Date: MonthStat] {
        var dict: [Date: MonthStat] = [:]
        for m in months { dict[m] = MonthStat() }

        for item in allPlanItems {
            guard let d = item.date else { continue }
            let key = LTData.monthStart(of: d)
            guard dict[key] != nil else { continue }
            dict[key]?.planTotal += 1
            if item.isDone { dict[key]?.planDone += 1 }
        }
        for e in yearEvents {
            let key = LTData.monthStart(of: e.start ?? Date())
            guard dict[key] != nil else { continue }
            dict[key]?.recorded += e.duration
        }
        return dict
    }

    private var yearTotals: (planTotal: Int, planDone: Int, recorded: TimeInterval, hitDays: Int) {
        let stats = monthStats
        let total = stats.values.reduce(0) { $0 + $1.planTotal }
        let done = stats.values.reduce(0) { $0 + $1.planDone }
        let recorded = stats.values.reduce(0) { $0 + $1.recorded }

        var perDay: [Date: (done: Int, total: Int)] = [:]
        for item in allPlanItems {
            guard let d = item.date, LTData.iso.component(.year, from: d) == LTData.iso.component(.year, from: year) else { continue }
            let key = LTData.startOfDay(d)
            var s = perDay[key] ?? (0, 0)
            s.total += 1
            if item.isDone { s.done += 1 }
            perDay[key] = s
        }
        let hit = perDay.values.filter { $0.total > 0 && $0.done == $0.total }.count
        return (total, done, recorded, hit)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                yearNav
                if isThisYear { todayCallout }
                if hSize == .regular {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)],
                        spacing: 16
                    ) {
                        quarterBlock(1)
                        quarterBlock(2)
                        quarterBlock(3)
                        quarterBlock(4)
                    }
                } else {
                    ForEach(1...4, id: \.self) { q in
                        quarterBlock(q)
                    }
                }
                yearSummary
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 28)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("年计划")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .onChange(of: year) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            dayTick &+= 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { dayTick &+= 1 }
        }
    }

    private var yearNav: some View {
        HStack {
            Button {
                year = LTData.addMonths(year, -12)
                Haptics.selection()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)

            Spacer()
            Text(Fmt.yearTitle(year)).font(.headline)
            Spacer()

            Button {
                year = LTData.addMonths(year, 12)
                Haptics.selection()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 2)
        .overlay(alignment: .topTrailing) {
            if !isThisYear {
                Button("回今年") {
                    year = LTData.yearStart(of: Date())
                    Haptics.selection()
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    private var todayCallout: some View {
        HStack(spacing: 8) {
            // 原来这里是 ⏰ emoji，部分系统字体下渲染成缺字方框，改用同色 SF Symbol
            Image(systemName: "calendar")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.accentColor)
            Text("今天")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.accentColor)
            Text(Fmt.fullDay(Date()))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(0.1))
        )
    }

    private func quarterBlock(_ q: Int) -> some View {
        let stats = monthStats
        let qMonths = months.filter { LTData.quarter(of: $0) == q }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Q\(q)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(monthRangeText(q))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                NavigationLink {
                    PlanQuarterView(quarter: q, year: year)
                } label: {
                    Text("季度计划")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(qMonths, id: \.self) { m in
                    NavigationLink {
                        MonthBoard(month: m, isRoot: false)
                    } label: {
                        YearMonthCard(
                            month: m,
                            stat: stats[m] ?? MonthStat(),
                            isCurrent: LTData.isSameMonth(m, Date()),
                            planPreview: monthNotes[LTData.monthStart(of: m)]
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)

            quarterPlanArea(q)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
    }

    private func monthRangeText(_ q: Int) -> String {
        "\(q * 3 - 2) – \(q * 3) 月"
    }

    /// 季度计划批注的锚点 = 季度首月 1 日（与季度页、月计划页同一套「月初」口径）
    private func quarterAnchor(_ q: Int) -> Date {
        LTData.monthStart(of: LTData.addMonths(year, (q - 1) * 3))
    }

    /// 季度块里、三个月标签下面直接可编辑的季度计划
    private func quarterPlanArea(_ q: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
                .opacity(0.35)

            HStack(spacing: 5) {
                Image(systemName: "flag.checkered")
                Text("季度计划")
                Spacer(minLength: 0)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            PeriodNoteEditor(
                anchor: quarterAnchor(q),
                scope: "quarter-plan",
                placeholder: "这一季度想完成什么…",
                minHeight: 56,
                font: .subheadline
            )
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(uiColor: .tertiarySystemFill).opacity(0.7))
            )
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
        .padding(.top, 2)
    }

    private var yearSummary: some View {
        let t = yearTotals
        let ratio = t.planTotal == 0 ? 0 : Double(t.planDone) / Double(t.planTotal)
        return SectionCard(title: "全年") {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(t.planDone)")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("/ \(t.planTotal) 条要点完成")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(ratio * 100))%")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(Color.accentColor)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.14))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(2, geo.size.width * ratio))
                }
            }
            .frame(height: 7)
            .padding(.top, 4)

            HStack(spacing: 10) {
                summaryMetric("记录时长", Fmt.duration(t.recorded))
                summaryMetric("全部完成的天", "\(t.hitDays) 天")
            }
            .padding(.top, 6)
        }
    }

    private func summaryMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.medium).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(uiColor: .tertiarySystemFill))
        )
    }

    private func reload() {
        let start = year
        let end = LTData.addMonths(start, 12)
        yearEvents = LTData.fetchEvents(from: start, to: end, in: context)

        var notes: [Date: String] = [:]
        for m in months {
            let key = LTData.monthStart(of: m)
            if let n = LTData.findPeriodNote(anchor: key, scope: "month-plan", in: context) {
                notes[key] = n.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        monthNotes = notes
    }
}

// MARK: - 年视图里的月份卡

struct YearMonthCard: View {
    let month: Date
    let stat: MonthStat
    let isCurrent: Bool
    let planPreview: String?

    private var ratio: Double {
        stat.planTotal == 0 ? 0 : Double(stat.planDone) / Double(stat.planTotal)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(Fmt.shortMonth(month))
                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                Spacer(minLength: 0)
                if isCurrent {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                }
            }

            Text(previewText)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.14))
                    Capsule()
                        .fill(isCurrent ? Color.accentColor : Color.accentColor.opacity(0.65))
                        .frame(width: max(2, geo.size.width * ratio))
                }
            }
            .frame(height: 4)

            HStack(spacing: 4) {
                Text(stat.planTotal == 0 ? "未安排" : "\(stat.planDone)/\(stat.planTotal)")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(stat.planTotal == 0 ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
                if stat.recorded > 0 {
                    Text(Fmt.compact(stat.recorded))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(9)
        .frame(height: 192, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isCurrent ? Color.accentColor.opacity(0.1) : Color(uiColor: .tertiarySystemFill).opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isCurrent ? Color.accentColor.opacity(0.35) : .clear, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    private var previewText: String {
        guard let p = planPreview?.replacingOccurrences(of: "\n", with: " "),
              !p.trimmingCharacters(in: .whitespaces).isEmpty else {
            return " "
        }
        return p
    }
}