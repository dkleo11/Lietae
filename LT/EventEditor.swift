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
                    TextField("这一段在做什么（可不填）", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                }

                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Label("删除这条记录", systemImage: "trash")
                        }
                        .confirmationDialog(
                            "删除后无法恢复，确定删除？",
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
            context.delete(e)
            LTData.save(context)
            Haptics.success()
        }
        dismiss()
    }
}
