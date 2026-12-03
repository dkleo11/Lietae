import SwiftUI
import CoreData

/// 日页 iPad 双栏布局常量（compact 不使用）
private enum DayLayout {
    static let leftRatio: CGFloat = 0.38
    static let rightRatio: CGFloat = 0.62
    static let timelineMaxWidth: CGFloat = 640
}

struct PlanDayView: View {
    let date: Date

    @Environment(\.managedObjectContext) private var context
    @Environment(\.horizontalSizeClass) private var hSize
    @FetchRequest private var items: FetchedResults<PlanItem>

    @State private var newPoint = ""
    @State private var note: DailyNote?
    /// 晨间/夜晚批注的渲染源：必须走 @State，直接绑 Core Data 属性时占位文案不会消失
    @State private var morningDraft = ""
    @State private var eveningDraft = ""
    @State private var dayEvents: [TimeEvent] = []
    @State private var loaded = false
    @State private var eventTarget: EditorTarget?
    @State private var hourTarget: HourPlanTarget?
    @State private var scrollTimelineRequest = 0
    /// 今日实时渲染源：计时中的「已记 / 未记录 / 覆盖率 / 小时条」必须随时间走。
    /// 只触发 body 重算，不写库；2 秒一刷，肉眼是连续增长。
    @State private var now = Date()
    private let liveTicker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    /// 非 TimeEvent 的原地修改（如计划要点勾选）也要重绘本页的聚合视图
    @State private var rowRefresh = 0

    init(date: Date) {
        self.date = date
        let d = LTData.startOfDay(date)
        _items = FetchRequest(
            sortDescriptors: [
                NSSortDescriptor(key: "hour", ascending: true),
                NSSortDescriptor(key: "text", ascending: true),
            ],
            predicate: NSPredicate(format: "date == %@", d as NSDate)
        )
    }

    private var isToday: Bool { LTData.isSameDay(date, Date()) }

    private var recordedSeconds: TimeInterval {
        // 当天并集口径：并行记录不重复计
        LTData.recordedSeconds(on: date, events: dayEvents)
    }

    private var slices: [CategorySlice] {
        // 按当天裁剪：跨零点事件只计入当天内的部分
        LTData.aggregateDay(date, events: dayEvents)
    }

    private var unscheduledItems: [PlanItem] {
        items.filter { $0.hour < 0 }
    }

    /// 时间轴的时段：全天 0–23 点。没有记录的小时也保留位置（行内展示「未记录」），
    /// 这样时间轴始终是完整的一天，未记录的时间不会被裁掉（原实现固定 6–23 点，
    /// 0–5 点等无数据的小时整行缺失）。
    private var axisHours: [Int] { Array(0...23) }

    // MARK: - 顶部摘要

    private var planDone: Int { items.reduce(0) { $0 + ($1.isDone ? 1 : 0) } }

    /// 记录覆盖比例：今天按「从零点到现在」算，往日按整天算
    private var coverage: Double {
        let elapsed: TimeInterval = isToday
            ? max(3600, now.timeIntervalSince(LTData.startOfDay(date)))
            : 86400
        return min(1, recordedSeconds / elapsed)
    }

    private var coveragePercent: Int { Int((coverage * 100).rounded()) }

