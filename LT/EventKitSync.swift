import CoreData
import EventKit
import SwiftUI

// MARK: - EventKit 同步管理

/// 系统「提醒事项 / 日历」与 App 数据的双向同步。
///
/// 映射存储方案：**UserDefaults 存两个 [本地UUID: 系统externalID] 字典**，
/// 不改 Core Data 模型（模型是程序化构建的，改属性要过轻量迁移，
/// UserDefaults 方案零迁移风险，映射丢了也只影响去重，不丢业务数据）。
@MainActor
final class EventKitSync: ObservableObject {
    static let shared = EventKitSync()

    let store = EKEventStore()

    // MARK: 映射表（UserDefaults 持久化）

    /// 本地待办 UUID -> 系统提醒事项 calendarItemIdentifier
    @Published private(set) var todoMap: [String: String]
    /// 本地时间记录 UUID -> 系统日历事件 eventIdentifier
    @Published private(set) var eventMap: [String: String]

    private static let todoMapKey = "ek.todoMap"
    private static let eventMapKey = "ek.eventMap"

    /// 上次同步的结果摘要（设置页显示）。持久化到 UserDefaults：原来只在内存，
    /// 重启 App 后这一行就消失，用户会以为同步没做过。
    @Published var lastResult: String? {
        didSet { UserDefaults.standard.set(lastResult, forKey: Self.lastResultKey) }
    }
    private static let lastResultKey = "ek.lastResult"

    /// 日历/提醒事项授权状态（存储而非每次现算——现算的话授权完成后 SwiftUI 收不到
    /// 变更通知，行里永远停在「未授权」，必须 refreshAccess() 显式刷新）
    @Published private(set) var calendarGranted = false
    @Published private(set) var reminderGranted = false

    // MARK: 实时同步状态

    /// 自动同步：App 在前台时监听系统库变更，近实时双向同步（默认开）。
    /// iOS 只在前台有效——后台 App 被挂起，收不到 EKEventStoreChanged，只能回前台补一次。
    @Published private(set) var autoSync: Bool
    private static let autoSyncKey = "ek.autoSync"

    /// 生命周期/设置页传入的 Core Data 上下文（弱引用，视图销毁不影响单例）
    private weak var syncContext: NSManagedObjectContext?
    /// 自己写系统也会触发 EKEventStoreChanged：写入期间抑制通知，避免「导出→通知→再同步」回声
    private var isMutating = false
    /// 同步重入保护（手动按钮、自动同步、回前台补同步可能同时打进来）
    private var isSyncing = false
    private var changeObserver: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?
    private var lastAutoSync = Date.distantPast
    private var wentToBackground = false

    init() {
        todoMap = UserDefaults.standard.stringArrayMap(forKey: Self.todoMapKey)
        eventMap = UserDefaults.standard.stringArrayMap(forKey: Self.eventMapKey)
        // 默认关闭：同步只在用户手动点「立即同步」或主动打开此开关时发生
        autoSync = (UserDefaults.standard.object(forKey: Self.autoSyncKey) as? Bool) ?? false
        lastResult = UserDefaults.standard.string(forKey: Self.lastResultKey)
        refreshAccess()
    }

    /// 重新读取系统授权状态并触发界面刷新
    /// （用户可能在系统设置里改过权限，进设置页时也要调一次）
    func refreshAccess() {
        calendarGranted = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        reminderGranted = EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
    }

    private func persistMaps() {
        UserDefaults.standard.setStringArrayMap(todoMap, forKey: Self.todoMapKey)
        UserDefaults.standard.setStringArrayMap(eventMap, forKey: Self.eventMapKey)
    }

    // MARK: 实时同步（App 前台）

