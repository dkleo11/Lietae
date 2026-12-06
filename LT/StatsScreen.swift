import SwiftUI
import Charts

struct StatsScreen: View {
    enum Scope: String, CaseIterable, Identifiable {
        case today = "今日"
        case week = "本周"
        case month = "本月"
        var id: String { rawValue }
    }

    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @State private var scope: Scope = .today
    @State private var events: [TimeEvent] = []
    /// 计时中：概览/趋势的数字要随时间走（只改渲染源，不重拉数据）
    @State private var now = Date()
    private let liveTicker = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    // MARK: - 时间范围

    /// 完整周期 [start, end)，end 为开区间
    private var period: (start: Date, end: Date) {
        switch scope {
        case .today:
            let s = LTData.startOfDay(now)
            return (s, LTData.addDays(s, 1))
        case .week:
            let s = LTData.monday(of: now)
            return (s, LTData.addDays(s, 7))
        case .month:
            let s = LTData.monthStart(of: now)
            return (s, LTData.addMonths(s, 1))
        }
    }

    /// 只统计到此刻（未来时间不计入）
    private var limitedEnd: Date { min(now, period.end) }

    private var totalSeconds: TimeInterval { max(0, limitedEnd.timeIntervalSince(period.start)) }

    private var coveragePercent: Int {
        guard totalSeconds > 0 else { return 0 }
        return Int((recordedSeconds / totalSeconds * 100).rounded())
    }

    /// 已过天数，用于把「每日目标」折算成周期目标
    private var elapsedDays: Double {
        guard scope != .today else { return 1 }
        let n = LTData.iso.dateComponents([.day], from: period.start, to: LTData.startOfDay(now)).day ?? 0
        return Double(max(1, n + 1))
    }

    // MARK: - 数据

    private struct Span {
        let start: Date
        let end: Date
        let name: String
        let tint: Color
    }

    private var spans: [Span] {
        events.compactMap { e in
            guard let s = e.start else { return nil }
            let end = max(s, e.end ?? now)
            return Span(start: s, end: end, name: e.category?.hierarchicalName ?? "未分类", tint: e.tint)
        }
    }

    private var slices: [CategorySlice] { LTData.aggregate(events) }

    /// 与「已记录」同口径的分类聚合：只算落在 [周期起点, 此刻] 内的重叠秒数
    private var clippedSlices: [CategorySlice] {
        let targets = Dictionary(slices.map { ($0.name, $0.target) }, uniquingKeysWith: { a, _ in a })
        var acc: [String: (tint: Color, seconds: TimeInterval)] = [:]
        for e in spans {
            let lo = max(e.start, period.start)
            let hi = min(e.end, limitedEnd)
            guard hi > lo else { continue }
            var v = acc[e.name] ?? (e.tint, 0)
            v.seconds += hi.timeIntervalSince(lo)
            acc[e.name] = v
        }
        return acc
            .map { CategorySlice(name: $0.key, tint: $0.value.tint, seconds: $0.value.seconds, target: targets[$0.key] ?? 0) }
            .sorted { $0.seconds > $1.seconds }
    }

    private var recordedSeconds: TimeInterval {
        // 并集口径：并行记录不重复累加，覆盖率不会 >100%
        let ranges = spans
            .filter { $0.end > $0.start }
            .map { (max($0.start, period.start), min($0.end, limitedEnd)) }
            .filter { $0.1 > $0.0 }
        return LTData.unionSeconds(ranges)
    }

    /// 周期内的桶起点：今日 24 个小时，本周 7 天，本月每一天
    private var buckets: [Date] {
        switch scope {
        case .today:
            let s = period.start
            return (0..<24).map { s.addingTimeInterval(Double($0) * 3600) }
        case .week:
            return (0..<7).map { LTData.addDays(period.start, $0) }
        case .month:
            let s = period.start
            let days = LTData.iso.dateComponents([.day], from: s, to: period.end).day ?? 30
            return (0..<max(1, days)).map { LTData.addDays(s, $0) }
        }
    }

    /// 桶的结束时刻；按日历进位，避免夏令时日期长度不是 86400 秒
    private func bucketEnd(_ b: Date) -> Date {
        scope == .today ? b.addingTimeInterval(3600) : LTData.addDays(b, 1)
    }

    private var trendPoints: [TrendPoint] {
        let limit = limitedEnd
        var out: [TrendPoint] = []
        for b in buckets {
            let bStart = b
            let bEnd = min(bucketEnd(bStart), limit)
            guard bEnd > bStart else { continue }
            var acc: [String: (seconds: TimeInterval, tint: Color)] = [:]
            for e in spans {
                let lo = max(e.start, bStart)
                let hi = min(e.end, bEnd)
                guard hi > lo else { continue }
                var v = acc[e.name] ?? (0, e.tint)
                v.seconds += hi.timeIntervalSince(lo)
                acc[e.name] = v
            }
            for (name, v) in acc {
                out.append(TrendPoint(bucket: bStart, category: name, tint: v.tint, seconds: v.seconds))
            }
        }
        return out
    }

