import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import UserNotifications

/// 通知设置（二级页）：所有提醒时间的选择都在这里，根设置页只留一个入口
struct NotificationSettingsScreen: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage(NotifyKey.dailyPlansOn) private var dailyPlansOn = true
    @AppStorage(NotifyKey.weekPlanOn) private var weekPlanOn = true
    @AppStorage(NotifyKey.weekPlanWeekday) private var weekPlanWeekday = NotifyDefaults.weekPlanWeekday
    @AppStorage(NotifyKey.monthPlanOn) private var monthPlanOn = true
    @AppStorage(NotifyKey.monthPlanDay) private var monthPlanDay = NotifyDefaults.monthPlanDay
    @AppStorage(NotifyKey.todosOn) private var todosOn = true

    @State private var authStatus: UNAuthorizationStatus = .notDetermined

    var body: some View {
        List {
            authSection

            Section {
                Toggle("日计划提醒", isOn: $dailyPlansOn)
                if dailyPlansOn {
                    DatePicker(
                        "没排时间时提醒我",
                        selection: minuteBinding(NotifyKey.untimedPlanMinutes, NotifyDefaults.untimedPlanMinutes),
                        displayedComponents: .hourAndMinute
                    )
                }
            } header: {
                Label("日计划", systemImage: "calendar.day.timeline.left")
            } footer: {
                Text("排进时间轴的日计划，会在对应时段开始时提醒；若无时间安排，则按设定的时间汇总提醒")
            }

            Section {
                Toggle("周计划提醒", isOn: $weekPlanOn)
                if weekPlanOn {
                    Picker("提醒日", selection: $weekPlanWeekday) {
                        ForEach(1...7, id: \.self) { w in
                            Text(Self.weekdayName(w)).tag(w)
                        }
                    }
                    DatePicker(
                        "提醒时间",
                        selection: minuteBinding(NotifyKey.weekPlanMinutes, NotifyDefaults.weekPlanMinutes),
                        displayedComponents: .hourAndMinute
                    )
                }
            } header: {
                Label("周计划", systemImage: "calendar.badge.clock")
            } footer: {
                Text("周计划通知点击后将跳转周计划界面")
            }

            Section {
                Toggle("月计划提醒", isOn: $monthPlanOn)
                if monthPlanOn {
                    Picker("提醒日", selection: $monthPlanDay) {
                        ForEach(1...31, id: \.self) { d in
                            Text("\(d) 日").tag(d)
                        }
                    }
                    DatePicker(
                        "提醒时间",
                        selection: minuteBinding(NotifyKey.monthPlanMinutes, NotifyDefaults.monthPlanMinutes),
                        displayedComponents: .hourAndMinute
                    )
                }
            } header: {
                Label("月计划", systemImage: "calendar.circle")
            } footer: {
                Text("每月按选定的日期提醒；选 29–31 日时，小月自动按当月最后一天提醒")
            }

            Section {
                Toggle("提醒事项通知", isOn: $todosOn)
                if todosOn {
                    DatePicker(
                        "早间提醒",
                        selection: minuteBinding(NotifyKey.todoMorningMinutes, NotifyDefaults.todoMorningMinutes),
                        displayedComponents: .hourAndMinute
                    )
                    DatePicker(
                        "傍晚提醒",
                        selection: minuteBinding(NotifyKey.todoEveningMinutes, NotifyDefaults.todoEveningMinutes),
                        displayedComponents: .hourAndMinute
                    )
                }
            } header: {
                Label("提醒事项", systemImage: "checklist")
            } footer: {
                Text("有具体时间的待办按时通知；若无固定时间，按上面两个时间提醒")
            }

        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        #if os(iOS)
        .background(Color(uiColor: .systemGroupedBackground))
        #else
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
        .navigationTitle("通知")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { refreshAuthStatus() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshAuthStatus() }
        }
        .onChange(of: dailyPlansOn) { _, _ in NotificationService.shared.prefsChanged() }
        .onChange(of: weekPlanOn) { _, _ in NotificationService.shared.prefsChanged() }
        .onChange(of: weekPlanWeekday) { _, _ in NotificationService.shared.prefsChanged() }
        .onChange(of: monthPlanOn) { _, _ in NotificationService.shared.prefsChanged() }
        .onChange(of: monthPlanDay) { _, _ in NotificationService.shared.prefsChanged() }
        .onChange(of: todosOn) { _, _ in NotificationService.shared.prefsChanged() }
    }

    /// Foundation weekday：1=周日 … 7=周六
    private static func weekdayName(_ weekday: Int) -> String {
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        return names[min(6, max(0, weekday - 1))]
    }

    // MARK: - 系统授权

    @ViewBuilder
    private var authSection: some View {
        if authStatus == .denied {
            Section {
                Button {
                    openSystemSettings()
                } label: {
                    HStack {
                        Label("系统通知未开启", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Spacer()
                        Text("去开启")
                            .foregroundStyle(Color.accentColor)
                    }
                }
            } footer: {
                Text("需在系统设置中允许 Lietae 发送通知，提醒才能送达")
            }
        } else if authStatus == .notDetermined {
            Section {
                Button("开启系统通知") {
                    requestAuth()
                }
            } footer: {
                Text("允许后，计划与提醒事项将按以下设置通知")
            }
        }
    }

    private func openSystemSettings() {
        #if os(macOS)
        // 通知设置深链；个别系统版本不认，退化到系统设置首页
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension"),
           NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: "x-apple.systempreferences:") {
            NSWorkspace.shared.open(fallback)
        }
        #else
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #endif
    }

    private func requestAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async { refreshAuthStatus() }
        }
    }

    private func refreshAuthStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async { authStatus = settings.authorizationStatus }
        }
    }

    // MARK: - 时间选择

    /// 时间存成「距 0 点的分钟数」而不是 Date：设置里只关心时:分，存 Date 会被日期部分干扰
    private func minuteBinding(_ key: String, _ fallback: Int) -> Binding<Date> {
        Binding(
            get: {
                let m = NotifyPrefs.minutes(key, default: fallback)
                let cal = Calendar.current
                return cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: { newValue in
                let c = Calendar.current.dateComponents([.hour, .minute], from: newValue)
                let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                UserDefaults.standard.set(min(m, 1439), forKey: key)
                NotificationService.shared.prefsChanged()
            }
        )
    }
}