    var body: some View {
        Group {
            if hSize == .regular {
                regularContent
            } else {
                compactContent
            }
        }
        .navigationTitle(Fmt.fullDay(date))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !loaded {
                let n = LTData.ensureDailyNote(on: date, in: context)
                note = n
                morningDraft = n.morning      // DailyNote 的 morning/evening 是非可选 String
                eveningDraft = n.evening
                loaded = true
            }
            reloadEvents()
        }
        .sheet(item: $eventTarget) { t in
            EventEditor(target: t)
        }
        .sheet(item: $hourTarget) { t in
            HourPlanEditor(target: t)
        }
        .onReceive(liveTicker) { _ in
            if isToday { now = Date() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange, object: context)) { note in
            // 本页的 dayEvents 是 onAppear 手动取的数组，新增/编辑/删除记录后
            // 「时间轴」和「今日时间」不会自动重拉——这里只对 TimeEvent 的增删改重取
            let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey]
            var timeEventTouched = false
            var anyTouched = false
            for key in keys {
                guard let set = note.userInfo?[key] as? NSSet else { continue }
                let objs = set.allObjects
                if !objs.isEmpty { anyTouched = true }
                if objs.contains(where: { $0 is TimeEvent }) { timeEventTouched = true }
            }
            if timeEventTouched {
                reloadEvents()
            } else if anyTouched {
                rowRefresh &+= 1   // 计划要点勾选等原地修改：重绘小时条/计数
            }
        }
    }

    // MARK: - compact（iPhone 单列，保持原样）

    private var compactContent: some View {
        ScrollViewReader { proxy in
            List {
                planInputSection
                unscheduledRows
                timelineSection
                todayTimeSection
                morningSection
                eveningSection
            }
            .safeAreaInset(edge: .top) {
                summaryBar {
                    withAnimation { proxy.scrollTo("timeline", anchor: .top) }
                }
            }
        }
    }

    // MARK: - regular（iPad 左右双栏：左=计划要点+日志，右=时间轴+今日时间）

    private var regularContent: some View {
        VStack(spacing: 0) {
            summaryBar { scrollTimelineRequest += 1 }
            GeometryReader { geo in
                HStack(alignment: .top, spacing: 0) {
                    List {
                        planInputSection
                        unscheduledRows
                        morningSection
                        eveningSection
                    }
                    .frame(width: geo.size.width * DayLayout.leftRatio)

                    ScrollViewReader { proxy in
                        List {
                            timelineSection
                            todayTimeSection
                        }
                        .readableContent(maxWidth: DayLayout.timelineMaxWidth)
                        .onChange(of: scrollTimelineRequest) { _, _ in
                            withAnimation { proxy.scrollTo("timeline", anchor: .top) }
                        }
                    }
                    .frame(width: geo.size.width * DayLayout.rightRatio)
                }
            }
        }
    }

    // MARK: - 分区（compact / regular 共用）

    private var planInputSection: some View {
        Section {
            HStack(spacing: 10) {
                CompletionCircle(done: false, size: 20)
                TextField("添加一条日计划要点…", text: $newPoint)
                    .onSubmit(addPoint)
                if !newPoint.isEmpty {
                    Button(action: addPoint) {
                        Image(systemName: "arrow.up.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Label("日计划要点", systemImage: "square.and.pencil")
        } footer: {
            if items.isEmpty && newPoint.isEmpty {
                Text("写下今天要做的事，完成后逐条勾选。")
            }
        }
    }

    @ViewBuilder
    private var unscheduledRows: some View {
        if !unscheduledItems.isEmpty {
            ForEach(unscheduledItems) { item in
                PlanPointRow(item: item, showsHour: false) {
                    hourTarget = HourPlanTarget(date: date, hour: Int(item.hour), existing: item)
                }
            }
            .onDelete { indexSet in
                deletePoints(unscheduledItems, indexSet)
            }
        }
    }

    private var timelineSection: some View {
        Section {
            ForEach(axisHours, id: \.self) { h in
                HourAxisRow(
                    hour: h,
                    plans: items.filter { Int($0.hour) == h },
                    segments: segments(in: h),
                    isCurrentHour: isToday && LTData.iso.component(.hour, from: now) == h
                ) {
                    hourTarget = HourPlanTarget(date: date, hour: h, existing: nil)
                } onRecord: {
                    eventTarget = EditorTarget(
                        event: nil,
                        prefillStart: hourDate(h),
                        prefillEnd: hourDate(h).addingTimeInterval(3600),
                        prefillNote: ""
                    )
                }
            }
        } header: {
            Label("时间轴", systemImage: "clock")
        } footer: {
            Text("左列为计划，右列为按小时的实况记录，点击一行可排计划或补录。")
        }
        .id("timeline")
    }

    private var todayTimeSection: some View {
        Section {
            if dayEvents.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(isToday ? "今天还没有时间记录，可到「时间线」开始记录" : "这天没有时间记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(slices) { s in
                    TargetRow(slice: s)
                }
                HStack(spacing: 10) {
                    Image(systemName: "timer")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text("合计")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(Fmt.duration(recordedSeconds))
                        .font(.subheadline.monospacedDigit().weight(.medium))
                }
                if let unrecorded = unrecordedSeconds {
                    HStack(spacing: 10) {
                        Image(systemName: "hourglass")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(isToday ? "未记录（到当前时间）" : "未记录")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Text(Fmt.duration(unrecorded))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            Label("今日时间", systemImage: "chart.bar.fill")
        }
    }

    private var morningSection: some View {
        Section {
            NoteTextEditor(placeholder: "写下今天的重点与状态…",
                           minHeight: 80, font: .subheadline, text: morningBinding)
        } header: {
            Label("晨间日志", systemImage: "sun.haze")
        }
    }

    private var eveningSection: some View {
        Section {
            NoteTextEditor(placeholder: "今天做了什么、明天注意什么…",
                           minHeight: 80, font: .subheadline, text: eveningBinding)
        } header: {
            Label("夜晚总结", systemImage: "moon.stars")
        }
    }

    // MARK: - 顶部摘要（横贯两栏）

    @ViewBuilder
    private func summaryBar(onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Text("计划 \(planDone)/\(items.count)")
                    .monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
                Text("已记 \(Fmt.duration(recordedSeconds))")
                    .monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
                Text("覆盖 \(coveragePercent)%")
                    .monospacedDigit()
                Spacer(minLength: 8)
                Image(systemName: "arrow.down.to.line")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 时间轴数据

    private func hourDate(_ hour: Int) -> Date {
        LTData.startOfDay(date).addingTimeInterval(TimeInterval(hour * 3600))
    }

    /// 该小时内每段记录的占比。同一分类的重叠记录会合并，避免重复分段；
    /// 并行事件用 lane（上下层）区分。
    private func segments(in hour: Int) -> [HourSegment] {
        let h0 = hourDate(hour)
        let h1 = h0.addingTimeInterval(3600)

        // 先按分类归并重叠区间
        var groups: [String: [(from: TimeInterval, to: TimeInterval, color: Color)]] = [:]
        var order: [String] = []
        for e in dayEvents {
            let s = e.start ?? h0
            let en = e.end ?? max(s, min(now, h1))
            let from = max(0, s.timeIntervalSince(h0))
            let to = min(3600, en.timeIntervalSince(h0))
            guard to > from else { continue }
            // 按分类 id 归并重叠区间：不同父分类下的同名子分类（或同名顶级）不能混成一组；
            // 无分类的事件用自身 id 兜底（原 `?? UUID()` 每次渲染生成新 key，分组会漂移）
            let key = e.category?.id?.uuidString ?? "uncat-\(e.id?.uuidString ?? "none")"
            if groups[key] == nil {
                order.append(key)
                groups[key] = []
            }
            groups[key]?.append((from, to, e.tint))
        }

        var merged: [(from: Double, width: Double, color: Color)] = []
        for key in order {
            let list = (groups[key] ?? []).sorted { $0.from < $1.from }
            guard let first = list.first else { continue }
            var curFrom = first.from
            var curTo = first.to
            var curColor = first.color
            for seg in list.dropFirst() {
                if seg.from <= curTo {
                    curTo = max(curTo, seg.to)
                } else {
                    merged.append((curFrom / 3600, (curTo - curFrom) / 3600, curColor))
                    curFrom = seg.from
                    curTo = seg.to
                    curColor = seg.color
                }
            }
            merged.append((curFrom / 3600, (curTo - curFrom) / 3600, curColor))
        }

        // 分配上下两层（最多两层，更多并行并入第二层薄层叠）
        merged.sort { $0.from < $1.from }
        var laneEnds: [Double] = [-1, -1]
        var out: [HourSegment] = []
        for m in merged {
            var lane = 0
            if m.from < laneEnds[0] { lane = 1 }
            laneEnds[lane] = m.from + m.width
            out.append(HourSegment(offset: m.from, width: m.width, color: m.color, lane: lane))
        }
        return out
    }

    private var unrecordedSeconds: TimeInterval? {
        guard isToday else { return nil }
        let start = min(dayEvents.first?.start ?? now, now)
        return max(0, now.timeIntervalSince(start) - recordedSeconds)
    }

    private func reloadEvents() {
        // 含跨零点事件（与该天有交集即取）
        dayEvents = LTData.fetchEvents(overlappingDay: date, in: context)
    }

    private func addPoint() {
        let text = newPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let item = PlanItem(context: context)
        item.id = UUID()
        item.date = LTData.startOfDay(date)
        item.text = text
        item.isDone = false
        item.hour = -1
        LTData.save(context)
        newPoint = ""
        Haptics.light()
    }

    private func deletePoints(_ list: [PlanItem], _ indexSet: IndexSet) {
        for i in indexSet {
            context.delete(list[i])
        }
        LTData.save(context)
    }

    private var morningBinding: Binding<String> {
        Binding(
            get: { morningDraft },
            set: { v in
                morningDraft = v      // 先改渲染源 → 占位文案当帧消失
                note?.morning = v
                LTData.save(context)
            }
        )
    }

    private var eveningBinding: Binding<String> {
        Binding(
            get: { eveningDraft },
            set: { v in
                eveningDraft = v
                note?.evening = v
                LTData.save(context)
            }
        )
    }
}

// MARK: - 时间轴的一行

struct HourSegment: Identifiable {
    let id = UUID()
    let offset: Double
    let width: Double
    let color: Color
    var lane: Int = 0
}

/// 空小时行的极淡虚线占位
struct HourDashedRule: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: rect.height / 2))
        p.addLine(to: CGPoint(x: rect.width, y: rect.height / 2))
        return p
    }
}

struct HourAxisRow: View {
    let hour: Int
    let plans: [PlanItem]
    let segments: [HourSegment]
    let isCurrentHour: Bool
    let onPlan: () -> Void
    let onRecord: () -> Void

    private var isEmpty: Bool { plans.isEmpty && segments.isEmpty }

    private var laneCount: Int { (segments.map(\.lane).max() ?? 0) + 1 }

    private var barHeight: CGFloat { laneCount <= 1 ? 10 : 4.5 }

    private func laneY(_ lane: Int) -> CGFloat {
        laneCount <= 1 ? 1 : (1.25 + CGFloat(lane) * 5)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(Fmt.hourLabel(hour))
                .font(.caption.monospacedDigit())
                .foregroundStyle(
                    isEmpty
                        ? Color.secondary.opacity(0.5)
                        : (isCurrentHour ? Color.accentColor : Color.secondary)
                )
                .frame(width: 44, alignment: .leading)
                .padding(.leading, 3)

            VStack(alignment: .leading, spacing: 4) {
                if let first = plans.first {
                    HStack(spacing: 5) {
                        Image(systemName: first.isDone ? "circle.inset.filled" : "circle")
                            .font(.system(size: 9))
                            .foregroundStyle(first.isDone ? Color.accentColor : Color.secondary.opacity(0.6))
                        Text(first.text)
                            .font(.footnote)
                            .foregroundStyle(first.isDone ? Color.secondary : Color.primary)
                            .strikethrough(first.isDone, color: .secondary)
                            .lineLimit(1)
                        if plans.count > 1 {
                            Text("+\(plans.count - 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                axisTrack
            }

            Spacer(minLength: 0)

            Menu {
                Button {
                    onPlan()
                } label: {
                    Label(plans.isEmpty ? "排一条计划" : "修改这一小时的计划", systemImage: "square.and.pencil")
                }
                Button {
                    onRecord()
                } label: {
                    Label("补录这段时间", systemImage: "clock.arrow.circlepath")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color(uiColor: .tertiarySystemFill)))
            }
            .buttonStyle(.plain)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .background(isCurrentHour ? Color.accentColor.opacity(0.06) : Color.clear)
        .overlay(alignment: .leading) {
            if isCurrentHour {
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 2.5)
            }
        }
        .onTapGesture { onPlan() }
    }

    @ViewBuilder
    private var axisTrack: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if isEmpty {
                    HStack(spacing: 6) {
                        Text("未记录")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                        HourDashedRule()
                            .stroke(
                                Color.secondary.opacity(0.2),
                                style: StrokeStyle(lineWidth: 1, dash: [2, 3])
                            )
                            .frame(height: 12)
                    }
                } else {
                    Capsule()
                        .fill(Color.secondary.opacity(0.08))
                        .frame(height: 12)
                    ForEach(segments) { seg in
                        RoundedRectangle(cornerRadius: barHeight / 2)
                            .fill(seg.color)
                            .frame(
                                width: max(3, geo.size.width * seg.width),
                                height: barHeight
                            )
                            .offset(x: geo.size.width * seg.offset, y: laneY(seg.lane))
                    }
                }
            }
            .frame(height: 12)
        }
        .frame(height: 12)
    }
}

// MARK: - 要点行

struct PlanPointRow: View {
    @Environment(\.managedObjectContext) private var context
    /// @ObservedObject：isDone 原地修改时行要立即重渲染。
    /// 用 `let item` 时 @FetchRequest 只在增删时通知，勾选后圆点/划线要等整页重算才变（时间线卡片上尤其明显）。
    @ObservedObject var item: PlanItem
    var showsHour: Bool = false
    /// 时间线里只读展示时传 false：长按菜单不出现「安排时间」（那里没有排时段的面板）
    var allowsSchedule: Bool = true
    let onSchedule: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            CompletionCircle(done: item.isDone, size: 21)
                .onTapGesture {
                    item.isDone.toggle()
                    LTData.save(context)
                    Haptics.light()
                }
            Text(item.text)
                .strikethrough(item.isDone, color: .secondary)
                .foregroundStyle(item.isDone ? .secondary : .primary)
            Spacer(minLength: 4)
            if showsHour {
                Button(action: onSchedule) {
                    Text(Fmt.hourLabel(Int(item.hour)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                }
                .buttonStyle(.plain)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            item.isDone.toggle()
            LTData.save(context)
            Haptics.light()
        }
        .contextMenu {
            if allowsSchedule {
                Button {
                    onSchedule()
                } label: {
                    Label(showsHour ? "改时间" : "安排时间", systemImage: "clock")
                }
            }
            Button {
                item.isDone.toggle()
                LTData.save(context)
            } label: {
                Label(item.isDone ? "标记未完成" : "标记完成", systemImage: "circle")
            }
        }
    }
}

// MARK: - 给某一小时排计划

struct HourPlanTarget: Identifiable {
    let id = UUID()
    let date: Date
    let hour: Int
    let existing: PlanItem?
    var isNewSlot: Bool { existing == nil }
}

struct HourPlanEditor: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    let target: HourPlanTarget

    @State private var text = ""
    @State private var hour: Int
    @FocusState private var focused: Bool

    init(target: HourPlanTarget) {
        self.target = target
        _hour = State(initialValue: max(0, min(23, target.hour)))
        _text = State(initialValue: target.existing?.text ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("这段时间要做什么…", text: $text, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($focused)
                } header: {
                    Text("计划内容")
                } footer: {
                    Text("会出现在 \(Fmt.fullDay(target.date)) 的时间轴上")
                }

                Section("时段") {
                    Picker("开始时间", selection: $hour) {
                        ForEach(0...23, id: \.self) { h in
                            Text(Fmt.hourLabel(h)).tag(h)
                        }
                    }
                    .pickerStyle(.wheel)
                    .frame(height: 120)
                }
            }
            .navigationTitle("排计划")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func save() {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let item: PlanItem
        if let existing = target.existing {
            item = existing
        } else {
            item = PlanItem(context: context)
            item.id = UUID()
            item.date = LTData.startOfDay(target.date)
            item.isDone = false
        }
        item.text = value
        item.hour = Int16(hour)
        LTData.save(context)
        Haptics.success()
        dismiss()
    }
}