    /// 24 个小时的平均记录秒数（今日即当日值；周/月按已过天数平均）
    private var hourlyAverage: [TimeInterval] {
        let dayStart = period.start
        let limit = limitedEnd
        var raw = [TimeInterval](repeating: 0, count: 24)
        for e in spans {
            for h in 0..<24 {
                let lo = max(e.start, dayStart.addingTimeInterval(Double(h) * 3600))
                let hi = min(e.end, dayStart.addingTimeInterval(Double(h + 1) * 3600), limit)
                if hi > lo { raw[h] += hi.timeIntervalSince(lo) }
            }
        }
        let d = max(1, elapsedDays)
        return raw.map { $0 / d }
    }

    // MARK: - 轴

    private var xUnit: Calendar.Component { scope == .today ? .hour : .day }

    private var axisTicks: [Date] {
        switch scope {
        case .today:
            // 终点 24:00 贴着绘图区右缘，标签会被裁成「…」，改由 footer 说明 0–24 点
            return [0, 6, 12, 18].map { period.start.addingTimeInterval(Double($0) * 3600) }
        case .week:
            return buckets
        case .month:
            return buckets.filter { d in
                d == buckets.first || LTData.iso.component(.day, from: d) % 5 == 0
            }
        }
    }

    private func axisLabel(_ d: Date) -> String {
        switch scope {
        case .today:
            return "\(LTData.iso.component(.hour, from: d))"
        case .week:
            let idx = LTData.iso.dateComponents([.day], from: period.start, to: d).day ?? 0
            return Fmt.weekdayShort[max(0, min(6, idx))]
        case .month:
            return StatsFmt.day(d)
        }
    }

    private var legendNames: [String] { slices.map(\.name) }
    private var legendTints: [Color] { slices.map(\.tint) }

    /// 周/月的目标按已过天数累计，避免「本周 2 小时 > 每日目标 1 小时」的误读
    private var targetSlices: [CategorySlice] {
        let base = clippedSlices
        guard scope != .today else { return base }
        let m = max(1, elapsedDays)
        return base.map {
            CategorySlice(name: $0.name, tint: $0.tint, seconds: $0.seconds, target: $0.target * m)
        }
    }

    // MARK: - 视图

