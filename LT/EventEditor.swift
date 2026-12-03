import SwiftUI

struct EditorTarget: Identifiable {
    let id = UUID()
    let event: TimeEvent?
    let prefillStart: Date?
    let prefillEnd: Date?
    let prefillNote: String
}

struct EventEditor: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    let target: EditorTarget

    @State private var category: TimeCategory?
    @State private var start: Date
    @State private var end: Date
    @State private var note: String
    @State private var confirmDelete = false
    @State private var showSplitSheet = false
    /// 时长选择（精确到分钟），修改后自动换算结束时间
    @State private var durationHours: Int
    @State private var durationMinutes: Int

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "order", ascending: true)])
    private var categories: FetchedResults<TimeCategory>

    /// 层级顺序：顶级（按 order）→ 其子分类（按 sortedChildren），过滤归档
    private var hierarchicalCategories: [(category: TimeCategory, isSub: Bool)] {
        let active = categories.filter { !$0.isArchived }
        var out: [(TimeCategory, Bool)] = []
        for top in active.filter({ !$0.isSubcategory }) {
            out.append((top, false))
            for child in top.sortedChildren where !child.isArchived {
                out.append((child, true))
            }
        }
        return out
    }

    private let isNew: Bool
    /// 编辑的是正在计时的事件（end == nil）：保存时保持计时中，不能写入结束时间
    private let wasRunning: Bool

    init(target: EditorTarget) {
        self.target = target
        self.isNew = target.event == nil
        self.wasRunning = (target.event != nil && target.event?.end == nil)
        if let e = target.event {
            _category = State(initialValue: e.category)
            _start = State(initialValue: e.start ?? Date())
            _end = State(initialValue: e.end ?? Date())
            _note = State(initialValue: e.note)
            let secs = max(60, (e.end ?? Date()).timeIntervalSince(e.start ?? Date()))
            _durationHours = State(initialValue: min(23, Int(secs) / 3600))
            _durationMinutes = State(initialValue: (Int(secs) / 60) % 60)
        } else {
            let s = target.prefillStart ?? Date().addingTimeInterval(-1800)
            let en = target.prefillEnd ?? Date()
            _category = State(initialValue: nil)
            _start = State(initialValue: s)
            _end = State(initialValue: en > s ? en : s.addingTimeInterval(1800))
            _note = State(initialValue: target.prefillNote)
            let secs = max(60, (en > s ? en : s.addingTimeInterval(1800)).timeIntervalSince(s))
            _durationHours = State(initialValue: min(23, Int(secs) / 3600))
            _durationMinutes = State(initialValue: (Int(secs) / 60) % 60)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("分类") {
                    // 层级列表：顶级在前，其子分类缩进跟随后；选中行打勾
                    ForEach(hierarchicalCategories, id: \.category.objectID) { entry in
                        let c = entry.category
                        let selected = c == category
                        Button {
                            category = c
                            Haptics.selection()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: c.icon)
                                    .font(.footnote)
                                    .frame(width: 26, height: 26)
                                    .background(Circle().fill(c.tint.opacity(0.16)))
                                    .foregroundStyle(c.tint)
                                Text(entry.isSub ? c.hierarchicalName : c.name)
                                    .font(entry.isSub ? .subheadline : .body)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(c.tint)
                                }
                            }
                            .padding(.leading, entry.isSub ? 20 : 0)
                            // Button + .buttonStyle(.plain)：命中区域只等于实际绘制内容，
                            // 中间 Spacer 和行尾空白点不动。撑成整行矩形才能「点哪都选中」。
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("时间") {
                    DatePicker("开始", selection: $start)
                    if wasRunning {
                        // 计时中的事件不显示结束选择器，避免保存时被写入结束时间
                        HStack {
                            Text("结束")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("计时中（至今）")
                                .foregroundStyle(.tint)
                        }
                    } else {
                        HStack {
                            Text("时长")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("小时", selection: $durationHours) {
                                ForEach(0..<24, id: \.self) { Text("\($0) 时") }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .frame(width: 62)
                            Picker("分钟", selection: $durationMinutes) {
                                ForEach(0..<60, id: \.self) { Text("\($0) 分") }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .frame(width: 62)
                        }
                        HStack {
                            Text("结束")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(Fmt.clock(end))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onChange(of: start) { if !wasRunning { syncEndFromDuration() } }
                .onChange(of: durationHours) { if !wasRunning { syncEndFromDuration() } }
                .onChange(of: durationMinutes) { if !wasRunning { syncEndFromDuration() } }

                Section("备注") {
                    TextField("这段时间在做什么（可不填）", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                }

                if !isNew && !wasRunning {
                    Section("拆分") {
                        Button {
                            showSplitSheet = true
                        } label: {
                            Label("拆分为多段", systemImage: "scissors")
                        }
                        .disabled(splitMaxSegments < 2)
                        if splitMaxSegments < 2 {
                            Text("总时长不足 2 分钟，无法拆分。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("删除这条记录", systemImage: "trash")
                        }
                        .confirmationDialog(
                            "删除后无法恢复，确认删除？",
                            isPresented: $confirmDelete,
                            titleVisibility: .visible
                        ) {
                            Button("删除", role: .destructive) { deleteRecord() }
                            Button("取消", role: .cancel) {}
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "补录" : "编辑记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") { save() }
                        .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $showSplitSheet) {
                EventSplitPanel(start: start, end: end) { points in
                    performSplit(points)
                }
            }
        }
    }

    /// 时长（小时/分钟）或开始时间变化后，重新换算结束时间
    private func syncEndFromDuration() {
        if durationHours == 0 && durationMinutes == 0 {
            durationMinutes = 1 // 最短 1 分钟；onChange 会再次回调本函数
            return
        }
        end = start.addingTimeInterval(
            TimeInterval(durationHours * 3600 + durationMinutes * 60)
        )
    }

    private func save() {
        let e = target.event ?? TimeEvent(context: context)
        if target.event == nil { e.id = UUID() }
        e.note = note
        e.start = start
        if wasRunning {
            e.end = nil // 编辑备注/分类不改变计时中状态
        } else {
            e.end = max(end, start.addingTimeInterval(60))
        }
        e.category = category
        LTData.save(context)
        Haptics.success()
        dismiss()
    }

    private func deleteRecord() {
        if let e = target.event {
            // 先清同步映射（顺手记墓碑）再删本地对象：否则这条记录若来自系统日历导入，
            // 下次同步会被当新事件重新导回来，删除永远不生效
            if let uuid = e.id?.uuidString { EventKitSync.shared.unmapEvent(uuid) }
            context.delete(e)
            LTData.save(context)
            Haptics.success()
        }
        dismiss()
    }

    // MARK: - 拆分

    /// 至少每段 1 分钟，故段数上限 = 总分钟数，且最多 6 段
    private var splitMaxSegments: Int {
        min(6, max(0, Int(end.timeIntervalSince(start) / 60)))
    }

    /// 把一条记录拆成多段：原记录保留第一段，其后每段新建一条，最后只保存一次。
    /// 原记录 id 不变（保留 EventKitSync 映射），新段各自生成新 UUID。
    private func performSplit(_ points: [Date]) {
        guard !wasRunning, let e = target.event, let firstCut = points.first else {
            dismiss()
            return
        }
        // 面板按编辑器当前状态计算分割点；先把表单值落到原记录，保证各段与预览一致
        e.start = start
        e.note = note
        e.category = category
        e.end = firstCut

        var previous = firstCut
        for next in Array(points.dropFirst()) + [end] {
            let segment = TimeEvent(context: context)
            segment.id = UUID()
            segment.start = previous
            segment.end = next
            segment.note = note
            segment.category = category
            previous = next
        }

        LTData.save(context)
        Haptics.success()
        dismiss()
    }
}

// MARK: - 拆分面板

/// 只负责选段数与分割点，确认后交给 EventEditor 统一落库。
fileprivate struct EventSplitPanel: View {
    @Environment(\.dismiss) private var dismiss

    private let start: Date
    private let end: Date
    private let maxSegments: Int
    private let onConfirm: ([Date]) -> Void

    @State private var splitCount: Int
    @State private var splitPoints: [Date]

    init(start: Date, end: Date, onConfirm: @escaping ([Date]) -> Void) {
        self.start = start
        self.end = end
        self.onConfirm = onConfirm

        let total = max(60, end.timeIntervalSince(start))
        let limit = max(2, min(6, Int(total / 60)))
        self.maxSegments = limit

        _splitCount = State(initialValue: 2)
        _splitPoints = State(initialValue: Self.initialPoints(
            count: 2, start: start, end: end
        ))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: countBinding, in: 2...maxSegments) {
                        Text("段数：\(splitCount)")
                    }
                } footer: {
                    Text("可选 2–\(maxSegments) 段，每段不少于 1 分钟。")
                }

                Section("分割点") {
                    ForEach(splitPoints.indices, id: \.self) { index in
                        DatePicker(
                            "分割点 \(index + 1)",
                            selection: pointBinding(index),
                            displayedComponents: [.hourAndMinute]
                        )
                    }
                }

                Section("预览") {
                    ForEach(0..<splitCount, id: \.self) { index in
                        let bounds = segmentBounds(index)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("第 \(index + 1) 段")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            HStack {
                                Text("\(Fmt.clock(bounds.start)) – \(Fmt.clock(bounds.end))")
                                    .monospacedDigit()
                                Spacer()
                                Text(Fmt.duration(bounds.end.timeIntervalSince(bounds.start)))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("拆分记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("拆分") {
                        onConfirm(Self.normalized(splitPoints, start: start, end: end))
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    /// 段数变化时同步重建均匀分割点（一次到位，避免数组与段数短暂不匹配）
    private var countBinding: Binding<Int> {
        Binding(
            get: { splitCount },
            set: { newValue in
                let value = min(max(2, newValue), maxSegments)
                guard value != splitCount else { return }
                splitCount = value
                splitPoints = Self.initialPoints(count: value, start: start, end: end)
            }
        )
    }

    /// 单个分割点：选择后保持原事件 start 所在日期，并按前后相邻边界 ±60 秒即时钳制
    private func pointBinding(_ index: Int) -> Binding<Date> {
        Binding(
            get: {
                splitPoints.indices.contains(index) ? splitPoints[index] : start
            },
            set: { newValue in
                guard splitPoints.indices.contains(index) else { return }
                let picked = anchored(newValue)
                let lower = (index == 0 ? start : splitPoints[index - 1])
                    .addingTimeInterval(60)
                let upper = (index == splitPoints.count - 1 ? end : splitPoints[index + 1])
                    .addingTimeInterval(-60)
                let clamped = min(max(picked, lower), max(lower, upper))
                if splitPoints[index] != clamped {
                    splitPoints[index] = clamped
                }
            }
        )
    }

    /// 第 index 段（0 起）的起止：第一段从原 start 开始，最后一段到原 end 结束
    private func segmentBounds(_ index: Int) -> (start: Date, end: Date) {
        let lower: Date
        if index == 0 {
            lower = start
        } else {
            lower = splitPoints.indices.contains(index - 1) ? splitPoints[index - 1] : start
        }
        let upper: Date
        if index >= splitCount - 1 || !splitPoints.indices.contains(index) {
            upper = end
        } else {
            upper = splitPoints[index]
        }
        return (lower, upper)
    }

    // MARK: 分割点计算

    /// 初始分割点：优先用「均匀分布 + 四舍五入到分钟」；
    /// 时长只比 count 分钟多一点点时分钟取整会挤掉最小间隔，退回按秒精确均分
    private static func initialPoints(count: Int, start: Date, end: Date) -> [Date] {
        let rounded = normalized(
            evenlyDivided(count: count, start: start, end: end),
            start: start,
            end: end
        )
        if isValid(rounded, start: start, end: end) {
            return rounded
        }
        return exactDivided(count: count, start: start, end: end)
    }

    /// 在 start…end 内均匀取 count-1 个点，四舍五入到分钟
    private static func evenlyDivided(count: Int, start: Date, end: Date) -> [Date] {
        guard count > 1 else { return [] }
        let total = max(60, end.timeIntervalSince(start))
        return (1..<count).map { index in
            let offset = total * Double(index) / Double(count)
            return minuteRounded(start.addingTimeInterval(offset))
        }
    }

    /// 按秒精确均分：每段先保底 60 秒，剩余时长再平均摊到各段
    private static func exactDivided(count: Int, start: Date, end: Date) -> [Date] {
        guard count > 1 else { return [] }
        let total = max(60, end.timeIntervalSince(start))
        let slack = max(0, total - Double(count) * 60)
        return (1..<count).map { index in
            start.addingTimeInterval(
                Double(index) * 60 + slack * Double(index) / Double(count)
            )
        }
    }

    /// 分割点是否严格递增，且与起止、相邻点都至少间隔 60 秒
    private static func isValid(_ points: [Date], start: Date, end: Date) -> Bool {
        guard !points.isEmpty else { return false }
        var previous = start
        for point in points {
            if point.timeIntervalSince(previous) < 60 { return false }
            previous = point
        }
        return end.timeIntervalSince(previous) >= 60
    }

    private static func minuteRounded(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded() * 60)
    }

    /// 保证分割点严格递增、与起止及相邻分割点至少间隔 60 秒
    private static func normalized(_ points: [Date], start: Date, end: Date) -> [Date] {
        guard !points.isEmpty else { return [] }
        var out = points
        for index in out.indices {
            let lower = (index == 0 ? start : out[index - 1]).addingTimeInterval(60)
            if out[index] < lower { out[index] = lower }
        }
        for index in out.indices.reversed() {
            let upper = (index == out.count - 1 ? end : out[index + 1]).addingTimeInterval(-60)
            if out[index] > upper { out[index] = upper }
        }
        return out
    }

    /// 把 DatePicker 选出的时:分锚回原事件 start 所在的那一天；
    /// 跨零点的事件若选出的时刻早于开始时刻，视为次日，否则午夜后的分割点无法表示
    private func anchored(_ time: Date) -> Date {
        let candidate = Self.combine(dayFrom: start, timeFrom: time)
        let calendar = Calendar.current
        let crossesMidnight = calendar.startOfDay(for: end) > calendar.startOfDay(for: start)
        if crossesMidnight && candidate < start {
            return calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
        }
        return candidate
    }

    /// 把 DatePicker 选出的时:分拼回原事件 start 所在的那一天
    private static func combine(dayFrom day: Date, timeFrom time: Date) -> Date {
        let calendar = Calendar.current
        let dayParts = calendar.dateComponents([.year, .month, .day], from: day)
        let timeParts = calendar.dateComponents([.hour, .minute], from: time)
        var comps = DateComponents()
        comps.year = dayParts.year
        comps.month = dayParts.month
        comps.day = dayParts.day
        comps.hour = timeParts.hour
        comps.minute = timeParts.minute
        comps.second = 0
        return calendar.date(from: comps) ?? time
    }
}