    /// 绑定 Core Data 上下文并开始监听系统库变更。幂等，可重复调用。
    func attach(context: NSManagedObjectContext) {
        syncContext = context
        guard changeObserver == nil else { return }
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.scheduleAutoSync() }
        }
    }

    /// 开关自动同步（设置页 Toggle）。关掉后只保留手动同步与 App 内操作即时回写。
    func setAutoSync(_ on: Bool) {
        autoSync = on
        UserDefaults.standard.set(on, forKey: Self.autoSyncKey)
        if on { scheduleAutoSync() }
    }

    /// 场景流转记录：进后台后不再实时，回前台时补一次
    func noteScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background: wentToBackground = true
        default: break
        }
    }

    /// 从后台回到前台时补同步（后台期间系统日历/提醒可能被改过）
    func catchUpOnActive() async {
        guard wentToBackground else { return }
        wentToBackground = false
        guard autoSync, let ctx = syncContext else { return }
        _ = await syncAll(context: ctx)
    }

    /// 系统库变更后防抖触发同步：自己写库时跳过，3 秒内重复触发则延后合并
    private func scheduleAutoSync() {
        guard autoSync, !isMutating, !isSyncing, syncContext != nil,
              hasCalendarAccess || hasReminderAccess else { return }
        debounceTask?.cancel()
        let wait: UInt64 = Date().timeIntervalSince(lastAutoSync) < 3
            ? 3_000_000_000 : 800_000_000
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            guard !Task.isCancelled, let self else { return }
            guard self.autoSync, !self.isMutating, !self.isSyncing, let ctx = self.syncContext else { return }
            self.lastAutoSync = Date()
            _ = await self.syncAll(context: ctx)
        }
    }

    /// 单条待办即时写回系统（App 内勾选时调用）。循环待办不回写完成态。
    @discardableResult
    func pushTodo(_ todo: TodoItem) async -> Bool {
        guard hasReminderAccess, let uuid = todo.id?.uuidString, todo.repeatRule == nil else { return false }
        if let extID = todoMap[uuid], let r = fetchReminder(id: extID) {
            guard r.isCompleted != todo.isDone else { return false }
            r.isCompleted = todo.isDone
            r.completionDate = todo.isDone ? Date() : nil
            do {
                try store.save(r, commit: true)
                return true
            } catch {
                NSLog("LT 回写提醒事项失败：\(error)")
                return false
            }
        }
        let ok = createReminder(for: todo, uuid: uuid, skipCompletedState: false)
        persistMaps()
        return ok
    }

    // MARK: 映射维护

    /// 本地待办被删除时调用：先清映射再删对象，否则系统「提醒事项」里那条会变成
    /// 永久孤儿（App 再也找不到它，用户重建同名待办又会在系统里多出一条）
    func unmapTodo(_ uuid: String) {
        guard todoMap.removeValue(forKey: uuid) != nil else { return }
        persistMaps()
    }

    /// 本地时间记录被删除时调用（同上）
    func unmapEvent(_ uuid: String) {
        guard eventMap.removeValue(forKey: uuid) != nil else { return }
        persistMaps()
    }

    /// 整库重置/覆盖导入后调用：旧映射已对新数据无意义，留着会造成
    /// 「本地对象 ↔ 系统对象」错配和重复导出
    func resetMappings() {
        todoMap = [:]
        eventMap = [:]
        persistMaps()
    }

    /// 只清一类映射：设置页「清空全部时间记录 / 待办」后对应的系统映射全部失效
    func clearEventMappings() {
        eventMap = [:]
        persistMaps()
    }

    /// 清空本地全部时间记录后调用：把专用日历「Lietae」里的事件一并删掉。
    /// 不删的话，App 里已经没有对应记录，系统日历里却留着一堆孤儿事件，
    /// 用户以为「清空」没生效（下次同步还会因指纹不同而继续新建）。
    @discardableResult
    func purgeAppCalendarEvents() async -> Int {
        guard hasCalendarAccess, let cal = appCalendar() else { return 0 }
        let from = Date().addingTimeInterval(-86400 * 365 * 10)
        let to = Date().addingTimeInterval(86400 * 365 * 2)
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: [cal])
        var removed = 0
        for e in store.events(matching: predicate) {
            do {
                try store.remove(e, span: .thisEvent, commit: false)
                removed += 1
            } catch {
                NSLog("LT 删除专用日历事件失败：\(error)")
            }
        }
        if removed > 0 {
            do { try store.commit() } catch { NSLog("LT 提交删除失败：\(error)") }
        }
        clearEventMappings()
        return removed
    }

    func clearTodoMappings() {
        todoMap = [:]
        persistMaps()
    }

    // MARK: 权限

    /// 日历权限状态文案
    var calendarStatusText: String { Self.statusText(.event) }
    /// 提醒事项权限状态文案
    var reminderStatusText: String { Self.statusText(.reminder) }
    var hasCalendarAccess: Bool { calendarGranted }
    var hasReminderAccess: Bool { reminderGranted }

    private static func statusText(_ type: EKEntityType) -> String {
        switch EKEventStore.authorizationStatus(for: type) {
        case .authorized, .fullAccess: return "已授权"
        case .denied, .restricted: return "已拒绝"
        case .notDetermined: return "未授权"
        case .writeOnly: return "仅写入"
        @unknown default: return "未知"
        }
    }

    /// iOS 17+ 申请日历完整读写权限
    func requestCalendarAccess() async -> Bool {
        await request(type: .event)
    }

    /// iOS 17+ 申请提醒事项完整读写权限
    func requestReminderAccess() async -> Bool {
        await request(type: .reminder)
    }

    private func request(type: EKEntityType) async -> Bool {
        let granted: Bool
        do {
            switch type {
            case .event:
                granted = try await store.requestFullAccessToEvents()
            case .reminder:
                granted = try await store.requestFullAccessToReminders()
            @unknown default:
                return false
            }
        } catch {
            NSLog("LT EventKit 授权失败：\(error)")
            return false
        }
        // 授权结果写回 @Published 状态，设置页才会从「未授权」变「已授权」
        refreshAccess()
        return granted
    }

    // MARK: 手动同步入口

    /// 一次同步：先导入（提醒事项→待办、日历→时间记录），再导出（待办→提醒事项、时间记录→日历）。
    /// 返回结果摘要，同时写入 lastResult 供设置页显示。手动按钮 / 自动同步 / 回前台补同步共用。
    func syncAll(context: NSManagedObjectContext) async -> String {
        // 重入保护：手动点、自动触发、回前台补同步可能同时打进来
        guard !isSyncing else { return "同步进行中" }
        isSyncing = true
        // 自己写系统也会触发 EKEventStoreChanged；写入期间抑制，写完延迟解除，避免回声循环
        isMutating = true
        defer {
            isSyncing = false
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self?.isMutating = false
            }
        }

        var imported = 0
        var exported = 0

        if hasReminderAccess {
            imported += await importReminders(context: context)
            exported += await exportTodos(context: context)
        }
        if hasCalendarAccess {
            imported += await importEvents(context: context)
            exported += await exportEvents(context: context)
        }
        LTData.save(context)
        persistMaps()

        var summary: String
        if hasReminderAccess || hasCalendarAccess {
            summary = "导入 \(imported) 条、导出 \(exported) 条"
            if !hasReminderAccess { summary += "（提醒事项未授权）" }
            if !hasCalendarAccess { summary += "（日历未授权）" }
        } else {
            summary = "请先授权日历或提醒事项"
        }
        lastResult = summary
        return summary
    }

    // MARK: 导入：系统提醒事项 → TodoItem

    /// 读取所有提醒事项列表里的提醒，导入为本地待办。
    /// 新提醒 → 建本地待办；已映射的 → 把系统侧勾选状态回流到本地一次性待办
    /// （循环待办 isDone 恒 false，不参与回流，见 exportTodos 注释）。
    /// 注意：fetchReminders 只接受 store.predicateForReminders(in:) 造出来的谓词，
    /// 传 NSPredicate(value: true) 会直接抛 NSInvalidArgumentException 崩溃。
    @discardableResult
    func importReminders(context: NSManagedObjectContext) async -> Int {
        let predicate = store.predicateForReminders(in: nil)
        let reminders = await fetchReminders(matching: predicate)
        let knownExternalIDs = Set(todoMap.values)
        var count = 0

        // 状态回流：用户在「提醒事项」里勾掉一次性待办，同步后 App 侧也要变成已完成
        let localByUUID = Dictionary(
            LTData.fetchTodos(in: context).compactMap { todo -> (String, TodoItem)? in
                guard let u = todo.id?.uuidString else { return nil }
                return (u, todo)
            },
            uniquingKeysWith: { a, _ in a }
        )
        var uuidByExternal: [String: String] = [:]
        for (uuid, ext) in todoMap { uuidByExternal[ext] = uuid }
        for r in reminders {
            guard let uuid = uuidByExternal[r.calendarItemIdentifier],
                  let todo = localByUUID[uuid],
                  todo.repeatRule == nil else { continue }
            if todo.isDone != r.isCompleted { todo.isDone = r.isCompleted }
        }

        for r in reminders where !knownExternalIDs.contains(r.calendarItemIdentifier) {
            let todo = TodoItem(context: context)
            todo.title = r.title ?? "无标题"
            todo.isDone = r.isCompleted
            if let comps = r.dueDateComponents, let date = Calendar.current.date(from: comps) {
                todo.dueDate = date
            }
            guard let uuid = todo.id?.uuidString else { continue }
            todoMap[uuid] = r.calendarItemIdentifier
            count += 1
        }
        persistMaps()
        return count
    }

    // MARK: 导出用的专用日历

    /// App 导出的时间记录写进这个专用日历，导入时再把它排除掉。
    /// 不加这层会出现**自反馈繁殖**：导出的记录下次同步被当成系统事件又导入一遍，
    /// 每条变成「带分类的原记录 + 未分类副本」两份（实测已复现）。
    private static let appCalendarTitle = "Lietae"

    private func appCalendar() -> EKCalendar? {
        if let existed = store.calendars(for: .event).first(where: { $0.title == Self.appCalendarTitle }) {
            return existed
        }
        let cal = EKCalendar(for: .event, eventStore: store)
        cal.title = Self.appCalendarTitle
        // 只读日历（订阅/生日）里建不了事件。优先沿用默认新建事件日历的 source——
        // 它一定存在且可写；模拟器上常常没有 .local source，直接找 .local 会失败并回退默认日历。
        let source = store.defaultCalendarForNewEvents?.source
            ?? store.sources.first { $0.sourceType == .local }
            ?? store.sources.first { $0.sourceType == .calDAV || $0.sourceType == .exchange }
        guard let source else {
            NSLog("LT 找不到可写日历源，导出回退默认日历")
            return nil
        }
        cal.source = source
        do {
            try store.saveCalendar(cal, commit: true)
            return cal
        } catch {
            NSLog("LT 创建专用日历失败：\(error)")
            return nil
        }
    }

    // MARK: 导入：系统日历事件 → TimeEvent

    /// 读取系统日历里**已结束的自建日程**，导入为本地时间记录（补录）。
    ///
    /// 过滤口径（实测踩过的坑）：
    /// - **跳过全天事件**：节假日/生日/节气这类 isAllDay 事件在模拟器默认日历里有 30+ 条，
    ///   导进来就是一堆「春节」24 小时的未分类记录，统计时长直接炸；
    /// - **只导入已经结束的**（end <= now）：时间日志记的是已用掉的时间，未来日程进来会污染「今天/本周」统计；
    /// - 窗口仍取近 90 天（不再往未来取）。
    /// 另外导入的记录**不带分类**，在时间线里显示为未分类——产品上是否改用专用日历/专用分类，留给后续决策。
    @discardableResult
    func importEvents(context: NSManagedObjectContext) async -> Int {
        let cal = Calendar.current
        let now = Date()
        let from = cal.date(byAdding: .day, value: -90, to: now) ?? now
        let predicate = store.predicateForEvents(
            withStart: from, end: now,
            // 排除 App 自己的导出日历，否则导出过的记录会被原样导回来（自反馈繁殖）
            calendars: store.calendars(for: .event).filter { $0.title != Self.appCalendarTitle }
        )
        let events = store.events(matching: predicate)
        let knownExternalIDs = Set(eventMap.values)
        var count = 0
        for e in events where !knownExternalIDs.contains(e.eventIdentifier) {
            guard let start = e.startDate, let end = e.endDate else { continue }
            guard !e.isAllDay, end <= now, end > start else { continue }
            // 跨窗口的长事件（出差/旅行）predicate 会整段返回，按 90 天边界裁掉前半段，
            // 否则一条「100 天前开始、昨天结束」的事件会把统计整段拉长
            let clampedStart = max(start, from)
            let ev = TimeEvent(context: context)
            guard let uuid = ev.id?.uuidString else { continue }
            ev.note = e.title ?? "无标题"
            ev.start = clampedStart
            ev.end = end
            eventMap[uuid] = e.eventIdentifier
            count += 1
        }
        persistMaps()
        return count
    }

    // MARK: 导出：TodoItem → 系统提醒事项

    /// App 待办写回系统提醒事项：
    /// 1) 没映射的新待办 → 在默认提醒列表里新建 EKReminder；
    /// 2) 已有映射的 → 同步勾选完成状态（completed ↔ isDone），循环待办除外（见下）。
    @discardableResult
    func exportTodos(context: NSManagedObjectContext) async -> Int {
        let todos = LTData.fetchTodos(in: context)
        var count = 0
        for todo in todos {
            guard let uuid = todo.id?.uuidString else { continue }
            // 循环待办的完成态走 lastDoneDate、isDone 恒 false，而 EventKit 只有 isCompleted
            // 一个布尔通道：回写就会把用户在「提醒事项」里勾掉的完成状态每次同步都抹回未完成。
            // 所以循环待办只建提醒、不回写完成态（App 内勾选仅本地生效）。
            let isRepeating = todo.repeatRule != nil
            if let extID = todoMap[uuid] {
                guard let r = fetchReminder(id: extID) else {
                    // 系统侧已被删除：丢掉僵尸映射并按新待办重建，否则这条待办会永久静默失联
                    todoMap.removeValue(forKey: uuid)
                    if createReminder(for: todo, uuid: uuid, skipCompletedState: isRepeating) {
                        count += 1
                    }
                    continue
                }
                guard !isRepeating else { continue }
                if r.isCompleted != todo.isDone {
                    r.isCompleted = todo.isDone
                    if todo.isDone { r.completionDate = Date() } else { r.completionDate = nil }
                    count += 1
                }
            } else if createReminder(for: todo, uuid: uuid, skipCompletedState: isRepeating) {
                count += 1
            }
        }
        persistMaps()
        return count
    }

    /// 在默认提醒列表里新建一条提醒并写入映射。返回是否真的写成功。
    private func createReminder(for todo: TodoItem, uuid: String, skipCompletedState: Bool) -> Bool {
        let r = EKReminder(eventStore: store)
        r.title = todo.title
        if !skipCompletedState {
            r.isCompleted = todo.isDone
            // 已完成的待办：导出时同时落完成时间，系统提醒才会真正显示为已完成
            if todo.isDone { r.completionDate = Date() }
        }
        if let due = todo.dueDate {
            // 只选日期时不带时刻；指定了具体时间就一并写进系统提醒的截止时刻
            var comps: Set<Calendar.Component> = [.year, .month, .day]
            if due != LTData.startOfDay(due) { comps.formUnion([.hour, .minute]) }
            r.dueDateComponents = Calendar.current.dateComponents(comps, from: due)
        }
        r.calendar = store.defaultCalendarForNewReminders()
        do {
            try store.save(r, commit: true)
            todoMap[uuid] = r.calendarItemIdentifier
            return true
        } catch {
            NSLog("LT 导出提醒事项失败：\(error)")
            return false
        }
    }

    /// App 新建待办时可直接调用：立刻写一条系统提醒（可选钩子，供 TodoScreen 接入；目前未接入，
    /// 统一由 syncAll 处理，留着是为了后续做「新建即同步」不用重写逻辑）
    @discardableResult
    func exportTodo(_ todo: TodoItem) async -> Bool {
        guard hasReminderAccess, let uuid = todo.id?.uuidString, todoMap[uuid] == nil else { return false }
        let ok = createReminder(for: todo, uuid: uuid, skipCompletedState: todo.repeatRule != nil)
        persistMaps()
        return ok
    }

    private func fetchReminders(matching predicate: NSPredicate) async -> [EKReminder] {
        await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { list in
                cont.resume(returning: list ?? [])
            }
        }
    }

    /// O(1) 按 identifier 精确查一条提醒。
    /// 原来是「每查一条就全量 fetchReminders 再线性匹配」，N 条已映射待办 = N 次全量拉取，
    /// 同步在提醒多时会明显卡顿。
    private func fetchReminder(id: String) -> EKReminder? {
        store.calendarItem(withIdentifier: id) as? EKReminder
    }

    // MARK: 导出：TimeEvent → 系统日历事件

    /// App 时间记录导出为系统日历事件（写进「Lietae」专用日历）。
    @discardableResult
    func exportEvents(context: NSManagedObjectContext) async -> Int {
        let req = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        guard let events = try? context.fetch(req) else { return 0 }

        // 专用日历里已有的事件（标题+起止时间的指纹）：映射表是 UserDefaults，
        // 重装 App / 清数据后会整个丢失，没有这层去重就会把同一批记录再导出成重复事件。
        let earliest = events.compactMap(\.start).min() ?? Date().addingTimeInterval(-86400 * 365)
        let existing = existingAppEvents(from: earliest)

        var count = 0
        for ev in events {
            guard let uuid = ev.id?.uuidString else { continue }
            // 进行中的记录（end == nil）不导出：手动同步时很可能正在计时，
            // 原来按 start+30 分钟造一条假事件，会在系统日历里留下不存在的时间段。
            guard let start = ev.start, let end = ev.end, end > start else { continue }
            // 时间记录的正文 note 常为空（标题在分类上），导出时回退用分类名，
            // 避免系统日历里出现一堆无标题事件
            let title = ev.note.isEmpty ? (ev.category?.hierarchicalName ?? "时间记录") : ev.note

            // 已导出过：跟随 App 侧的标题/时间改动（删除不联动，属已知单向限制）
            if let extID = eventMap[uuid] {
                guard hasCalendarAccess, let existed = store.event(withIdentifier: extID) else {
                    // 系统侧那条已没了：丢僵尸映射，下次同步按新记录重建
                    eventMap.removeValue(forKey: uuid)
                    continue
                }
                // 只比到 0.5 秒：Core Data 存的是 Double，EventKit 侧时间有亚秒/取整差异，
                // 用精确 == 比较会每次同步都判定「变了」，于是每次自动同步都白写一遍（结果里永远显示导出 N 条）
                let titleChanged = existed.title != title
                let startChanged = abs((existed.startDate ?? .distantPast).timeIntervalSince(start)) > 0.5
                let endChanged = abs((existed.endDate ?? .distantPast).timeIntervalSince(end)) > 0.5
                if titleChanged || startChanged || endChanged {
                    existed.title = title
                    existed.startDate = start
                    existed.endDate = end
                    do {
                        try store.save(existed, span: .thisEvent, commit: false)
                        count += 1
                    } catch {
                        NSLog("LT 更新日历事件失败：\(error)")
                    }
                }
                continue
            }

            // 映射丢了但专用日历里已经有同一条（重装/清数据后）：接回映射，不重复创建
            if let existedID = existing[Self.eventKey(title: title, start: start, end: end)] {
                eventMap[uuid] = existedID
                continue
            }

            let e = EKEvent(eventStore: store)
            e.title = title
            e.startDate = start
            e.endDate = end
            // 写进专用日历，导入侧据此排除，避免自己导出的记录被导回来
            e.calendar = appCalendar() ?? store.defaultCalendarForNewEvents
            do {
                // commit:false + 末尾一次 commit：几千条历史时逐条 commit 会把主线程拖死
                try store.save(e, span: .thisEvent, commit: false)
                eventMap[uuid] = e.eventIdentifier
                count += 1
            } catch {
                NSLog("LT 导出日历事件失败：\(error)")
            }
        }
        if count > 0 {
            do { try store.commit() } catch { NSLog("LT 提交日历改动失败：\(error)") }
        }
        persistMaps()
        return count
    }

    /// 专用日历里已有事件去重用的指纹（标题 + 起止时刻）
    private static func eventKey(title: String, start: Date, end: Date) -> String {
        "\(title)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))"
    }

    /// 专用日历里 [指纹: eventIdentifier]
    private func existingAppEvents(from: Date) -> [String: String] {
        guard let cal = appCalendar() else { return [:] }
        let predicate = store.predicateForEvents(
            withStart: from, end: Date().addingTimeInterval(86400), calendars: [cal]
        )
        var result: [String: String] = [:]
        for e in store.events(matching: predicate) {
            guard let s = e.startDate, let en = e.endDate, let t = e.title else { continue }
            result[Self.eventKey(title: t, start: s, end: en)] = e.eventIdentifier
        }
        return result
    }
}

