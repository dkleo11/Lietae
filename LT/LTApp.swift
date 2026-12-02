import SwiftUI
import CoreData

@main
struct LTApp: App {
    let persistence = PersistenceController.shared

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(\.managedObjectContext, persistence.container.viewContext)
                .modifier(AppearanceModifier())
                // 系统同步接线：注册 EKEventStoreChanged 监听；真正是否同步由 autoSync 开关决定
                .modifier(SystemSyncLifecycle(context: persistence.container.viewContext))
        }
    }
}

/// 系统同步的生命周期接线：App 启动时 attach（注册变更监听），
/// 前后台切换时通知同步层（回前台补一次）。是否真的跑同步由 `EventKitSync.autoSync` 控制。
struct SystemSyncLifecycle: ViewModifier {
    let context: NSManagedObjectContext
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onAppear { EventKitSync.shared.attach(context: context) }
            .onChange(of: phase) { _, newPhase in
                EventKitSync.shared.noteScenePhase(newPhase)
                if newPhase == .active {
                    EventKitSync.shared.refreshAccess()
                    Task { await EventKitSync.shared.catchUpOnActive() }
                }
            }
    }
}

/// 外观三档：跟随系统 / 浅色 / 深色。设置页写入 @AppStorage("themeMode")，这里消费
struct AppearanceModifier: ViewModifier {
    @AppStorage("themeMode") private var themeMode = "system"

    func body(content: Content) -> some View {
        // themeMode 用 @AppStorage，值一变本 modifier 自动重算并重绘
        content.preferredColorScheme(colorScheme)
    }

    private var colorScheme: ColorScheme? {
        switch themeMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}

enum AppTab: Int, Hashable, CaseIterable {
    case timeline = 0
    case plan = 1
    case stats = 2
    case todo = 3
    case settings = 4

    var title: String {
        switch self {
        case .timeline: return "时间线"
        case .plan: return "计划"
        case .stats: return "统计"
        case .todo: return "待办"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .timeline: return "clock.fill"
        case .plan: return "calendar"
        case .stats: return "chart.pie.fill"
        case .todo: return "checklist"
        case .settings: return "gearshape.fill"
        }
    }
}

struct RootTabView: View {
    @AppStorage("lastTab") private var lastTab = AppTab.timeline.rawValue
    @State private var selection = AppTab.timeline.rawValue
    @Environment(\.horizontalSizeClass) private var hSize

    private var current: AppTab { AppTab(rawValue: selection) ?? .timeline }

    var body: some View {
        // iPad / 加大宽度：侧栏；紧凑宽度（iPhone 竖屏）：底部 TabView
        if hSize == .regular {
            sidebarLayout
        } else {
            tabLayout
        }
    }

    // MARK: - iPhone 布局

    private var tabLayout: some View {
        TabView(selection: $selection) {
            TimelineScreen()
                .tabItem { Label("时间线", systemImage: "clock.fill") }
                .tag(AppTab.timeline.rawValue)
            PlanScreen()
                .tabItem { Label("计划", systemImage: "calendar") }
                .tag(AppTab.plan.rawValue)
            StatsScreen()
                .tabItem { Label("统计", systemImage: "chart.pie.fill") }
                .tag(AppTab.stats.rawValue)
            TodoScreen()
                .tabItem { Label("待办", systemImage: "checklist") }
                .tag(AppTab.todo.rawValue)
            SettingsScreen()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(AppTab.settings.rawValue)
        }
        .onAppear { selection = lastTab }
        .onChange(of: selection) { _, new in
            lastTab = new
        }
    }

    // MARK: - iPad 布局

    private var sidebarLayout: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: sidebarBinding) {
                ForEach(AppTab.allCases, id: \.self) { tab in
                    Label(tab.title, systemImage: tab.icon)
                        .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .navigationTitle("Lietae")
            .navigationBarTitleDisplayMode(.inline)
        } detail: {
            // 只挂当前屏：非当前屏连 toolbar 一起撤掉，避免五个屏的工具栏按钮堆在右上角。
            // 导航状态由 selection 记住，切回时重建即可（各页数据都在 Core Data 里）。
            Group {
                switch current {
                case .timeline: TimelineScreen()
                case .plan: PlanScreen()
                case .stats: StatsScreen()
                case .todo: TodoScreen()
                case .settings: SettingsScreen()
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { selection = lastTab }
        .onChange(of: selection) { _, new in
            lastTab = new
        }
    }

    private var sidebarBinding: Binding<AppTab?> {
        Binding(
            get: { AppTab(rawValue: selection) },
            set: { if let v = $0 { selection = v.rawValue } }
        )
    }
}

extension View {
    /// ZStack 里按需显示但保持视图存活，避免切走再切回丢导航状态
    @ViewBuilder
    func visible(_ on: Bool) -> some View {
        opacity(on ? 1 : 0)
            .allowsHitTesting(on)
            .accessibilityHidden(!on)
    }
}