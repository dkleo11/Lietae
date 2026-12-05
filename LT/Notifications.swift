import CoreData
import Foundation
import SwiftUI
import UserNotifications

// MARK: - 通知偏好

enum NotifyKey {
    static let dailyPlansOn = "notify.dailyPlansOn"
    static let untimedPlanMinutes = "notify.untimedPlanMinutes"
    static let weekPlanOn = "notify.weekPlanOn"
    static let weekPlanMinutes = "notify.weekPlanMinutes"
    /// 每周几提醒（Foundation weekday 口径：1=周日 … 7=周六）
    static let weekPlanWeekday = "notify.weekPlanWeekday"
    static let monthPlanOn = "notify.monthPlanOn"
    static let monthPlanMinutes = "notify.monthPlanMinutes"
    /// 每月几号提醒（1…31，小月自动落到当月最后一天）
    static let monthPlanDay = "notify.monthPlanDay"
    static let todosOn = "notify.todosOn"
    static let todoMorningMinutes = "notify.todoMorningMinutes"
    static let todoEveningMinutes = "notify.todoEveningMinutes"
    /// 首次启动请求系统通知授权的一次性标志
    static let authRequested = "notify.authRequested"
}

enum NotifyDefaults {
    /// 没排时间的日计划：汇总提醒时间（默认 09:00）
    static let untimedPlanMinutes = 9 * 60
    /// 周计划：每周一提醒（默认 09:00）
    static let weekPlanMinutes = 9 * 60
    static let weekPlanWeekday = 2
    /// 月计划：每月 1 号提醒（默认 09:00）
    static let monthPlanMinutes = 9 * 60
    static let monthPlanDay = 1
    /// 没写时间的提醒事项：早上 / 傍晚（默认 09:00 / 18:00）
    static let todoMorningMinutes = 9 * 60
    static let todoEveningMinutes = 18 * 60
}

enum NotifyPrefs {
    static func bool(_ key: String, default def: Bool = true) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? def
    }

    static func int(_ key: String, default def: Int) -> Int {
        (UserDefaults.standard.object(forKey: key) as? Int) ?? def
    }

    /// 一天内的时间存成「距 0 点的分钟数」，跨时区/跨天都稳定
    static func minutes(_ key: String, default def: Int) -> Int {
        guard let n = UserDefaults.standard.object(forKey: key) as? Int else { return def }
        return min(1439, max(0, n))
    }
}

// MARK: - 通知点击后的跳转

/// 计划页的深链目标：日页 / 周页 / 月页（年计划不发送通知）
struct PlanDeepLink: Hashable, Identifiable {
    enum Kind: Hashable { case day, week, month }
    let id = UUID()
    let kind: Kind
    let date: Date
}

/// 通知点击 → 切标签页 / 推页面。RootTabView 与 PlanScreen 各自消费后清空请求。
final class LTRouter: ObservableObject {
    static let shared = LTRouter()

    @Published var tabRequest: AppTab?
    @Published var planLink: PlanDeepLink?

    private init() {}

    func handle(userInfo: [AnyHashable: Any]) {
        guard let target = userInfo["target"] as? String else { return }
        switch target {
        case "todo":
            tabRequest = .todo
        case "week-plan":
            planLink = PlanDeepLink(kind: .week, date: LTData.monday(of: Date()))
            tabRequest = .plan
        case "month-plan":
            planLink = PlanDeepLink(kind: .month, date: LTData.monthStart(of: Date()))
            tabRequest = .plan
        case "plan-day":
            let day: Date
            if let t = userInfo["day"] as? Double {
                day = LTData.startOfDay(Date(timeIntervalSince1970: t))
            } else {
                day = LTData.startOfDay(Date())
            }
            planLink = PlanDeepLink(kind: .day, date: day)
            tabRequest = .plan
        default:
            break
        }
    }
}

// MARK: - 本地通知排程

/// 通知层级（产品口径）：
/// 1. 日计划：排了小时的，在该时段开始时提醒；没排时间的，在设置里选定的时间汇总成一条；
/// 2. 周计划 / 月计划：每周一 / 每月 1 号提醒一句（不推正文，点开跳到对应的周 / 月页面）；
/// 3. 年计划：不发通知；
/// 4. 提醒事项：有具体时间的到点提醒；没写时间的，每天「早上 / 傍晚」两个时间汇总成一条。
final class NotificationService {
    static let shared = NotificationService()

