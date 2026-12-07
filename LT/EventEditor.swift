import CoreData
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
    /// 待合并的相邻记录（非 nil 时弹出合并确认）
    @State private var pendingMerge: TimeEvent?
    @State private var showMergeAlert = false
    /// 与新区间重叠、保存前需要确认覆盖的其它记录
    @State private var pendingOverwrite: [TimeEvent] = []
    @State private var showOverwriteAlert = false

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
    /// 相邻记录（并入上一条 / 下一条）：init 里用一次 fetch 取本记录前后 1 天窗口内已结束的其它记录
    private let previousEvent: TimeEvent?
    private let nextEvent: TimeEvent?

    init(target: EditorTarget) {
        self.target = target
        self.isNew = target.event == nil
        self.wasRunning = (target.event != nil && target.event?.end == nil)
        if let e = target.event {
            _category = State(initialValue: e.category)
            _start = State(initialValue: e.start ?? Date())
            _end = State(initialValue: e.end ?? Date())
            _note = State(initialValue: e.note)
        } else {
            let s = target.prefillStart ?? Date().addingTimeInterval(-1800)
            let en = target.prefillEnd ?? Date()
            _category = State(initialValue: nil)
            _start = State(initialValue: s)
            _end = State(initialValue: en > s ? en : s.addingTimeInterval(1800))
            _note = State(initialValue: target.prefillNote)
        }

        // 相邻记录只认已结束的（计时中的记录不能合并）。
        // 口径按「时间线上的上下一条」来定，而不是按「整段结束/开始」来定：
        // - 上一条 = 起点不晚于本记录起点的那条里最晚的一条（起点相同也算，并行记录同样是相邻行）
        // - 下一条 = 起点晚于本记录起点中最早的一条
        // 旧写法要求下一条 `start > 本记录终点`，于是「下一条落在本记录时段内部」
        // （例如忘了结束、后一段记在窗口内又记了一条）会被判成没有下一条，按钮变灰：
        // 用户明明看到时间轴上紧跟着一条记录，却点不动合并。
        if let e = target.event, e.end != nil, let s = e.start, let en = e.end,
           let ctx = e.managedObjectContext {
            let request = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
            request.predicate = NSPredicate(
                format: "end != nil AND start != nil AND start >= %@ AND start <= %@",
                LTData.addDays(s, -1) as NSDate,
                LTData.addDays(max(en, s), 1) as NSDate
            )
            let others = ((try? ctx.fetch(request)) ?? [])
                .filter { $0 !== e && $0.start != nil && $0.end != nil }
                .sorted { a, b in
                    let as_ = a.start ?? .distantPast
                    let bs = b.start ?? .distantPast
                    if as_ != bs { return as_ < bs }
                    // 起点相同也要稳定排序（否则同一份数据两次打开可能换人）
                    return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
                }
            self.previousEvent = others.last { ($0.start ?? .distantPast) <= s }
            self.nextEvent = others.first { ($0.start ?? .distantFuture) > s }
        } else {
            self.previousEvent = nil
            self.nextEvent = nil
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
                    // 只编辑时/分，秒数保留在绑定里（见 timeOnly 绑定）
                    DatePicker("开始", selection: startBinding, displayedComponents: [.hourAndMinute])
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
                        // 时长只读展示：只保留查看，仍不提供调节（改时长靠改开始/结束时间）
                        HStack {
                            Text("时长")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(Fmt.duration(max(0, end.timeIntervalSince(start))))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        DatePicker("结束", selection: endBinding, displayedComponents: [.hourAndMinute])
                    }
                }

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

                if !isNew && !wasRunning {
                    Section {
                        Button {
                            requestMerge(previousEvent)
                        } label: {
                            // 可合并时才用蓝色；不可合并（无相邻记录）保持系统灰，避免看着能点却没反应
                            Label("并入上一条", systemImage: "arrow.triangle.merge")
                                .foregroundStyle(previousEvent == nil ? Color.secondary : Color.blue)
                        }
                        .tint(.blue)
                        .disabled(previousEvent == nil)
                        Button {
                            requestMerge(nextEvent)
                        } label: {
                            Label("并入下一条", systemImage: "arrow.triangle.merge")
                                .foregroundStyle(nextEvent == nil ? Color.secondary : Color.blue)
                        }
                        .tint(.blue)
                        .disabled(nextEvent == nil)
                    } header: {
                        Text("合并")
                    } footer: {
                        Text("合并后以本记录的分类和备注为准，另一条会被删除。")
                    }
                }

                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("删除这条记录", systemImage: "trash")
                                .foregroundStyle(.red)
                        }
                        .tint(.red)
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
            .alert("合并记录", isPresented: $showMergeAlert) {
                Button("合并", role: .destructive) { applyMerge() }
                Button("取消", role: .cancel) { pendingMerge = nil }
            } message: {
                Text(mergeMessage)
            }
            .alert("时间重叠", isPresented: $showOverwriteAlert) {
                Button("覆盖", role: .destructive) { applyOverwrite() }
                Button("取消", role: .cancel) { pendingOverwrite = [] }
            } message: {
                Text(overwriteMessage)
            }
        }
    }

    // MARK: - 时间绑定（保留秒）

    /// 只把 DatePicker 选出的时/分合并回原 Date，年月日与秒一律沿用原值：
    /// 几秒长的记录被编辑后，秒数不会被「只显示时分」的选择器抹成整分钟
    private func timeOnly(_ source: Binding<Date>) -> Binding<Date> {
        Binding(
            get: { source.wrappedValue },
            set: { picked in
                let cal = Calendar.current
                let original = source.wrappedValue
                let day = cal.dateComponents([.year, .month, .day], from: original)
                let time = cal.dateComponents([.hour, .minute], from: picked)
                var comps = DateComponents()
                comps.year = day.year
                comps.month = day.month
                comps.day = day.day
                comps.hour = time.hour
                comps.minute = time.minute
                comps.second = cal.component(.second, from: original)
                source.wrappedValue = cal.date(from: comps) ?? picked
            }
        )
    }

    private var startBinding: Binding<Date> { timeOnly($start) }
    private var endBinding: Binding<Date> { timeOnly($end) }

    // MARK: - 保存

    private func save() {
        // 表单打开期间记录可能被云同步删除：对象已脱离 context 时任何写入都会被 Core Data 静默丢弃。
        // 此时若继续走重叠裁剪，会只裁掉别的记录、本记录却写不进去（半截状态）。
        if let e = target.event, e.managedObjectContext == nil {
            dismiss()
            return
        }
        if wasRunning {
            // 编辑备注/分类不改变计时中状态（end 保持 nil）
            persist(target.event, start: start, end: nil)
            return
        }
        let newStart = start
        let newEnd = max(end, start)
        let overlaps = newlyOverwrittenEvents(from: newStart, to: newEnd)
        guard overlaps.isEmpty else {
            // 与已有记录重叠：不直接保存，先弹系统提示，确认后再裁剪被覆盖的记录
            pendingOverwrite = overlaps
            showOverwriteAlert = true
            return
        }
        persist(target.event, start: newStart, end: newEnd)
    }

    /// 本记录编辑前的时间窗（新建记录为 nil）
    private var originalSpan: (start: Date, end: Date)? {
        guard let e = target.event, let s = e.start, let en = e.end else { return nil }
        return (s, en)
    }

    /// 这次编辑「新压住」的其它已结束记录。
    /// 只有覆盖范围比改动前更大才算被这次调整覆盖：Lietae 本身允许并行记录（多条同时进行），
    /// 编辑一条本来就和别的记录重叠的记录（哪怕只是改备注）时不能把并行的那条当被覆盖砍掉。
    private func newlyOverwrittenEvents(from newStart: Date, to newEnd: Date) -> [TimeEvent] {
        let overlapping = overlappingEvents(from: newStart, to: newEnd)
        guard let old = originalSpan else { return overlapping }
        return overlapping.filter { o in
            let before = Self.overlapSeconds(o, from: old.start, to: old.end)
            let after = Self.overlapSeconds(o, from: newStart, to: newEnd)
            return after > before + 0.5
        }
    }

    /// 其它记录与给定时间窗的重叠秒数
    private static func overlapSeconds(_ event: TimeEvent, from start: Date, to end: Date) -> TimeInterval {
        guard let s = event.start, let e = event.end, s < end, e > start else { return 0 }
        return max(0, min(e, end).timeIntervalSince(max(s, start)))
    }

    /// 统一落库：end 为 nil 表示仍在计时中；分类与备注取表单当前值
    private func persist(_ event: TimeEvent?, start newStart: Date, end newEnd: Date?) {
        // 目标对象已被删除（如云同步合并）：不写、不建新对象、不保存，直接关闭
        if let event, event.managedObjectContext == nil {
            dismiss()
            return
        }
        let e = event ?? TimeEvent(context: context)
        if event == nil { e.id = UUID() }
        e.start = newStart
        e.end = newEnd
        e.note = note
        e.category = category
        LTData.save(context)
        Haptics.success()
        dismiss()
    }

    /// 与新区间重叠的其它已结束记录（排除自身；取前后各 1 天窗口，计时中的记录不参与覆盖）
    private func overlappingEvents(from newStart: Date, to newEnd: Date) -> [TimeEvent] {
        // 零时长记录（开始=结束）覆盖不了任何东西：没有正区间可谈。
        // 不能把「包含这一瞬」的既有记录当被覆盖弹删除确认（用户只是把时分调成了同一刻）。
        guard newEnd > newStart else { return [] }
        let request = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        request.sortDescriptors = [NSSortDescriptor(key: "start", ascending: true)]
        request.predicate = NSPredicate(
            format: "end != nil AND start >= %@ AND start <= %@",
            LTData.addDays(newStart, -1) as NSDate,
            LTData.addDays(newEnd, 1) as NSDate
        )
        let all = (try? context.fetch(request)) ?? []
        let current = target.event
        return all.filter { o in
            if let current, o === current { return false }
            guard let os = o.start, let oe = o.end else { return false }
            return os < newEnd && oe > newStart
        }
    }

    /// 覆盖提示正文：逐条列出现有记录与覆盖后保留的区间
    private var overwriteMessage: String {
        let newStart = start
        let newEnd = max(end, start)
        let lines: [String] = pendingOverwrite.compactMap { o in
            guard let os = o.start, let oe = o.end else { return nil }
            let name = o.category?.name ?? "未分类"
            let label = o.note.isEmpty ? "「\(name)」" : "「\(name)／\(o.note)」"
            let range = "\(Fmt.clock(os))–\(Fmt.clock(oe))"
            let keep: String
            if os >= newStart && oe <= newEnd {
                keep = "将被删除"
            } else if os < newStart && oe <= newEnd {
                keep = "将保留 \(Fmt.clock(os))–\(Fmt.clock(newStart))"
            } else if os >= newStart && oe > newEnd {
                keep = "将保留 \(Fmt.clock(newEnd))–\(Fmt.clock(oe))"
            } else {
                keep = "将保留 \(Fmt.clock(os))–\(Fmt.clock(newStart)) 与 \(Fmt.clock(newEnd))–\(Fmt.clock(oe))"
            }
            return "\(label)\(range)：\(keep)"
        }
        let body = lines.isEmpty ? "新的时间与已有记录重叠。" : lines.joined(separator: "\n")
        return body + "\n\n确认后以本记录的时间为准。"
    }

    /// 确认覆盖：按本记录的新区间裁剪被覆盖的记录，再保存本记录
    private func applyOverwrite() {
        // 弹窗期间本记录可能已被云同步删除：先确认目标还在，避免只裁掉别的记录却丢本记录
        if let e = target.event, e.managedObjectContext == nil {
            pendingOverwrite = []
            dismiss()
            return
        }
        let newStart = start
        let newEnd = max(end, start)
        for o in pendingOverwrite { trim(o, start: newStart, end: newEnd) }
        pendingOverwrite = []
        persist(target.event, start: newStart, end: newEnd)
    }

    /// 裁剪口径以本记录为准
    private func trim(_ o: TimeEvent, start newStart: Date, end newEnd: Date) {
        guard !o.isDeleted, o.managedObjectContext != nil,
              let os = o.start, let oe = o.end else { return }
        if os >= newStart && oe <= newEnd {
            // 完全落在新区间内：先清系统日历映射（顺手记墓碑）再删，否则同步会把它导回来
            if let uuid = o.id?.uuidString { EventKitSync.shared.unmapEvent(uuid) }
            context.delete(o)
        } else if os < newStart && oe <= newEnd {
            o.end = newStart // 尾巴被覆盖：保留头段
        } else if os >= newStart && oe > newEnd {
            o.start = newEnd // 头被覆盖：保留尾段
        } else if os < newStart && oe > newEnd {
            // 新区间落在对方中间：头段留在原记录，尾段另建一条（新 UUID、同分类与备注）
            o.end = newStart
            let tail = TimeEvent(context: context)
            tail.id = UUID()
            tail.start = newEnd
            tail.end = oe
            tail.note = o.note
            tail.category = o.category
        }
    }

    // MARK: - 合并

    /// 点合并入口：先弹系统确认，确认后才改库
    private func requestMerge(_ other: TimeEvent?) {
        guard other != nil else { return }
        pendingMerge = other
        showMergeAlert = true
    }

    private var mergeMessage: String {
        guard let o = pendingMerge, let os = o.start, let oe = o.end else { return "" }
        let name = o.category?.name ?? "未分类"
        let label = o.note.isEmpty ? "「\(name)」" : "「\(name)／\(o.note)」"
        return "将把\(label)的 \(Fmt.clock(os))–\(Fmt.clock(oe)) 并入本记录，确认？"
    }

    /// 以本记录为准合并：保留本对象（id/分类/备注不变），时间取两条并集，相邻记录删除
    private func applyMerge() {
        // 两个对象都可能被云同步删除：本记录脱离 context 时写属性会被静默丢弃，
        // 而相邻记录已被 delete —— 会只剩「删掉了一条、本记录没变」的半截结果
        guard let current = target.event, current.managedObjectContext != nil,
              let o = pendingMerge, o.managedObjectContext != nil,
              let os = o.start, let oe = o.end else {
            pendingMerge = nil
            dismiss()
            return
        }
        let mergedStart = min(start, os)
        let mergedEnd = max(end, oe)
        current.start = mergedStart
        current.end = mergedEnd
        current.note = note
        current.category = category
        // 表单状态与写入后的记录保持一致
        start = mergedStart
        end = mergedEnd
        // 先清系统日历映射（顺手记墓碑）再删相邻记录：否则同步会把它当新事件导回来
        if let uuid = o.id?.uuidString { EventKitSync.shared.unmapEvent(uuid) }
        context.delete(o)
        LTData.save(context)
        pendingMerge = nil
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
