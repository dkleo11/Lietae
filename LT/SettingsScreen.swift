import CoreData
import SwiftUI

/// 版本号：设置页与软件介绍页共用
private enum AppInfo {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}

struct SettingsScreen: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("themeMode") private var themeMode = "system"
    /// 当前应用图标选择（与 AppIconScreen 共用同一个 key，根页入口行跟着显示）
    @AppStorage("appIconChoice") private var appIconChoice = ""

    @State private var eventCount = 0
    @State private var planCount = 0

    private var currentIconOption: AppIconOption {
        AppIconOption.all.first { $0.id == appIconChoice } ?? .default
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("外观", selection: $themeMode) {
                        Text("跟随系统").tag("system")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("外观")
                }

                // 分类列表收进二级页（CategoryManagementScreen），根页只留入口
                Section {
                    NavigationLink {
                        CategoryManagementScreen()
                    } label: {
                        // 行内不放装饰性图标（分组头已有图标）；文字统一主色，避免链接蓝与黑混排
                        Text("分类管理")
                            .foregroundStyle(.primary)
                    }
                } header: {
                    Text("分类")
                } footer: {
                    Text("管理时间记录的分类：名称、颜色图标、每日目标与归档")
                }

                Section {
                    NavigationLink {
                        NotificationSettingsScreen()
                    } label: {
                        Text("通知")
                            .foregroundStyle(.primary)
                    }
                } header: {
                    Text("通知")
                } footer: {
                    Text("日计划按时间段提醒；周 / 月计划在周期开头提醒；提醒事项按时间或早晚提醒")
                }

                // SystemSyncSection 自带 Section/header/footer，外层不要再包一层
                SystemSyncSection()

                Section {
                    Toggle("完成时轻点触感", isOn: $hapticsEnabled)
                        .onChange(of: hapticsEnabled) { _, on in
                            if on { Haptics.light() }
                        }
                } header: {
                    Text("反馈")
                }

                Section {
                    NavigationLink {
                        CloudSyncScreen()
                    } label: {
                        Text("iCloud数据同步")
                            .foregroundStyle(.primary)
                    }

                    NavigationLink {
                        DataManagementScreen()
                    } label: {
                        HStack(spacing: 8) {
                            Text("数据管理")
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text("\(eventCount) 条记录 · \(planCount) 项计划")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } header: {
                    Text("数据")
                }

                Section {
                    NavigationLink {
                        AppIconScreen()
                    } label: {
                        HStack(spacing: 12) {
                            Image(currentIconOption.previewImage)
                                .resizable()
                                .frame(width: 29, height: 29)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            Text("应用图标")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(currentIconOption.name)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("个性化")
                } footer: {
                    Text("选择应用在主屏幕上显示的图标。")
                }

                Section {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(AppInfo.version)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    NavigationLink {
                        AboutScreen()
                    } label: {
                        Text("软件介绍")
                            .foregroundStyle(.primary)
                    }
                } header: {
                    Text("关于")
                }
            }
            // iPad：收窄到可读宽度居中；iPhone 原样
            .readableContent(maxWidth: 640)
            .floatingTabCompensation(0, regular: 24)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                refreshCounts()
                // 图标入口行跟随系统实际状态（切换后回调可能不回来，不能只信缓存）
                appIconChoice = AppIconOption.normalize(UIApplication.shared.alternateIconName)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refreshCounts() }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .NSManagedObjectContextObjectsDidChange,
                object: context
            )) { _ in
                refreshCounts()
            }
        }
    }

    private func refreshCounts() {
        let eventReq = NSFetchRequest<NSFetchRequestResult>(entityName: "TimeEvent")
        eventCount = (try? context.count(for: eventReq)) ?? 0
        let planReq = NSFetchRequest<NSFetchRequestResult>(entityName: "PlanItem")
        planCount = (try? context.count(for: planReq)) ?? 0
    }
}

// MARK: - 分类管理（二级页）

