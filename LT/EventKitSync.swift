import CoreData
import EventKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - EventKit 同步管理

/// 系统「提醒事项 / 日历」与 App 数据的双向同步。
///
/// 映射存储方案：**UserDefaults 存两个 [本地UUID: 系统externalID] 字典**，
/// 不改 Core Data 模型（模型是程序化构建的，改属性要过轻量迁移，
/// UserDefaults 方案零迁移风险，映射丢了也只影响去重，不丢业务数据）。
///
/// 线程模型：本类（UI 状态 / 映射 / 授权 / 单条小写回）固定在主线程；
/// **一切批量读写（导入/导出/清空）都在 EventKitWorker 的专用串行队列 +
/// 专属 EKEventStore 上跑**。原来全量同步整个在 @MainActor 上：上万条记录
/// 逐条同步 event(withIdentifier:) / save 都走 XPC 打 calendard，主线程被
/// 拖死，模拟器上卡顿非常明显（本项目实测数据：1 万+ 条时间记录）。
@MainActor
final class EventKitSync: ObservableObject {
    static let shared = EventKitSync()

    /// 单条小操作用的主线程 store（pushTodo / exportTodo / 授权）。
    /// 注意：它与 EventKitWorker 的 store 是两个独立实例，各自只在自己的队列上
    /// 使用，通过 externalID 互认对象，绝不跨实例传 EKEvent/EKCalendar 对象。
    let store = EKEventStore()

    // MARK: 映射表（UserDefaults 持久化）

    /// 本地待办 UUID -> 系统提醒事项 calendarItemIdentifier
    @Published private(set) var todoMap: [String: String]
    /// 本地时间记录 UUID -> 系统日历事件 eventIdentifier
    @Published private(set) var eventMap: [String: String]

    /// 已在 App 里删除的待办对应的系统提醒 ID（墓碑）：不加的话，本地删除只是清了映射，
    /// 下次同步这条系统提醒会被当「新提醒」重新建回来，删除永远不生效
    private var deletedTodoExtIDs: Set<String>
    /// 同上：本地删除的时间记录对应的系统日历事件 ID
    private var deletedEventExtIDs: Set<String>

    private static let todoMapKey = "ek.todoMap"
    private static let eventMapKey = "ek.eventMap"
    private static let deletedTodoExtIDsKey = "ek.deletedTodoExtIDs"
    private static let deletedEventExtIDsKey = "ek.deletedEventExtIDs"
    /// 上次全量同步时刻：勾选状态双向冲突时，判断本地（todo.lastDoneDate）与
    /// 系统（reminder.completionDate）谁的变更晚于它，谁就是新状态
    private static let lastSyncKey = "ek.lastSyncTime"

    /// 上次全量同步时刻（UserDefaults）
    private var lastSyncTime: Date {
        UserDefaults.standard.object(forKey: Self.lastSyncKey) as? Date ?? .distantPast
    }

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

    /// 自动同步：App 在前台时监听系统库变更，近实时双向同步（默认关，设置页可开）。
    /// iOS 只在前台有效——后台 App 被挂起，收不到 EKEventStoreChanged，只能回前台补一次。
    @Published private(set) var autoSync: Bool
    private static let autoSyncKey = "ek.autoSync"

    /// 同步总开关（设置页「同步」开关）：false = 停用，自动/手动/回写任何路径都不碰系统库。
    /// 读 UserDefaults 不缓存，设置页一关引擎立即生效；授权状态与映射独立保留。
    var syncEnabled: Bool {
        UserDefaults.standard.object(forKey: "ek.syncEnabled") as? Bool ?? true
    }

    /// 生命周期/设置页传入的 Core Data 上下文（弱引用，视图销毁不影响单例）
    private weak var syncContext: NSManagedObjectContext?
    /// 自己写系统也会触发 EKEventStoreChanged：写入期间抑制通知，避免「导出→通知→再同步」回声
    private var isMutating = false
    /// 抑制窗口（isMutating=true）内到达的真实外部变更标记：
    /// EventKit 通知不重放，guard 直接 return 会把这次变更丢到下一次任意库变更才被拾起；
    /// 解除抑制后补跑一次，App 与系统状态不再分叉
    private var pendingResync = false
    /// 同步重入保护（手动按钮、自动同步、回前台补同步可能同时打进来）
    private var isSyncing = false
    private var changeObserver: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?
    private var lastAutoSync = Date.distantPast
    private var wentToBackground = false

    init() {
        todoMap = UserDefaults.standard.stringArrayMap(forKey: Self.todoMapKey)
        eventMap = UserDefaults.standard.stringArrayMap(forKey: Self.eventMapKey)
        deletedTodoExtIDs = Set(UserDefaults.standard.stringArray(forKey: Self.deletedTodoExtIDsKey) ?? [])
        deletedEventExtIDs = Set(UserDefaults.standard.stringArray(forKey: Self.deletedEventExtIDsKey) ?? [])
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
        UserDefaults.standard.set(Array(deletedTodoExtIDs), forKey: Self.deletedTodoExtIDsKey)
        UserDefaults.standard.set(Array(deletedEventExtIDs), forKey: Self.deletedEventExtIDsKey)
    }

