import SwiftUI
import CoreData
import UIKit
import UserNotifications

@main
struct LTApp: App {
    let persistence = PersistenceController.shared
    @UIApplicationDelegateAdaptor(LTAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(\.managedObjectContext, persistence.container.viewContext)
                .modifier(AppearanceModifier())
                // 系统同步接线：注册 EKEventStoreChanged 监听；真正是否同步由 autoSync 开关决定
                .modifier(SystemSyncLifecycle(context: persistence.container.viewContext))
                // iCloud Drive 数据同步接线：启动 / 前后台 / 30 秒轮询（是否启用由云同步开关决定）
                .modifier(CloudSyncLifecycle(context: persistence.container.viewContext))
                // 更新检查接线：启动 / 回前台时自动检查，发现新版本弹一次提示
                .modifier(UpdateCheckLifecycle())
        }
    }
}

/// 通知接线：系统通知代理（点击通知 → 跳转）+ 启动时把本地通知排程接管过来
final class LTAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        stabilizeLegacyTabBarAppearance()
        UNUserNotificationCenter.current().delegate = self
        NotificationService.shared.start(context: PersistenceController.shared.container.viewContext)
        return true
    }

    /// iOS 26 以下的 tab bar 用 scrollEdgeAppearance（透明背景）渲染「内容停在顶部」的状态。
    /// 时间线页外层是横向分页 ScrollView，纵向偏移恒在顶部 → tab bar 时常透明、页面背景直接透到底栏；
    /// 其他页用 List（纵向滚动）滚动后自然切回模糊背景，所以问题只在时间线页明显。
    /// 修法：把 scrollEdgeAppearance 与 standardAppearance 统一成系统默认模糊背景，任何滚动状态都不透明。
    /// iOS 26 的浮动液态玻璃 tab bar 由系统管理，不在此列，保持原样。
    private func stabilizeLegacyTabBarAppearance() {
        if #unavailable(iOS 26.0) {
            let appearance = UITabBarAppearance()
            appearance.configureWithDefaultBackground()
            let bar = UITabBar.appearance()
            bar.standardAppearance = appearance
            bar.scrollEdgeAppearance = appearance
        }
    }

    /// App 在前台时不弹横幅：正在看 App 的人不需要系统再打断一次
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([])
    }

    /// 点击通知：切到对应标签页 / 推入对应计划页
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        LTRouter.shared.handle(userInfo: response.notification.request.content.userInfo)
        completionHandler()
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
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.managedObjectContext) private var context
    /// 通知点击 → 切换标签页（消费后清空请求）
    @ObservedObject private var router = LTRouter.shared

    private var current: AppTab { AppTab(rawValue: selection) ?? .timeline }

    var body: some View {
        Group {
            // iPad / 加大宽度：侧栏；紧凑宽度（iPhone 竖屏）：底部 TabView
            if hSize == .regular {
                sidebarLayout
            } else {
                tabLayout
            }
        }
        .onAppear {
            // 冷启动点通知进来时，优先落到通知要求的标签页；否则回到上次所在页
            if let pending = router.tabRequest {
                selection = pending.rawValue
                router.tabRequest = nil
            } else {
                selection = lastTab
            }
            NotificationService.shared.start(context: context)
        }
        .onChange(of: selection) { _, new in
            lastTab = new
        }
        .onChange(of: router.tabRequest) { _, new in
            guard let tab = new else { return }
            withAnimation { selection = tab.rawValue }
            router.tabRequest = nil
        }
        .onChange(of: scenePhase) { _, phase in
            // 回前台补一次排程：日历日切换、系统通知设置变化后都能跟上
            if phase == .active { NotificationService.shared.prefsChanged() }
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
    }

    private var sidebarBinding: Binding<AppTab?> {
        Binding(
            get: { AppTab(rawValue: selection) },
            set: { if let v = $0 { selection = v.rawValue } }
        )
    }
}