/// 分类列表从设置根页收进来：根页只留一个入口，列表 / 新增分类都在这里
struct CategoryManagementScreen: View {
    @FetchRequest(sortDescriptors: [
        NSSortDescriptor(key: "order", ascending: true),
        NSSortDescriptor(key: "name", ascending: true),
    ])
    private var categories: FetchedResults<TimeCategory>

    /// 顶级分类（按 order 排）；子分类通过 sortedChildren 跟随父级显示
    private var topLevelCategories: [TimeCategory] {
        categories.filter { !$0.isSubcategory }
    }

    var body: some View {
        List {
            Section {
                ForEach(topLevelCategories) { top in
                    NavigationLink {
                        CategoryEditor(category: top)
                    } label: {
                        CategoryListRow(category: top)
                    }
                    ForEach(top.sortedChildren, id: \.objectID) { child in
                        NavigationLink {
                            CategoryEditor(category: child)
                        } label: {
                            CategoryListRow(category: child, isSubcategory: true)
                        }
                    }
                }

                NavigationLink {
                    CategoryEditor(category: nil)
                } label: {
                    Label("新增分类", systemImage: "plus.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            } footer: {
                Text("管理时间记录的分类：名称、颜色图标、每日目标与归档")
            }
        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("分类管理")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 分类编辑

/// 分类列表行：单独持有对象并用 @ObservedObject 观察，
/// 编辑保存后（仅属性变更、无增删）徽标与目标时长也能立即刷新
private struct CategoryListRow: View {
    @ObservedObject var category: TimeCategory
    var isSubcategory: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            if isSubcategory {
                // 子分类缩进：占位对齐父级文字，再画一条浅竖线示意层级
                Color.clear.frame(width: 22)
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.25))
                            .frame(width: 1)
                    }
            }
            Image(systemName: category.icon)
                .font(isSubcategory ? .caption : .subheadline)
                .foregroundStyle(category.tint)
                .frame(width: isSubcategory ? 22 : 26, height: isSubcategory ? 22 : 26)
                .background(Circle().fill(category.tint.opacity(0.14)))
            Text(category.name)
                .font(isSubcategory ? .footnote : .body)
            Spacer()
            if category.dailyTarget > 0 {
                Text(Fmt.duration(category.targetSeconds))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if category.isArchived {
                Text("已归档")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct CategoryEditor: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.dismiss) private var dismiss

    let category: TimeCategory?

    @State private var name = ""
    @State private var colorHex = "#0A84FF"
    @State private var icon = "circle"
    @State private var isArchived = false
    @State private var hasTarget = false
    @State private var targetHours = 0
    @State private var targetMinutes = 0
    @State private var confirmDelete = false
    @State private var newCategory: TimeCategory?
    @State private var saveFailed = false
    @State private var saveError = ""
    @State private var parentID: UUID?
    @FocusState private var nameFocused: Bool

    /// 顶级分类（可选父级）；编辑已有子分类时禁用选择
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(key: "order", ascending: true)],
        predicate: NSPredicate(format: "parent == nil")
    )
    private var topLevelCategories: FetchedResults<TimeCategory>

    /// 分钟档位；顶到 16 小时上限时只留 0
    private var minuteOptions: [Int] {
        targetHours >= 16 ? [0] : [0, 15, 30, 45]
    }

    private var targetSeconds: TimeInterval {
        TimeInterval(targetHours * 3600 + targetMinutes * 60)
    }

    private let isNew: Bool

    init(category: TimeCategory?) {
        self.category = category
        self.isNew = category == nil
        if let c = category {
            _name = State(initialValue: c.name)
            _colorHex = State(initialValue: c.colorHex)
            _icon = State(initialValue: c.icon)
            _isArchived = State(initialValue: c.isArchived)
            _parentID = State(initialValue: c.parent?.id)
            let secs = Int(max(0, c.dailyTarget))
            let h = secs / 3600
            let m = (secs % 3600) / 60
            _hasTarget = State(initialValue: secs > 0)
            _targetHours = State(initialValue: min(16, h))
            // 分钟对齐到 15 分钟档位，上限 16 小时
            _targetMinutes = State(initialValue: h >= 16 ? 0 : min(45, Int((Double(m) / 15).rounded()) * 15))
        }
    }

    var body: some View {
        Form {
            Section("名称") {
                TextField("分类名称", text: $name)
                    .focused($nameFocused)
            }

            // 父分类：仅两级。
            // 有子分类的分类锁死（挂到别的分类下会变三级，孙级在列表中消失）；
            // 其余（含子分类换父级、无孩子的顶级）都可以选。
            Section {
                let hasChildren = (category?.children?.count ?? 0) > 0
                if !hasChildren {
                    Picker("父分类", selection: $parentID) {
                        Text("无（顶级分类）").tag(UUID?.none)
                        // 不能把自己选成自己的父级
                        ForEach(topLevelCategories.filter { $0.id != category?.id }, id: \.id) { top in
                            Text(top.name).tag(top.id as UUID?)
                        }
                    }
                    .pickerStyle(.menu)
                } else {
                    HStack {
                        Text("父分类")
                        Spacer()
                        Text("无")
                            .foregroundStyle(.secondary)
                        Image(systemName: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            } footer: {
                Text((category?.children?.count ?? 0) > 0
                     ? "已有子分类的分类保持顶级，维持两级结构"
                     : "子分类会显示在父分类下方，名称显示为「父·子」")
            }

            // 外观：颜色与图标收进二级页，一级页只显示当前预览
            Section {
                NavigationLink {
                    CategoryAppearanceScreen(colorHex: $colorHex, icon: $icon)
                } label: {
                    HStack(spacing: 10) {
                        Text("外观")
                        Spacer()
                        Circle()
                            .fill(Color(hex: colorHex))
                            .frame(width: 16, height: 16)
                        Image(systemName: icon)
                            .font(.footnote)
                            .foregroundStyle(Color(hex: colorHex))
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color(hex: colorHex).opacity(0.14)))
                    }
                }
            } footer: {
                Text("颜色用于时间线与徽标，图标显示在分类列表和快速开始")
            }

            Section {
                Toggle("设定每日目标", isOn: $hasTarget)
                if hasTarget {
                    // iPad 上不要拉满宽：选择器收窄居中，和时长摘要对齐
                    Picker("小时", selection: $targetHours) {
                        ForEach(0...16, id: \.self) { h in
                            Text("\(h) 小时").tag(h)
                        }
                    }
                    .pickerStyle(.menu)
                    .readableContent(maxWidth: 500)
                    Picker("分钟", selection: $targetMinutes) {
                        ForEach(minuteOptions, id: \.self) { m in
                            Text("\(m) 分钟").tag(m)
                        }
                    }
                    .pickerStyle(.menu)
                    .readableContent(maxWidth: 500)
                    HStack {
                        Text("目标时长")
                        Spacer()
                        Text(Fmt.duration(targetSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .readableContent(maxWidth: 500)
                }
            } header: {
                Label("每日目标", systemImage: "target")
            } footer: {
                Text("开启后，时间线的今天页面会显示该分类的目标进度")
            }
            .onChange(of: targetHours) { _, hours in
                // 顶到 16 小时上限时分钟归零
                if hours >= 16 { targetMinutes = 0 }
            }

            Section {
                Toggle("归档（不再出现在快速开始）", isOn: $isArchived)
            }

            if let _ = newCategory ?? category, !isNew {
                Section {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("删除分类", systemImage: "trash")
                            .foregroundStyle(.red)
                    }
                    .confirmationDialog(
                        "删除后历史记录会保留并显示为「未分类」，确认删除？",
                        isPresented: $confirmDelete,
                        titleVisibility: .visible
                    ) {
                        Button("删除", role: .destructive) { deleteCategory() }
                        Button("取消", role: .cancel) {}
                    }
                }
            }
        }
        .navigationTitle(isNew ? "新分类" : "编辑分类")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("保存") { save() }
                    .fontWeight(.semibold)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .alert("保存失败", isPresented: $saveFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text(saveError)
        }
        .onAppear {
            if isNew { nameFocused = true }
        }
    }

    private func save() {
        // 中文输入法：先收起焦点提交组合文字再读值
        nameFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            commitSave()
        }
    }

    /// 真正落库；无论新建还是编辑，成功后都返回列表，让改动立刻可见
    private func commitSave() {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let target: TimeCategory
        if let existing = newCategory ?? category {
            target = existing
        } else {
            let c = TimeCategory(context: context)
            newCategory = c
            target = c
        }
        target.name = text
        target.colorHex = colorHex
        target.icon = icon
        target.isArchived = isArchived
        target.dailyTarget = hasTarget
            ? Int32(targetHours * 3600 + targetMinutes * 60)
            : 0
        // 父分类：仅两级。能否改父级要与 UI 的锁一致——自身没有子分类即可改
        // （含子分类换父级 / 升顶级。原来的 `!target.isSubcategory || isNew` 会把「编辑已存在
        // 子分类」时的父级选择整个跳过：UI 里选了新父级，保存时静默不生效）
        if (target.children?.count ?? 0) == 0 {
            if let pid = parentID, let parent = topLevelCategories.first(where: { $0.id == pid }) {
                target.parent = parent
            } else {
                target.parent = nil
            }
        }
        if target.id == nil { target.id = UUID() }

        do {
            try context.save()
        } catch {
            saveError = error.localizedDescription
            saveFailed = true
            return
        }
        Haptics.success()
        dismiss()
    }

    private func deleteCategory() {
        if let c = newCategory ?? category {
            context.delete(c)
            LTData.save(context)
            Haptics.success()
        }
        dismiss()
    }
}

// MARK: - 分类外观（二级页）

/// 颜色与图标共用编辑器传入的绑定，选中后即时更新一级页预览
struct CategoryAppearanceScreen: View {
    @Binding var colorHex: String
    @Binding var icon: String

    static let palette: [String] = [
        "#FF3B30", "#FF375F", "#FF9500", "#FFCC00",
        "#34C759", "#00C7BE", "#30B0C7", "#0A84FF",
        "#5856D6", "#BF5AF2", "#A2845E", "#8E8E93",
    ]

    static let icons: [String] = [
        "bed.double.fill", "briefcase.fill", "book.fill", "figure.run",
        "gamecontroller.fill", "fork.knife", "car.fill", "house.fill",
        "airplane", "cart.fill", "phone.fill", "laptopcomputer",
        "paintbrush.fill", "music.note", "camera.fill", "sportscourt.fill",
        "stethoscope", "pawprint.fill", "leaf.fill", "sun.max.fill",
        "moon.stars.fill", "cup.and.saucer.fill", "creditcard.fill", "figure.walk",
        "bubble.left.and.bubble.right.fill", "newspaper.fill", "graduationcap.fill", "flag.2.crossed",
    ]

    var body: some View {
        Form {
            Section("颜色") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(Self.palette, id: \.self) { hex in
                            let selected = hex == colorHex
                            Button {
                                colorHex = hex
                                Haptics.selection()
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 34, height: 34)
                                    .overlay(
                                        Circle().strokeBorder(
                                            selected ? Color.primary : Color.clear,
                                            lineWidth: 2.5
                                        )
                                        .padding(-4)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }

            Section("图标") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 12) {
                    ForEach(Self.icons, id: \.self) { sym in
                        let selected = sym == icon
                        Button {
                            icon = sym
                            Haptics.selection()
                        } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(selected ? Color(hex: colorHex).opacity(0.2) : Color(uiColor: .secondarySystemGroupedBackground))
                                Image(systemName: sym)
                                    .font(.title3)
                                    .foregroundStyle(selected ? Color(hex: colorHex) : .primary)
                            }
                            .frame(height: 40)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 数据管理（二级页）

struct DataManagementScreen: View {
    @Environment(\.managedObjectContext) private var context
    @Environment(\.scenePhase) private var scenePhase

    /// 内置九类名称 → 每日目标（秒）；按名称匹配现有分类
    private static let defaultTargets: [(name: String, seconds: Int32)] = [
        ("睡眠", 8 * 3600),
        ("工作", 8 * 3600),
        ("学习", 2 * 3600),
        ("运动", 1 * 3600),
        ("娱乐", 90 * 60),
        ("餐饮", 1 * 3600),
        ("通勤", 1 * 3600),
        ("家务", 30 * 60),
        ("其他", 0),
    ]

    @State private var eventCount = 0
    @State private var planCount = 0
    @State private var defaultTargetCount = 0

    @State private var confirmClearEvents = false
    @State private var confirmClearPlans = false
    @State private var confirmResetTargets = false

    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        List {
            Section {
                Button {
                    if eventCount == 0 {
                        showToast("暂无时间记录")
                    } else {
                        confirmClearEvents = true
                    }
                } label: {
                    HStack {
                        Text("清空所有时间记录")
                            .foregroundStyle(.red)
                        Spacer()
                        Text("\(eventCount) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .confirmationDialog(
                    "将删除全部 \(eventCount) 条时间记录，分类与目标保留。此操作无法撤销。",
                    isPresented: $confirmClearEvents,
                    titleVisibility: .visible
                ) {
                    Button("清空", role: .destructive) { clearEvents() }
                    Button("取消", role: .cancel) {}
                }

                Button {
                    if planCount == 0 {
                        showToast("暂无计划")
                    } else {
                        confirmClearPlans = true
                    }
                } label: {
                    HStack {
                        Text("清空所有计划")
                            .foregroundStyle(.red)
                        Spacer()
                        Text("\(planCount) 项")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .confirmationDialog(
                    "将删除全部 \(planCount) 项计划，计划要点、时段安排、完成状态都会被删。此操作无法撤销。",
                    isPresented: $confirmClearPlans,
                    titleVisibility: .visible
                ) {
                    Button("清空", role: .destructive) { clearPlans() }
                    Button("取消", role: .cancel) {}
                }

                Button {
                    if defaultTargetCount == 0 {
                        showToast("未找到内置分类，目标未改动")
                    } else {
                        confirmResetTargets = true
                    }
                } label: {
                    HStack {
                        Text("恢复默认每日目标")
                            .foregroundStyle(.red)
                        Spacer()
                        Text("\(defaultTargetCount) 类")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .confirmationDialog(
                    "恢复默认每日目标？",
                    isPresented: $confirmResetTargets,
                    titleVisibility: .visible
                ) {
                    Button("覆盖目标", role: .destructive) { restoreDefaultTargets() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("会用默认时长覆盖 \(defaultTargetCount) 个内置分类：睡眠 8 小时、工作 8 小时、学习 2 小时、运动 1 小时、娱乐 1 小时 30 分钟、餐饮 1 小时、通勤 1 小时、家务 30 分钟、其他不设目标。自定义数值会被覆盖，此操作无法撤销。")
                }
            } header: {
                Label("数据", systemImage: "internaldrive")
            } footer: {
                Text("清空后立即更新本机数据库，删除的内容无法找回")
            }

            ExcelImportControls()

            DataTransferControls()
        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("数据管理")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshCounts() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshCounts() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange,
            object: context
        )) { _ in
            refreshCounts()
        }
        .overlay(alignment: .bottom) {
            if let toastText {
                Text(toastText)
                    .font(.footnote)
                    .foregroundStyle(.green)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(.regularMaterial))
                    .padding(.bottom, 14)
                    .transition(.opacity)
            }
        }
    }

    private func refreshCounts() {
        let eventReq = NSFetchRequest<NSFetchRequestResult>(entityName: "TimeEvent")
        eventCount = (try? context.count(for: eventReq)) ?? 0
        let planReq = NSFetchRequest<NSFetchRequestResult>(entityName: "PlanItem")
        planCount = (try? context.count(for: planReq)) ?? 0
        let names = Set(Self.defaultTargets.map(\.name))
        defaultTargetCount = LTData.fetchCategories(in: context)
            .filter { names.contains($0.name) }
            .count
    }

    private func clearEvents() {
        // 走 context 删除而非 NSBatchDeleteRequest（批量直删绕过 context：不触发
        // DidSave/ObjectsDidChange，云同步记不了删除墓碑、也不会安排推送，云端一拉全量复活）
        let fetched = (try? context.fetch(NSFetchRequest<TimeEvent>(entityName: "TimeEvent"))) ?? []
        for e in fetched { context.delete(e) }
        try? context.save()
        // 记录全清后事件映射全部失效，留着下次同步会误判「已导出过」
        EventKitSync.shared.clearEventMappings()
        // 系统日历「Lietae」里 App 导出的旧事件也一并清掉，否则留下孤儿事件
        Task { _ = await EventKitSync.shared.purgeAppCalendarEvents() }
        refreshCounts()
        Haptics.success()
        showToast("已清空全部时间记录")
    }

    private func clearPlans() {
        // 同 clearEvents：context 删除循环（墓碑 + 推送调度），批量直删会让云端复活
        let fetched = (try? context.fetch(NSFetchRequest<PlanItem>(entityName: "PlanItem"))) ?? []
        for p in fetched { context.delete(p) }
        try? context.save()
        refreshCounts()
        Haptics.success()
        showToast("已清空全部计划")
    }

    private func restoreDefaultTargets() {
        let names = Set(Self.defaultTargets.map(\.name))
        var applied = 0
        for c in LTData.fetchCategories(in: context) {
            guard names.contains(c.name) else { continue }
            if let preset = Self.defaultTargets.first(where: { $0.name == c.name }) {
                c.dailyTarget = preset.seconds
                applied += 1
            }
        }
        LTData.save(context)
        refreshCounts()
        Haptics.success()
        showToast(applied > 0 ? "已恢复 \(applied) 个分类的默认目标" : "没有找到内置分类")
    }

    /// 连续操作时自增令牌，前一条的延时不会把后一条提前清掉
    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { toastText = text }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { toastText = nil }
        }
    }
}

// MARK: - 软件介绍（二级页）

struct AboutScreen: View {
    var body: some View {
        List {
            Section {
                aboutRow("年", "calendar", "年计划表按 Q1–Q4 × 12 个月铺开全年安排")
                aboutRow("月", "calendar.circle", "月历 + 月计划 + 本月总结")
                aboutRow("周", "calendar.badge.clock", "周表 + 本周总结")
                aboutRow("日", "calendar.day.timeline.left", "计划要点 + 每小时时间轴 + 每日总结")
            } header: {
                Label("计划层级", systemImage: "square.stack.3d.up")
            }

            Section {
                HStack {
                    Spacer()
                    Text("Lietae · 版本 \(AppInfo.version)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("软件介绍")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func aboutRow(_ title: String, _ icon: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 应用图标（二级页，预留将来更换图标）

/// 可选图标清单：新增备选图标时，
/// 1. 把 PNG 放进 Assets.xcassets 的独立 imageset（用于预览）+ bundle 根（用于切换）；
/// 2. 在 project.yml 的 info.properties 里声明 CFBundleIcons.CFBundleAlternateIcons；
/// 3. 在这里追加一个 AppIconOption，设置页即可选用。
struct AppIconOption: Identifiable {
    let id: String          // setAlternateIconName 用；nil 表示恢复默认
    let name: String        // 显示名
    let previewImage: String // 资产目录里的预览图名

    static let `default` = AppIconOption(id: "", name: "玻璃", previewImage: "AppIconPreview")
    static let minimal = AppIconOption(id: "IconMinimal", name: "极简", previewImage: "AppIconMinimalPreview")
    static let color = AppIconOption(id: "IconColor", name: "玻璃2", previewImage: "AppIconColorPreview")
    static let lines = AppIconOption(id: "IconLines", name: "线条", previewImage: "AppIconLinesPreview")

    /// 备选图标清单；新增项见上方说明三步。
    static let all: [AppIconOption] = [.default, .minimal, .color, .lines]

    /// 系统图标名归一化：已下架的备选名（如旧版 IconGlass）按默认（空串）处理。
    /// iOS 对未声明的 preferredIconName 本就渲染主图标，UI 口径保持一致。
    static func normalize(_ raw: String?) -> String {
        let current = raw ?? ""
        return all.contains { $0.id == current } ? current : ""
    }
}

struct AppIconScreen: View {
    /// 当前选中的图标（空字符串 = 默认）。真值是 UIApplication.shared.alternateIconName，
    /// 这里只是缓存给根页入口行显示用，进入页面时校准。
    @AppStorage("appIconChoice") private var appIconChoice = ""
    @State private var errorMessage: String?
    /// 进行中的切换任务（换目标时先取消旧任务）
    @State private var iconTask: Task<Void, Never>?
    /// 正在更换到的目标（驱动「更换中」的转圈与 footer 文案；对勾只跟真值走）
    @State private var switchingTo: String?

    var body: some View {
        List {
            Section {
                ForEach(AppIconOption.all) { option in
                    iconRow(option)
                }
            } footer: {
                Text(switchingTo == nil
                     ? "更多图标将在后续版本陆续添加。"
                     : "正在更换应用图标，完成后自动生效。")
            }
        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("应用图标")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { syncFromSystem() }
        .alert("无法更换图标", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func iconRow(_ option: AppIconOption) -> some View {
        Button {
            guard appIconChoice != option.id else { return }
            // Metrodo 同款：点选即时切换（真机上系统还会弹「已更换图标」框）
            apply(option)
        } label: {
            HStack(spacing: 12) {
                Image(option.previewImage)
                    .resizable()
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(
                        // 选中态：accent 描边
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(
                                appIconChoice == option.id ? Color.accentColor : .clear,
                                lineWidth: 3
                            )
                    )
                Text(option.name)
                    .foregroundStyle(.primary)
                Spacer()
                if switchingTo == option.id {
                    ProgressView()
                } else if appIconChoice == option.id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 以系统实际状态为准校准缓存。setAlternateIconName 的完成回调在部分系统版本上
    /// 不会回来（模拟器：lsd 生成「已更换图标」框失败后把回调扣住），不能靠它更新界面。
    private func syncFromSystem() {
        let current = AppIconOption.normalize(UIApplication.shared.alternateIconName)
        if appIconChoice != current { appIconChoice = current }
    }

    /// 真正切换：启动带退避的后台任务，界面状态完全由系统真值驱动。
    /// - 真机：第一次请求即成功（约 1 秒），系统随后自己弹「已更换图标」框。
    /// - iOS 26 模拟器：lsd 的弹窗 token 用过一次会长时间卡死，期间请求被系统
    ///   拒绝（EAGAIN）——退避重试等待窗口恢复，期间目标行显示转圈。
    /// 成败一律以 UIApplication.shared.alternateIconName 为准，不用完成回调
    /// （回调可能带弹窗链路的假错误，也可能根本不回来，两种都实测过）。
    private func apply(_ option: AppIconOption) {
        iconTask?.cancel()
        iconTask = Task { @MainActor in
            await switchIcon(to: option)
        }
    }

    private func switchIcon(to option: AppIconOption) async {
        switchingTo = option.id
        let iconName: String? = option.id.isEmpty ? nil : option.id
        // 退避间隔：立即一次，随后 15s / 40s（约 1 分钟内出结果）。
        // 不用 beginBackgroundTask：挂起时无法收尾的系统任务会被 iOS 终止 App。
        let waits: [UInt64] = [0, 15, 40]
        for (index, seconds) in waits.enumerated() {
            if seconds > 0 {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            }
            if Task.isCancelled { return }
            UIApplication.shared.setAlternateIconName(iconName) { _ in }
            // 请求往返极快，稍等片刻再查真值
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            if AppIconOption.normalize(UIApplication.shared.alternateIconName) == option.id {
                if !Task.isCancelled { switchingTo = nil }
                syncFromSystem()
                return
            }
            if index == waits.count - 1 {
                // 全部退避点用尽仍未换上：恢复原选中态并提示
                if !Task.isCancelled { switchingTo = nil }
                syncFromSystem()
                if appIconChoice != option.id {
                    errorMessage = "图标未能更换，请稍后重试。"
                }
            }
        }
    }
}