    // MARK: 实时同步（App 前台）

    /// 绑定 Core Data 上下文并开始监听系统库变更。幂等，可重复调用。
    func attach(context: NSManagedObjectContext) {
        syncContext = context
        // 停用同步时不挂监听（设置页重新打开/开关打开时会再进来 attach）
        guard syncEnabled, changeObserver == nil else { return }
        // object: nil —— 批量写入发生在 EventKitWorker 的另一个 store 实例上，
        // 只盯本实例的 store 会漏掉那些通知
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: nil, queue: .main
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
        guard syncEnabled, autoSync, let ctx = syncContext else { return }
        _ = await syncAll(context: ctx)
    }

    /// 系统库变更后防抖触发同步：自己写库时跳过，3 秒内重复触发则延后合并
    private func scheduleAutoSync() {
        guard syncEnabled, autoSync, !isSyncing, syncContext != nil,
              hasCalendarAccess || hasReminderAccess else { return }
        if isMutating {
            // 回声抑制窗口内：无法区分这是自己的回声还是用户的真实外部变更，
            // 先记账，窗口解除后由 defer 的 Task 补跑，不丢变更
            pendingResync = true
            return
        }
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
        guard syncEnabled, hasReminderAccess, let uuid = todo.id?.uuidString, todo.repeatRule == nil else { return false }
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

    /// 本地待办被删除时调用：清映射并记墓碑再删对象，否则系统「提醒事项」里那条会变成
    /// 永久孤儿（App 再也找不到它，用户重建同名待办又会在系统里多出一条），
    /// 且下次同步会被当「新提醒」重新导回来——删除永远不生效
    func unmapTodo(_ uuid: String) {
        guard let ext = todoMap.removeValue(forKey: uuid) else { return }
        deletedTodoExtIDs.insert(ext)
        persistMaps()
    }

    /// 本地时间记录被删除时调用（同上：清映射 + 记墓碑，防系统事件复活）
    func unmapEvent(_ uuid: String) {
        guard let ext = eventMap.removeValue(forKey: uuid) else { return }
        deletedEventExtIDs.insert(ext)
        persistMaps()
    }

    /// 整库重置/覆盖导入后调用：旧映射已对新数据无意义，留着会造成
    /// 「本地对象 ↔ 系统对象」错配和重复导出；墓碑一并清空（恢复后按指纹/映射重建关联）
    func resetMappings() {
        todoMap = [:]
        eventMap = [:]
        deletedTodoExtIDs = []
        deletedEventExtIDs = []
        persistMaps()
    }

    /// 只清一类映射：设置页「清空全部时间记录」后对应的系统映射全部失效。
    /// 清空前先把所有 extID 记入删除墓碑——否则下次同步 knownExtIDs 为空、本地指纹表也为空，
    /// 系统日历里的既有事件会被当成「新事件」整批重新导入，清空被复活（与单条删除的
    /// unmapEvent 口径对齐；resetMappings 仍会清墓碑，备份恢复是逃逸通道）。
    func clearEventMappings() {
        for ext in eventMap.values { deletedEventExtIDs.insert(ext) }
        eventMap = [:]
        persistMaps()
    }

    /// 清空本地全部时间记录后调用：把专用日历「Lietae」里的事件一并删掉。
    /// 不删的话，App 里已经没有对应记录，系统日历里却留着一堆孤儿事件，
    /// 用户以为「清空」没生效（下次同步还会因指纹不同而继续新建）。
    @discardableResult
    func purgeAppCalendarEvents() async -> Int {
        guard hasCalendarAccess else { return 0 }
        // 几千条事件的 predicate 扫描 + 逐条 remove + commit 全部在 worker 队列上，
        // 主线程不参与（原来这一整段都在主线程，清空时 UI 直接卡住几秒）
        let removed = (try? await EventKitWorker.shared.purgeAppCalendarEvents()) ?? 0
        clearEventMappings()
        return removed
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

    /// 权限是否被系统拒绝/受限（弹窗不会再出现，只能去系统设置里开）
    var calendarDenied: Bool { Self.isDenied(.event) }
    var reminderDenied: Bool { Self.isDenied(.reminder) }

    private static func isDenied(_ type: EKEntityType) -> Bool {
        switch EKEventStore.authorizationStatus(for: type) {
        case .denied, .restricted: return true
        default: return false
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
    ///
    /// 性能：主线程只做三件轻活儿——取待办快照（个位数行）、把导入结果落库（通常 0 条）、
    /// 保存 context；上万条记录的 EventKit 比对与写入全部在 EventKitWorker 上。
    func syncAll(context: NSManagedObjectContext) async -> String {
        // 总开关关闭：任何路径（手动 / 自动 / 回前台补同步）都不跑
        guard syncEnabled else { return "同步已停用" }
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
                // 抑制窗口内到达的变更（pendingResync）补跑一次，EventKit 通知不重放、
                // 不补就会等下一次任意库变更才被拾起，期间 App 与系统状态分叉
                if self?.pendingResync == true {
                    self?.pendingResync = false
                    self?.scheduleAutoSync()
                }
            }
        }

        var imported = 0
        var exported = 0
        // 阶段失败记账：try? 会把 XPC 失败/权限中途收回吞成「该阶段 0 条且无感」，
        // 摘要仍显示成功计数，用户以为双向同步完成。失败要写进 lastResult。
        var failures: [String] = []
        let worker = EventKitWorker.shared

        if hasReminderAccess {
            let lastSync = lastSyncTime
            // 顺序：先导出再导入。勾选冲突用「本地变更时刻 vs 上次同步时刻」判新旧：
            // 导出把本地新状态推到系统后，导入的回流只处理本地没动过的条目。
            // 原来先导入：离线勾选（autoSync 默认关、pushTodo 被跳过）会被系统旧状态
            // 先覆盖掉，用户完成态在手动同步时静默丢失
            let todoSnapshot = Self.todoSnapshots(in: context)
            let exportIn = TodoExportIn(items: todoSnapshot, todoMap: todoMap, lastSyncTime: lastSync)
            do {
                let out = try await worker.exportTodos(exportIn)
                applyTodoExport(out)
                exported += out.updated + out.created
            } catch {
                NSLog("LT EventKit 待办导出失败：\(error)")
                failures.append("待办导出失败")
            }
            var uuidByExternal: [String: String] = [:]
            for (uuid, ext) in todoMap { uuidByExternal[ext] = uuid }
            let importIn = ReminderImportIn(
                knownExtIDs: Set(todoMap.values),
                deletedExtIDs: deletedTodoExtIDs,
                lastSyncTime: lastSync,
                uuidByExternal: uuidByExternal,
                localTodos: Dictionary(
                    todoSnapshot.map { ($0.uuid, $0) },
                    uniquingKeysWith: { a, _ in a }
                )
            )
            let out = await worker.importReminders(importIn)
            imported += applyReminderImport(out, context: context)
        }

        if hasCalendarAccess {
            let now = Date()
            let windowStart = Calendar.current.date(byAdding: .day, value: -90, to: now) ?? now
            // 本机指纹快照在后台 context 提取：上万条记录不在主线程 materialize
            let localByFingerprint = await Self.eventFingerprintSnapshot(context: context)
            let importIn = EventImportIn(
                knownExtIDs: Set(eventMap.values),
                deletedExtIDs: deletedEventExtIDs,
                now: now,
                windowStart: windowStart,
                localByFingerprint: localByFingerprint
            )
            do {
                let out = try await worker.importEvents(importIn)
                imported += applyEventImport(out, context: context)
            } catch {
                NSLog("LT EventKit 日历导入失败：\(error)")
                failures.append("日历导入失败")
            }
            // 时间记录导出快照（同后台提取，含分类名回退标题）
            let exportItems = await Self.timeEventExportSnapshot(context: context)
            let exportIn = EventExportIn(items: exportItems, eventMap: eventMap)
            do {
                let out = try await worker.exportEvents(exportIn)
                applyEventExport(out)
                exported += out.updated + out.created
            } catch {
                NSLog("LT EventKit 时间记录导出失败：\(error)")
                failures.append("时间记录导出失败")
            }
        }

        LTData.save(context)
        persistMaps()
        // 全量同步的冲突基准：之后哪边的变更晚于这一刻，哪边就是新状态
        UserDefaults.standard.set(Date(), forKey: Self.lastSyncKey)

        var summary: String
        if hasReminderAccess || hasCalendarAccess {
            summary = "导入 \(imported) 条、导出 \(exported) 条"
            if !hasReminderAccess { summary += "（提醒事项未授权）" }
            if !hasCalendarAccess { summary += "（日历未授权）" }
            // 部分阶段失败必须可见：只报成功计数会让用户误以为双向都完成了
            if !failures.isEmpty {
                summary += "；部分失败：" + failures.joined(separator: "、")
            }
        } else {
            summary = "请先授权日历或提醒事项"
        }
        lastResult = summary
        return summary
    }

    // MARK: 同步结果落库（主线程，量小）

    /// 导出待办的映射变化：僵尸映射清除 + 新建/重建的映射接回
    private func applyTodoExport(_ out: TodoExportOut) {
        for key in out.staleMapKeys { todoMap.removeValue(forKey: key) }
        todoMap.merge(out.newMapEntries) { _, new in new }
    }

    /// 导出日历事件的映射变化
    private func applyEventExport(_ out: EventExportOut) {
        for key in out.staleMapKeys { eventMap.removeValue(forKey: key) }
        eventMap.merge(out.newMapEntries) { _, new in new }
    }

    /// 提醒事项导入落库：勾选回流 + 新提醒建待办。返回新建的待办数
    private func applyReminderImport(_ out: ReminderImportOut, context: NSManagedObjectContext) -> Int {
        var count = 0
        // 状态回流：用户在「提醒事项」里勾掉一次性待办，同步后 App 侧也要变成已完成
        if !out.completionRows.isEmpty {
            let localByUUID = Dictionary(
                LTData.fetchTodos(in: context).compactMap { todo -> (String, TodoItem)? in
                    guard let u = todo.id?.uuidString else { return nil }
                    return (u, todo)
                },
                uniquingKeysWith: { a, _ in a }
            )
            for row in out.completionRows {
                guard let todo = localByUUID[row.uuid] else { continue }
                todo.isDone = row.isDone
                // 回流也记时刻（对齐系统完成时刻），作为下一轮冲突判断的本地基准
                todo.lastDoneDate = row.completionDate
            }
        }
        for nr in out.newReminders {
            let todo = TodoItem(context: context)
            todo.title = nr.title
            todo.isDone = nr.isCompleted
            todo.dueDate = nr.dueDate
            guard let uuid = todo.id?.uuidString else { continue }
            todoMap[uuid] = nr.extID
            count += 1
        }
        persistMaps()
        return count
    }

    /// 日历事件导入落库：指纹接回映射 + 新事件建记录。返回新建的记录数
    private func applyEventImport(_ out: EventImportOut, context: NSManagedObjectContext) -> Int {
        var count = 0
        for remap in out.remaps {
            eventMap[remap.uuid] = remap.extID
        }
        for ins in out.inserts {
            let ev = TimeEvent(context: context)
            ev.note = ins.title
            ev.start = ins.start
            ev.end = ins.end
            guard let uuid = ev.id?.uuidString else { continue }
            eventMap[uuid] = ins.extID
            count += 1
        }
        persistMaps()
        return count
    }

    // MARK: 主线程快照提取

    /// 待办快照（数量小——通常个位数到几十行，直接读 viewContext）
    private static func todoSnapshots(in context: NSManagedObjectContext) -> [TodoExportItem] {
        LTData.fetchTodos(in: context).compactMap { todo in
            guard let uuid = todo.id?.uuidString else { return nil }
            return TodoExportItem(
                uuid: uuid,
                title: todo.title,
                isDone: todo.isDone,
                dueDate: todo.dueDate,
                isRepeating: todo.repeatRule != nil,
                lastDoneDate: todo.lastDoneDate
            )
        }
    }

    /// 本机时间记录指纹快照（「note|起止秒」→ 本地 uuid）。
    /// 私用队列 context 上提取：导出/导入去重都要扫全部记录，上万行放主线程会掉帧。
    private static func eventFingerprintSnapshot(context: NSManagedObjectContext) async -> [String: String] {
        await withCheckedContinuation { (cont: CheckedContinuation<[String: String], Never>) in
            guard let coordinator = context.persistentStoreCoordinator else {
                cont.resume(returning: [:])
                return
            }
            let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            bg.persistentStoreCoordinator = coordinator
            bg.perform {
                var dict: [String: String] = [:]
                if let events = try? bg.fetch(NSFetchRequest<TimeEvent>(entityName: "TimeEvent")) {
                    for ev in events {
                        guard let s = ev.start, let en = ev.end, let uuid = ev.id?.uuidString else { continue }
                        dict["\(ev.note)|\(Int(s.timeIntervalSince1970))|\(Int(en.timeIntervalSince1970))"] = uuid
                    }
                }
                cont.resume(returning: dict)
            }
        }
    }

    /// 时间记录导出快照（标题回退用分类层级名，一次取全 44 个分类）。
    /// 同样在私用队列 context 提取，主线程只拿到纯值数组。
    private static func timeEventExportSnapshot(context: NSManagedObjectContext) async -> [TimeEventExportItem] {
        await withCheckedContinuation { (cont: CheckedContinuation<[TimeEventExportItem], Never>) in
            guard let coordinator = context.persistentStoreCoordinator else {
                cont.resume(returning: [])
                return
            }
            let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            bg.persistentStoreCoordinator = coordinator
            bg.perform {
                var categoryNames: [NSManagedObjectID: String] = [:]
                if let cats = try? bg.fetch(NSFetchRequest<TimeCategory>(entityName: "TimeCategory")) {
                    for c in cats { categoryNames[c.objectID] = c.hierarchicalName }
                }
                var items: [TimeEventExportItem] = []
                if let events = try? bg.fetch(NSFetchRequest<TimeEvent>(entityName: "TimeEvent")) {
                    items.reserveCapacity(events.count)
                    for ev in events {
                        guard let uuid = ev.id?.uuidString,
                              let start = ev.start, let end = ev.end, end > start else { continue }
                        // 时间记录的正文 note 常为空（标题在分类上），导出时回退用分类名，
                        // 避免系统日历里出现一堆无标题事件
                        let title: String
                        if !ev.note.isEmpty { title = ev.note }
                        else if let cat = ev.category { title = categoryNames[cat.objectID] ?? "时间记录" }
                        else { title = "时间记录" }
                        items.append(TimeEventExportItem(uuid: uuid, title: title, start: start, end: end))
                    }
                }
                cont.resume(returning: items)
            }
        }
    }

    // MARK: 单条小操作（主线程 store）

    /// O(1) 按 identifier 精确查一条提醒（供 pushTodo 用）。
    private func fetchReminder(id: String) -> EKReminder? {
        store.calendarItem(withIdentifier: id) as? EKReminder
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
}

// MARK: - EventKit 后台工作线程（性能关键）

/// 跨线程值快照：EventKit 对象（EKEvent/EKReminder）不跨线程传递，一律转成纯值。

/// 导出侧：待办快照（主线程取，worker 消费）
struct TodoExportItem {
    let uuid: String
    let title: String
    let isDone: Bool
    let dueDate: Date?
    let isRepeating: Bool
    let lastDoneDate: Date?
}

struct TodoExportIn {
    let items: [TodoExportItem]
    let todoMap: [String: String]
    let lastSyncTime: Date
}

struct TodoExportOut {
    /// 新建 / 僵尸映射重建后的映射（uuid → externalID）
    var newMapEntries: [String: String] = [:]
    /// 系统侧已被删除、需要丢掉的僵尸映射键
    var staleMapKeys: [String] = []
    var updated = 0
    var created = 0
}

/// 导入侧：提醒事项
struct ReminderImportIn {
    let knownExtIDs: Set<String>
    let deletedExtIDs: Set<String>
    let lastSyncTime: Date
    /// externalID → 本地 uuid（来自 todoMap）
    let uuidByExternal: [String: String]
    /// 本地 uuid → 待办快照
    let localTodos: [String: TodoExportItem]
}

struct ReminderCompletionRow {
    let uuid: String
    let isDone: Bool
    let completionDate: Date?
}

struct NewReminderRow {
    let extID: String
    let title: String
    let isCompleted: Bool
    let dueDate: Date?
}

struct ReminderImportOut {
    var completionRows: [ReminderCompletionRow] = []
    var newReminders: [NewReminderRow] = []
}

/// 导入侧：日历事件
struct EventImportIn {
    let knownExtIDs: Set<String>
    let deletedExtIDs: Set<String>
    let now: Date
    let windowStart: Date
    /// 本机同指纹记录（「标题|起止秒」→ 本地 uuid），映射丢失时接回映射用
    let localByFingerprint: [String: String]
}

struct EventImportInsert {
    let extID: String
    let title: String
    let start: Date
    let end: Date
}

struct EventRemap {
    let uuid: String
    let extID: String
}

struct EventImportOut {
    var inserts: [EventImportInsert] = []
    var remaps: [EventRemap] = []
}

/// 导出侧：时间记录快照
struct TimeEventExportItem {
    let uuid: String
    let title: String
    let start: Date
    let end: Date
}

struct EventExportIn {
    let items: [TimeEventExportItem]
    let eventMap: [String: String]
}

struct EventExportOut {
    var newMapEntries: [String: String] = [:]
    var staleMapKeys: [String] = []
    var updated = 0
    var created = 0
}

/// EventKit 重活儿执行器：专用串行队列 + 专属 EKEventStore。
///
/// EKEventStore 不是线程安全的，实例必须固定在一个队列上使用。全量同步里
/// 「1 万条记录逐条 event(withIdentifier:)」「几千条 save/commit」「日历 predicate
/// 全扫」都是昂贵的 XPC 调用，原实现放在主线程直接把 UI 拖死（模拟器上卡顿
/// 十分明显）。这里全部挪到本队列；主线程只传值快照、收值结果。
final class EventKitWorker: @unchecked Sendable {
    static let shared = EventKitWorker()

    private let queue = DispatchQueue(label: "lt.eventkit.worker", qos: .userInitiated)
    private let store = EKEventStore()
    /// App 导出的时间记录写进这个专用日历，导入时排除，避免自反馈繁殖
    private static let appCalendarTitle = "Lietae"

    private init() {}

    /// 在 worker 队列上同步执行并等待结果（EventKit 的同步 API 只能在这里跑）
    private func onQueue<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            queue.async {
                do { cont.resume(returning: try body()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: 待办导出

    /// 待办 → 系统提醒事项（只处理映射、新建与完成态回写；不碰 Core Data）
    func exportTodos(_ input: TodoExportIn) async throws -> TodoExportOut {
        try await onQueue {
            var out = TodoExportOut()
            for item in input.items {
                if let ext = input.todoMap[item.uuid] {
                    guard let r = self.store.calendarItem(withIdentifier: ext) as? EKReminder else {
                        // 系统侧已被删除：丢掉僵尸映射并按新待办重建，否则这条待办会永久静默失联
                        out.staleMapKeys.append(item.uuid)
                        if let createdID = self.createReminder(item) {
                            out.newMapEntries[item.uuid] = createdID
                            out.created += 1
                        }
                        continue
                    }
                    // 循环待办的完成态走 lastDoneDate、isDone 恒 false，而 EventKit 只有
                    // isCompleted 一个布尔通道：回写就会把用户在「提醒事项」里勾掉的完成状态
                    // 每次同步都抹回未完成。所以循环待办只建提醒、不回写完成态。
                    guard !item.isRepeating else { continue }
                    if r.isCompleted != item.isDone {
                        // 只推本地比上次同步新的状态：系统侧刚被用户改过的（completionDate
                        // 晚于上次同步、本地没动）交给导入回流，别用旧本地值把它覆盖回去
                        guard (item.lastDoneDate ?? .distantPast) > input.lastSyncTime else { continue }
                        r.isCompleted = item.isDone
                        if item.isDone { r.completionDate = Date() } else { r.completionDate = nil }
                        // 必须落库：只改内存对象的话系统提醒永不更新，「导出 N 条」还会虚报
                        do {
                            try self.store.save(r, commit: true)
                            out.updated += 1
                        } catch {
                            NSLog("LT 回写提醒事项完成态失败：\(error)")
                        }
                    }
                } else if let createdID = self.createReminder(item) {
                    out.newMapEntries[item.uuid] = createdID
                    out.created += 1
                }
            }
            return out
        }
    }

    /// 在默认提醒列表里新建一条提醒并返回 externalID
    private func createReminder(_ item: TodoExportItem) -> String? {
        let r = EKReminder(eventStore: store)
        r.title = item.title
        if !item.isRepeating {
            r.isCompleted = item.isDone
            if item.isDone { r.completionDate = Date() }
        }
        if let due = item.dueDate {
            var comps: Set<Calendar.Component> = [.year, .month, .day]
            if due != LTData.startOfDay(due) { comps.formUnion([.hour, .minute]) }
            r.dueDateComponents = Calendar.current.dateComponents(comps, from: due)
        }
        r.calendar = store.defaultCalendarForNewReminders()
        do {
            try store.save(r, commit: true)
            return r.calendarItemIdentifier
        } catch {
            NSLog("LT 导出提醒事项失败：\(error)")
            return nil
        }
    }

    // MARK: 提醒事项导入

    /// 提醒事项 → 值差分（勾选回流行 + 需要新建的提醒行）。
    /// 注意：fetchReminders 只接受 store.predicateForReminders(in:) 造出来的谓词，
    /// 传 NSPredicate(value: true) 会直接抛 NSInvalidArgumentException 崩溃。
    func importReminders(_ input: ReminderImportIn) async -> ReminderImportOut {
        let reminders = await fetchAllReminderValues()
        var out = ReminderImportOut()
        for r in reminders {
            guard let uuid = input.uuidByExternal[r.extID],
                  let todo = input.localTodos[uuid],
                  !todo.isRepeating,
                  todo.isDone != r.isCompleted else { continue }
            // 本地自上次同步后改过（App 内勾/取消，toggleDone 记了时刻）就以本地为准——
            // 导出侧刚把本地新状态推上去了；只回流本地没动过的，否则离线勾选会被系统旧值抹掉
            guard (todo.lastDoneDate ?? .distantPast) <= input.lastSyncTime else { continue }
            out.completionRows.append(
                ReminderCompletionRow(uuid: uuid, isDone: r.isCompleted, completionDate: r.completionDate)
            )
        }
        for r in reminders where !input.knownExtIDs.contains(r.extID)
            && !input.deletedExtIDs.contains(r.extID) {
            var due: Date?
            if let comps = r.dueDateComponents { due = Calendar.current.date(from: comps) }
            out.newReminders.append(
                NewReminderRow(extID: r.extID, title: r.title ?? "无标题", isCompleted: r.isCompleted, dueDate: due)
            )
        }
        return out
    }

    private struct ReminderValue {
        let extID: String
        let title: String?
        let isCompleted: Bool
        let completionDate: Date?
        let dueDateComponents: DateComponents?
    }

    /// 全量读提醒（EventKit 异步 API，回调里把对象转成纯值立即返回）
    private func fetchAllReminderValues() async -> [ReminderValue] {
        await withCheckedContinuation { (cont: CheckedContinuation<[ReminderValue], Never>) in
            queue.async {
                let predicate = self.store.predicateForReminders(in: nil)
                self.store.fetchReminders(matching: predicate) { list in
                    let values = (list ?? []).map { r in
                        ReminderValue(
                            extID: r.calendarItemIdentifier,
                            title: r.title,
                            isCompleted: r.isCompleted,
                            completionDate: r.completionDate,
                            dueDateComponents: r.dueDateComponents
                        )
                    }
                    cont.resume(returning: values)
                }
            }
        }
    }

    // MARK: 日历事件导入

    /// 系统日历事件 → 值差分（新插入行 + 指纹接回行）
    func importEvents(_ input: EventImportIn) async throws -> EventImportOut {
        try await onQueue {
            var out = EventImportOut()
            let predicate = self.store.predicateForEvents(
                withStart: input.windowStart, end: input.now,
                // 排除 App 自己的导出日历，否则导出过的记录会被原样导回来（自反馈繁殖）
                calendars: self.store.calendars(for: .event).filter { $0.title != Self.appCalendarTitle }
            )
            let events = self.store.events(matching: predicate)
            for e in events where !input.knownExtIDs.contains(e.eventIdentifier)
                && !input.deletedExtIDs.contains(e.eventIdentifier) {
                guard let start = e.startDate, let end = e.endDate else { continue }
                // 跳过全天事件（节假日/生日导进来就是一堆 24 小时未分类记录，
                // 统计时长直接炸）；只导入已经结束的（未来日程会污染「今天/本周」统计）
                guard !e.isAllDay, end <= input.now, end > start else { continue }
                // 跨窗口的长事件（出差/旅行）predicate 会整段返回，按 90 天边界裁掉前半段，
                // 否则一条「100 天前开始、昨天结束」的事件会把统计整段拉长
                let clampedStart = max(start, input.windowStart)
                let fingerprint = "\(e.title ?? "无标题")|\(Int(clampedStart.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))"
                if let uuid = input.localByFingerprint[fingerprint] {
                    // 已有同指纹的本地记录：只接回映射，不重复建
                    out.remaps.append(EventRemap(uuid: uuid, extID: e.eventIdentifier))
                    continue
                }
                out.inserts.append(
                    EventImportInsert(
                        extID: e.eventIdentifier,
                        title: e.title ?? "无标题",
                        start: clampedStart,
                        end: end
                    )
                )
            }
            return out
        }
    }

    // MARK: 日历事件导出

    /// 时间记录 → 系统日历（写进「Lietae」专用日历），逐条比对/更新/新建，末尾统一 commit
    func exportEvents(_ input: EventExportIn) async throws -> EventExportOut {
        try await onQueue {
            var out = EventExportOut()
            guard !input.items.isEmpty else { return out }
            // 建不出专用日历时宁可整批跳过（落到默认日历会被导入侧再吃回来，形成自我繁殖）
            guard let cal = self.appCalendar() else {
                NSLog("LT 无专用日历可写，跳过导出事件")
                return out
            }

            // 专用日历里已有的事件（标题+起止时间的指纹）：映射表是 UserDefaults，
            // 重装 App / 清数据后会整个丢失，没有这层去重就会把同一批记录再导出成重复事件。
            let earliest = input.items.map(\.start).min() ?? Date().addingTimeInterval(-86400 * 365)
            let existing = self.existingAppEvents(from: earliest, calendar: cal)

            var changed = 0
            for item in input.items {
                // 已导出过：跟随 App 侧的标题/时间改动（删除不联动，属已知单向限制）
                if let ext = input.eventMap[item.uuid] {
                    guard let existed = self.store.event(withIdentifier: ext) else {
                        // 系统侧那条已没了：丢僵尸映射，下次同步按新记录重建
                        out.staleMapKeys.append(item.uuid)
                        continue
                    }
                    // 只比到 0.5 秒：Core Data 存的是 Double，EventKit 侧时间有亚秒/取整差异，
                    // 用精确 == 比较会每次同步都判定「变了」，于是每次自动同步都白写一遍
                    let titleChanged = existed.title != item.title
                    let startChanged = abs((existed.startDate ?? .distantPast).timeIntervalSince(item.start)) > 0.5
                    let endChanged = abs((existed.endDate ?? .distantPast).timeIntervalSince(item.end)) > 0.5
                    if titleChanged || startChanged || endChanged {
                        existed.title = item.title
                        existed.startDate = item.start
                        existed.endDate = item.end
                        do {
                            try self.store.save(existed, span: .thisEvent, commit: false)
                            out.updated += 1
                            changed += 1
                        } catch {
                            NSLog("LT 更新日历事件失败：\(error)")
                        }
                    }
                    continue
                }

                // 映射丢了但专用日历里已经有同一条（重装/清数据后）：接回映射，不重复创建
                if let existedID = existing[Self.eventFingerprint(title: item.title, start: item.start, end: item.end)] {
                    out.newMapEntries[item.uuid] = existedID
                    continue
                }

                let e = EKEvent(eventStore: self.store)
                e.title = item.title
                e.startDate = item.start
                e.endDate = item.end
                e.calendar = cal
                do {
                    // commit:false + 末尾一次 commit：几千条历史时逐条 commit 会把同步拖死
                    try self.store.save(e, span: .thisEvent, commit: false)
                    out.newMapEntries[item.uuid] = e.eventIdentifier
                    out.created += 1
                    changed += 1
                } catch {
                    NSLog("LT 导出日历事件失败：\(error)")
                }
            }
            if changed > 0 {
                do { try self.store.commit() } catch { NSLog("LT 提交日历改动失败：\(error)") }
            }
            return out
        }
    }

    // MARK: 专用日历

    /// App 导出的时间记录写进这个专用日历，导入时再把它排除掉。
    /// 不加这层会出现**自反馈繁殖**：导出的记录下次同步被当成系统事件又导入一遍，
    /// 每条变成「带分类的原记录 + 未分类副本」两份（实测已复现）。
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

    /// 专用日历里已有事件去重用的指纹（标题 + 起止时刻）
    private static func eventFingerprint(title: String, start: Date, end: Date) -> String {
        "\(title)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))"
    }

    /// 专用日历里 [指纹: eventIdentifier]
    private func existingAppEvents(from: Date, calendar: EKCalendar) -> [String: String] {
        let predicate = store.predicateForEvents(
            withStart: from, end: Date().addingTimeInterval(86400), calendars: [calendar]
        )
        var result: [String: String] = [:]
        for e in store.events(matching: predicate) {
            guard let s = e.startDate, let en = e.endDate, let t = e.title else { continue }
            result[Self.eventFingerprint(title: t, start: s, end: en)] = e.eventIdentifier
        }
        return result
    }

    // MARK: 清空专用日历

    /// 清空「Lietae」专用日历里的全部事件；返回删除条数
    func purgeAppCalendarEvents() async throws -> Int {
        try await onQueue {
            guard let cal = self.appCalendar() else { return 0 }
            let from = Date().addingTimeInterval(-86400 * 365 * 10)
            let to = Date().addingTimeInterval(86400 * 365 * 2)
            let predicate = self.store.predicateForEvents(withStart: from, end: to, calendars: [cal])
            var removed = 0
            for e in self.store.events(matching: predicate) {
                do {
                    try self.store.remove(e, span: .thisEvent, commit: false)
                    removed += 1
                } catch {
                    NSLog("LT 删除专用日历事件失败：\(error)")
                }
            }
            if removed > 0 {
                do { try self.store.commit() } catch { NSLog("LT 提交删除失败：\(error)") }
            }
            return removed
        }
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
    @Environment(\.openURL) private var openURL
    @StateObject private var sync = EventKitSync.shared

    /// 同步总开关（与引擎的 ek.syncEnabled 同 key）：关掉即停用，授权状态保留
    @AppStorage("ek.syncEnabled") private var syncEnabled = true

    @State private var isSyncing = false

    var body: some View {
        Section {
            // 总开关：关掉即停用同步（自动/手动/勾选回写全停）；打开时把监听接回来
            Toggle(isOn: Binding(
                get: { syncEnabled },
                set: { on in
                    syncEnabled = on
                    if on { sync.attach(context: context) }
                }
            )) {
                Text("同步")
            }

            permissionRow(
                title: "日历",
                granted: sync.hasCalendarAccess,
                denied: sync.calendarDenied,
                status: sync.calendarStatusText
            ) {
                Task {
                    _ = await sync.requestCalendarAccess()
                }
            }

            // 提醒事项权限
            permissionRow(
                title: "提醒事项",
                granted: sync.hasReminderAccess,
                denied: sync.reminderDenied,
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
                Text("前台自动同步")
            }
            .disabled(!syncEnabled)

            // 手动同步
            Button {
                runSync()
            } label: {
                HStack {
                    // 动作行保持系统按钮蓝（用户拍板），整行可点
                    Text("立即同步")
                    Spacer()
                    if isSyncing {
                        ProgressView()
                    }
                }
            }
            .disabled(isSyncing || !syncEnabled)

            // 同步结果
            if let result = sync.lastResult {
                Text("上次同步：\(result)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("系统同步")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("关闭「同步」即停用：不再读写系统日历与提醒事项，授权状态保留。")
                Text("取消授权需进入系统设置的 Lietae 页面操作，点「取消授权」会打开系统设置。")
                Text("前台自动同步默认关闭，打开后系统库一有变动就实时跟进；平时可点「立即同步」手动同步。")
                Text("时间记录将导出到「Lietae」专用日历，App 内改时间会跟随更新、删除不会联动；系统日历里非全天且已结束的日程可导入为记录（全天事件和未来日程不导入）。")
            }
        }
        // 进入设置页时重读一次系统授权，并接上实时同步（监听系统库变更）
        .onAppear {
            sync.refreshAccess()
            sync.attach(context: context)
        }
    }

    /// 权限行：标题黑色；行尾恒有交互按钮——已授权「取消授权」/未授权「去开启」。
    /// 行本身不是按钮——List 里 Button 会把整行强制染蓝（显式样式压不住，实测 iOS 26），
    /// 交互收在右侧 borderless 按钮上。iOS 不允许 App 内撤销授权：取消授权、被拒后重开
    /// 都只能跳系统设置改；未请求过的「去开启」在 App 内弹系统授权窗。
    private func permissionRow(
        title: String, granted: Bool, denied: Bool, status: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(status)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button(granted ? "取消授权" : "去开启") {
                if granted || denied { openSystemSettings() } else { action() }
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
        }
    }

    private func openSystemSettings() {
        // iOS 26 行为变更：app-settings: 深链落在设置主页而非本 App 页面
        // （openSettingsURLString / openNotificationSettingsURLString / app-settings:bundleId 实测皆然，26.3 模拟器三次复现）。
        // 不再折腾深链：按钮只负责打开系统设置，具体路径靠 footer 文案引导。
        #if os(macOS)
        // Mac 上直接落到「隐私与安全性 › 日历/提醒事项」，省一层找路
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
        #else
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
        #endif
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