// MARK: - UserDefaults 存 [String: String]（兼容 plist 数组）

private extension UserDefaults {
    /// plist 不支持直接存字典数组以外的 [String:String]，这里用 JSON 编码存字符串
    func stringArrayMap(forKey key: String) -> [String: String] {
        guard let data = data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    func setStringArrayMap(_ map: [String: String], forKey key: String) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        set(data, forKey: key)
    }
}

// MARK: - 设置页「系统同步」区块

struct SystemSyncSection: View {
    @Environment(\.managedObjectContext) private var context
    @StateObject private var sync = EventKitSync.shared

    @State private var isSyncing = false

    var body: some View {
        Section {
            permissionRow(
                title: "日历",
                icon: "calendar",
                granted: sync.hasCalendarAccess,
                status: sync.calendarStatusText
            ) {
                Task {
                    _ = await sync.requestCalendarAccess()
                }
            }

            // 提醒事项权限
            permissionRow(
                title: "提醒事项",
                icon: "checklist",
                granted: sync.hasReminderAccess,
                status: sync.reminderStatusText
            ) {
                Task {
                    _ = await sync.requestReminderAccess()
                }
            }

            // 自动同步开关：App 在前台时监听系统库变更，近实时双向同步
            Toggle(isOn: Binding(
                get: { sync.autoSync },
                set: { sync.setAutoSync($0) }
            )) {
                Label("前台自动同步", systemImage: "bolt.horizontal.circle")
            }

            // 手动同步
            Button {
                runSync()
            } label: {
                HStack {
                    Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if isSyncing {
                        ProgressView()
                    }
                }
            }
            .disabled(isSyncing)

            // 同步结果
            if let result = sync.lastResult {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("上次同步：\(result)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Label("系统同步", systemImage: "tray.and.arrow.down.on.arrow.up")
        } footer: {
            Text("默认不自动同步：点「立即同步」才跑一次；打开「前台自动同步」后，系统库一有变动就会自动跟进（启动与回前台不再无谓地读系统库）。提醒事项：系统提醒导入为待办，一次性待办的勾选双向同步（循环待办的勾选只在 App 内生效）。日历：时间记录导出到「Lietae」专用日历，App 内改时间会跟随更新、删除不会联动；系统日历里非全天且已结束的日程可导入为记录（全天事件和未来日程不导入）")
        }
        // 进入设置页时重读一次系统授权，并接上实时同步（监听系统库变更）
        .onAppear {
            sync.refreshAccess()
            sync.attach(context: context)
        }
    }

    /// 权限行：未授权时点击申请；已授权时只显示状态
    private func permissionRow(
        title: String, icon: String, granted: Bool, status: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            if !granted { action() }
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if granted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .foregroundStyle(granted ? Color.primary : Color.accentColor)
    }

    private func runSync() {
        guard !isSyncing else { return }
        isSyncing = true
        Task { @MainActor in
            _ = await sync.syncAll(context: context)
            isSyncing = false
            Haptics.success()
        }
    }
}