    private let center = UNUserNotificationCenter.current()
    private let prefix = "lt."
    /// iOS 每款 App 最多保留 64 条待发本地通知，留 4 条余量
    private let maxPending = 60
    private var context: NSManagedObjectContext?
    private var observing = false
    private var rebuildWork: DispatchWorkItem?

    private init() {}

    /// App 启动时接管：请求授权、监听数据变化、首次排程（可重复调用）
    func start(context: NSManagedObjectContext) {
        self.context = context
        requestAuthorizationIfNeeded()
        if !observing {
            observing = true
            NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextObjectsDidChange,
                object: context,
                queue: .main
            ) { [weak self] _ in
                // 计划 / 待办的增删改（含勾选、改时间、改周期）都要重排：
                // 已完成的计划不该再提醒、新写的时间点要补进来
                self?.refreshSoon()
            }
        }
        refreshSoon(delay: 0.1)
    }

    /// 设置页改动 / 前后台切换后重建排程（内部防抖）
    func prefsChanged() {
        refreshSoon()
    }

    private func refreshSoon(delay: Double = 0.6) {
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.rebuild() }
        rebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func requestAuthorizationIfNeeded() {
        // 只在首次启动弹一次系统授权；之后由系统设置管理。
        // 用户拒绝也不会崩：add 会失败并打日志，设置页会提示去系统设置开启。
        guard !UserDefaults.standard.bool(forKey: NotifyKey.authRequested) else { return }
        UserDefaults.standard.set(true, forKey: NotifyKey.authRequested)
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                NSLog("LT 通知授权失败：\(error.localizedDescription)")
            } else {
                NSLog("LT 通知授权：\(granted ? "已允许" : "被拒绝")")
            }
        }
    }

    // MARK: - 重排全部待发通知

    private func rebuild() {
        guard let context else { return }
        let now = Date()
        let today = LTData.startOfDay(now)
        let cal = Calendar.current
        var candidates: [Candidate] = []

        // —— 1. 日计划
        if NotifyPrefs.bool(NotifyKey.dailyPlansOn) {
            let req = NSFetchRequest<PlanItem>(entityName: "PlanItem")
            req.predicate = NSPredicate(format: "date >= %@ AND isDone == NO", today as NSDate)
            let plans = (try? context.fetch(req)) ?? []
            let untimedMinutes = NotifyPrefs.minutes(
                NotifyKey.untimedPlanMinutes, default: NotifyDefaults.untimedPlanMinutes
            )

            // 排了时间的：同一分钟合并成一条通知（分钟级；旧数据只有整点，按 startMinuteResolved 兜底）
            var timedSlots: [String: (day: Date, minute: Int, fire: Date, texts: [String])] = [:]
            // 没排时间的：按天收集，到设定时间发一条汇总
            var untimedDays: [Date: [String]] = [:]

            for p in plans {
                guard let date = p.date else { continue }
                let day = LTData.startOfDay(date)
                let startMinute = p.startMinuteResolved          // -1 = 未排时段
                let minuteOfDay = startMinute >= 0 ? startMinute : untimedMinutes
                guard let fire = cal.date(
                    bySettingHour: minuteOfDay / 60,
                    minute: minuteOfDay % 60,
                    second: 0,
                    of: day
                ), fire > now else { continue }

                if startMinute >= 0 {
                    let key = Self.dayKey(day) + "-m" + String(startMinute)
                    var slot = timedSlots[key] ?? (day, startMinute, fire, [])
                    slot.texts.append(p.text)
                    timedSlots[key] = slot
                } else {
                    untimedDays[day, default: []].append(p.text)
                }
            }

            for (key, slot) in timedSlots {
                let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: slot.fire)
                candidates.append(Candidate(
                    id: prefix + "plan." + key,
                    title: "日计划提醒",
                    body: "\(Fmt.minuteLabel(slot.minute)) · \(Self.summarize(slot.texts))",
                    thread: "lt.plan",
                    userInfo: ["target": "plan-day", "day": slot.day.timeIntervalSince1970],
                    fireDate: slot.fire,
                    components: comps,
                    repeats: false
                ))
            }

            for (day, texts) in untimedDays {
                guard let fire = cal.date(
                    bySettingHour: untimedMinutes / 60,
                    minute: untimedMinutes % 60,
                    second: 0, of: day
                ) else { continue }
                let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
                candidates.append(Candidate(
                    id: prefix + "plan.untimed." + Self.dayKey(day),
                    title: "日计划提醒",
                    body: "今天有 \(texts.count) 条未排时间的计划：\(Self.summarize(texts))",
                    thread: "lt.plan",
                    userInfo: ["target": "plan-day", "day": day.timeIntervalSince1970],
                    fireDate: fire,
                    components: comps,
                    repeats: false
                ))
            }
        }

        // —— 2. 周计划（每周固定的星期几）/ 月计划（每月固定的几号）
        if NotifyPrefs.bool(NotifyKey.weekPlanOn) {
            let m = NotifyPrefs.minutes(NotifyKey.weekPlanMinutes, default: NotifyDefaults.weekPlanMinutes)
            let weekday = min(7, max(1, NotifyPrefs.int(
                NotifyKey.weekPlanWeekday, default: NotifyDefaults.weekPlanWeekday
            )))
            // Foundation 的 weekday 固定 1=周日 … 7=周六（与 Calendar.firstWeekday 无关）
            var comps = DateComponents()
            comps.weekday = weekday
            comps.hour = m / 60
            comps.minute = m % 60
            let next = cal.nextDate(after: now, matching: comps, matchingPolicy: .nextTime)
                ?? now.addingTimeInterval(7 * 86400)
            candidates.append(Candidate(
                id: prefix + "plan.week",
                title: "周计划",
                body: "新的一周开始了，点开查看本周安排",
                thread: "lt.plan",
                userInfo: ["target": "week-plan"],
                fireDate: next,
                components: comps,
                repeats: true
            ))
        }

        if NotifyPrefs.bool(NotifyKey.monthPlanOn) {
            let m = NotifyPrefs.minutes(NotifyKey.monthPlanMinutes, default: NotifyDefaults.monthPlanMinutes)
            let day = min(31, max(1, NotifyPrefs.int(
                NotifyKey.monthPlanDay, default: NotifyDefaults.monthPlanDay
            )))
            var comps = DateComponents()
            comps.day = day
            comps.hour = m / 60
            comps.minute = m % 60
            let next = cal.nextDate(after: now, matching: comps, matchingPolicy: .nextTime)
                ?? now.addingTimeInterval(31 * 86400)
            candidates.append(Candidate(
                id: prefix + "plan.month",
                title: "月计划",
                body: "新的一个月开始了，点开查看本月安排",
                thread: "lt.plan",
                userInfo: ["target": "month-plan"],
                fireDate: next,
                components: comps,
                repeats: true
            ))

            // 选 29–31 日时，小月没有这一天：按当月最后一天补一次性提醒（如 31 日 → 2 月最后一天）
            let monthStart = LTData.monthStart(of: now)
            for i in 0...12 {
                let month = LTData.addMonths(monthStart, i)
                let days = cal.range(of: .day, in: .month, for: month)?.count ?? 30
                guard day > days else { continue }
                let dayDate = LTData.addDays(month, days - 1)
                guard let fire = cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: dayDate),
                      fire > now else { continue }
                let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
                candidates.append(Candidate(
                    id: prefix + "plan.monthclamp." + Self.monthKey(month),
                    title: "月计划",
                    body: "新的一个月开始了，点开查看本月安排",
                    thread: "lt.plan",
                    userInfo: ["target": "month-plan"],
                    fireDate: fire,
                    components: comps,
                    repeats: false
                ))
            }
        }

        // —— 3. 提醒事项
        if NotifyPrefs.bool(NotifyKey.todosOn) {
            let todos = (try? context.fetch(NSFetchRequest<TodoItem>(entityName: "TodoItem"))) ?? []
            var digest: [String] = []

            for t in todos {
                if t.repeatRule == nil {
                    if t.isDone { continue }
                } else if t.doneThisRound || t.isRepeatEnded {
                    continue
                }
                let due = t.repeatRule == nil ? t.dueDate : t.nextDueDate

                if let due, Self.hasTimeOfDay(due) {
                    // 有具体时间的到点提醒一次（周期待办排在它的下一轮）
                    guard due > now else { continue }
                    let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: due)
                    candidates.append(Candidate(
                        id: prefix + "todo." + (t.id?.uuidString ?? UUID().uuidString),
                        title: "待办提醒",
                        body: "\(t.title)",
                        thread: "lt.todo",
                        userInfo: ["target": "todo"],
                        fireDate: due,
                        components: comps,
                        repeats: false
                    ))
                } else {
                    // 没写时间的：今天到期 / 已逾期 / 没设日期，进每天早晚两次的汇总；
                    // 还没到日子的（未来某天）先不进汇总，免得提前打扰
                    if let due, LTData.startOfDay(due) > today { continue }
                    guard !t.title.isEmpty else { continue }
                    digest.append(t.title)
                }
            }

            if !digest.isEmpty {
                let body = "还有 \(digest.count) 件事未完成：\(Self.summarize(digest))"
                let times: [(String, String, Int)] = [
                    ("am", NotifyKey.todoMorningMinutes, NotifyDefaults.todoMorningMinutes),
                    ("pm", NotifyKey.todoEveningMinutes, NotifyDefaults.todoEveningMinutes),
                ]
                for (suffix, key, def) in times {
                    let m = NotifyPrefs.minutes(key, default: def)
                    var comps = DateComponents()
                    comps.hour = m / 60
                    comps.minute = m % 60
                    let next = cal.nextDate(after: now, matching: comps, matchingPolicy: .nextTime)
                        ?? now.addingTimeInterval(86400)
                    candidates.append(Candidate(
                        id: prefix + "todo.digest." + suffix,
                        title: "待办提醒",
                        body: body,
                        thread: "lt.todo",
                        userInfo: ["target": "todo"],
                        fireDate: next,
                        components: comps,
                        repeats: true
                    ))
                }
            }
        }

        apply(candidates)
    }

    /// 先清掉本 App 之前排的全部通知，再按时间先后写入（超过上限按最接近的先保）
    private func apply(_ list: [Candidate]) {
        let capped = Array(list.sorted { $0.fireDate < $1.fireDate }.prefix(maxPending))
        center.getPendingNotificationRequests { [weak self] existing in
            guard let self else { return }
            let stale = existing.map(\.identifier).filter { $0.hasPrefix(self.prefix) }
            if !stale.isEmpty {
                self.center.removePendingNotificationRequests(withIdentifiers: stale)
            }
            for c in capped {
                let content = UNMutableNotificationContent()
                content.title = c.title
                content.body = c.body
                content.sound = .default
                content.threadIdentifier = c.thread
                content.userInfo = c.userInfo
                let trigger = UNCalendarNotificationTrigger(dateMatching: c.components, repeats: c.repeats)
                let request = UNNotificationRequest(identifier: c.id, content: content, trigger: trigger)
                self.center.add(request) { error in
                    if let error {
                        NSLog("LT 通知排程失败 \(c.id)：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: - 小工具

    /// 待办是否带「具体时间」：00:00（只选了日期）视为没规定时间
    static func hasTimeOfDay(_ date: Date) -> Bool {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) != 0 || (c.minute ?? 0) != 0
    }

    /// 多条文字并入通知正文；太多时只列前 6 条
    private static func summarize(_ texts: [String], limit: Int = 6) -> String {
        let cleaned = texts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard cleaned.count > limit else { return cleaned.joined(separator: "、") }
        return cleaned.prefix(limit).joined(separator: "、") + " 等 \(cleaned.count) 条"
    }

    private static let dayKeyF: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyyMMdd"
        return f
    }()

    /// 通知 identifier 里的日期键（同一时段重排后覆盖同一条，不会堆积）
    private static func dayKey(_ d: Date) -> String {
        dayKeyF.string(from: d)
    }

    private static let monthKeyF: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyyMM"
        return f
    }()

    private static func monthKey(_ d: Date) -> String {
        monthKeyF.string(from: d)
    }

    private struct Candidate {
        let id: String
        let title: String
        let body: String
        let thread: String
        let userInfo: [String: Any]
        let fireDate: Date
        let components: DateComponents
        let repeats: Bool
    }
}