    var body: some View {
        NavigationStack {
            List {
                pickerRow

                overviewSection

                if slices.isEmpty {
                    emptySection
                } else {
                    distributionSection
                    rhythmSection
                    detailSection
                }
            }
            .listStyle(.insetGrouped)
            // iPad：整页收窄到可读宽度居中；iPhone 原样
            .readableContent(maxWidth: 860)
            .floatingTabCompensation(0, regular: 24)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("统计")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    AIEntryButton()
                }
            }
            .onAppear { reload() }
            .onChange(of: scope) { _, _ in reload() }
            // 跨天/回前台刷新：App 挂后台过夜再回来时 onAppear 不会再触发，
            // 「今日」会一直显示昨天的口径（与时间线页跨天不刷新是同一类坑）
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { reload() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                reload()
            }
            // 计时中每 5 秒刷新渲染源（只在有进行中的记录时触发，避免空转重绘图表）
            .onReceive(liveTicker) { _ in
                if events.contains(where: { $0.end == nil }) { now = Date() }
            }
        }
    }

    private var pickerRow: some View {
        Picker("范围", selection: $scope) {
            ForEach(Scope.allCases) { s in
                Text(s.rawValue).tag(s)
            }
        }
        .pickerStyle(.segmented)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    private var overviewSection: some View {
        Section {
            VStack(spacing: 5) {
                Text(Fmt.duration(recordedSeconds))
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("已记录 · 共 \(Fmt.duration(totalSeconds)) · 覆盖 \(coveragePercent)%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)

            Chart(clippedSlices) { s in
                SectorMark(
                    angle: .value("时长", s.seconds),
                    innerRadius: .ratio(0.62),
                    angularInset: 1.2
                )
                .foregroundStyle(s.tint)
                .cornerRadius(3)
            }
            .frame(height: 190)
            .chartLegend(.hidden)
            .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))

            if !slices.isEmpty {
                donutLegend
                    .listRowInsets(EdgeInsets(top: -4, leading: 16, bottom: 10, trailing: 16))
            }

            HStack {
                Label("未记录", systemImage: "hourglass")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(Fmt.duration(max(0, totalSeconds - recordedSeconds)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            if scope != .today {
                HStack {
                    Label("日均", systemImage: "calendar")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(Fmt.duration(recordedSeconds / elapsedDays))
                        .monospacedDigit()
                }
            }
        } header: {
            Text("概览")
        }
    }

    private var donutLegend: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
            alignment: .leading,
            spacing: 5
        ) {
            ForEach(clippedSlices.prefix(6)) { s in
                HStack(spacing: 5) {
                    Circle()
                        .fill(s.tint)
                        .frame(width: 7, height: 7)
                    Text(s.name)
                        .font(.caption2)
                        .lineLimit(1)
                    Text(shareText(s))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func shareText(_ s: CategorySlice) -> String {
        guard recordedSeconds > 0 else { return "0%" }
        let p = Int((s.seconds / recordedSeconds * 100).rounded())
        return "\(p)%"
    }

    private var emptySection: some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "chart.pie")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.tertiary)
                Text("此范围暂无时间记录")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }

    private var distributionSection: some View {
        Section {
            TrendBarChart(
                points: trendPoints,
                xDomain: period.start...period.end,
                ticks: axisTicks,
                unit: xUnit,
                legendNames: legendNames,
                legendTints: legendTints,
                tickLabel: axisLabel
            )
            .frame(height: 180)
            .listRowInsets(EdgeInsets(top: 12, leading: 8, bottom: 6, trailing: 12))
        } header: {
            Text(scope == .today ? "分时分布" : "每日分布")
        } footer: {
            Text(scope == .today ? "横轴为 0–24 点。每根柱为对应小时的记录时长，按分类堆叠。" : "每根柱为当天的记录时长，按分类堆叠。")
        }
    }

    private var rhythmSection: some View {
        Section {
            HourHeatStrip(hours: hourlyAverage, tint: .accentColor)
                .padding(.vertical, 4)
        } header: {
            Text("作息时段")
        } footer: {
            Text(scope == .today
                 ? "每格对应当前小时的记录时长，满 1 小时为最深。"
                 : "每格为已过 \(Int(elapsedDays)) 天的平均每小时记录，满 1 小时为最深。")
        }
    }

    private var detailSection: some View {
        Section {
            ForEach(targetSlices) { s in
                TargetRow(slice: s)
            }
        } header: {
            Text("分类详情")
        } footer: {
            if scope != .today {
                Text("目标按已过 \(Int(elapsedDays)) 天累计。")
            }
        }
    }

    // MARK: - 载入

    private func reload() {
        let p = period
        events = LTData.fetchEvents(from: p.start, to: p.end, in: context)
    }
}

// MARK: - 堆叠柱状图

private struct TrendPoint: Identifiable {
    let bucket: Date
    let category: String
    let tint: Color
    let seconds: TimeInterval

    var id: String { "\(bucket.timeIntervalSince1970)-\(category)" }
}

private struct TrendBarChart: View {
    let points: [TrendPoint]
    let xDomain: ClosedRange<Date>
    let ticks: [Date]
    let unit: Calendar.Component
    let legendNames: [String]
    let legendTints: [Color]
    let tickLabel: (Date) -> String

    var body: some View {
        Chart {
            ForEach(points) { p in
                BarMark(
                    x: .value("时间", p.bucket, unit: unit),
                    y: .value("时长", max(0, p.seconds / 60))
                )
                .foregroundStyle(by: .value("分类", p.category))
            }
        }
        .chartXScale(domain: xDomain)
        .chartXAxis {
            AxisMarks(values: ticks) { value in
                AxisTick()
                AxisValueLabel {
                    if let d = value.as(Date.self) {
                        Text(tickLabel(d))
                            .font(.caption2)
                            .monospacedDigit()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text(Fmt.compact(v * 60))
                            .font(.caption2)
                            .monospacedDigit()
                    }
                }
            }
        }
        .chartForegroundStyleScale(domain: legendNames, range: legendTints)
        .chartLegend(position: .bottom, alignment: .leading, spacing: 6)
        .font(.caption2)
    }
}

// MARK: - 24 小时作息条

private struct HourHeatStrip: View {
    /// 24 个格子的秒数
    let hours: [TimeInterval]
    let tint: Color

    private var normalized: [Double] {
        (0..<24).map { h in
            let s = h < hours.count ? hours[h] : 0
            // sqrt 让小数据段也能分辨，且 0 → 0、满一小时 → 1
            return sqrt(min(1, max(0, s / 3600)))
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                ForEach(0..<24, id: \.self) { h in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(tint.opacity(0.07 + 0.93 * normalized[h]))
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                }
            }
            .accessibilityLabel("24 小时记录分布")

            HStack(spacing: 0) {
                ForEach(0..<4, id: \.self) { i in
                    Text(verbatim: "\(i * 6)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(verbatim: "24")
            }
            .font(.caption2)
            .monospacedDigit()
            .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - 日期格式

private enum StatsFmt {
    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Fmt.zh
        f.dateFormat = "M/d"
        return f
    }()

    static func day(_ d: Date) -> String { dayFormatter.string(from: d) }
}