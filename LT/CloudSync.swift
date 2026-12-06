import CoreData
import CryptoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - iCloud Drive 数据同步（文件中转方案）
//
// 免费开发者账号拿不到 iCloud entitlement（NSPersistentCloudKitContainer / iCloud 文档容器
// 在签名阶段就会失败），所以走「文件 App 中转」：
// - 用户用系统文件选择器授权一个 iCloud Drive 文件夹（持久 security-scoped 书签存 UserDefaults）；
// - Lietae 在其中创建「Lietae数据同步」数据保存文件夹，维护一份全量 JSON 快照
//   （结构同 BackupDocument，可直接当备份导入，多一台设备可手动救急）；
// - 本机每次保存后约 1 秒防抖写入（「修改后立刻同步」）；文件的上传下载由 iCloud Drive
//   自行调度，蜂窝 / Wi-Fi 都会传，App 侧不需要任何网络权限与 entitlement；
// - 启动、回前台、每 30 秒（.default mode，滚动期间不触发）、NSFilePresenter 文件变更、
//   手动按钮 → 拉取合并；
// - 三方合并：本地 vs 云端，基准 = 上次同步成功时的快照（App Support 缓存），
//   逐条按 updatedAt 新者胜（同秒并列按 id 字典序打破，两端收敛同一胜者）；
//   基准里有、云端没了且本地未动过的记录判定为「远端删除」；
// - 本地删除记墓碑（id → 删除时刻，App Support/CloudSyncTombstones.json，48 小时滚动过期）：
//   远端旧快照不会把已删记录复活；墓碑早于远端行的 updatedAt（删除后远端又编辑）则远端编辑胜；
// - 合并、全量导出、JSON 编码、哈希全部在后台 context / IO 队列执行，主线程只做调度。

// MARK: - 文件 IO（全部走串行 IO 队列；读写都过 NSFileCoordinator）

enum CloudSyncFileIO {
    /// 协调读：file provider（iCloud Drive）写一半 / 下载一半时协调会等待，读到的必然是完整文件
    static func readCoordinated(at url: URL) -> Data? {
        var data: Data?
        var coordError: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
            data = try? Data(contentsOf: readURL)
        }
        if let coordError { NSLog("LT 云同步协调读失败：\(coordError)") }
        return data
    }

    /// 协调写：.forReplacing 告知 file provider 这是一次整文件替换（写完即触发上传）；
    /// Data.write(.atomic) 先写同目录临时文件再原子换名，读端永远不会看到半个文件。
    /// - 传入自己的 presenter（NSFileCoordinator(filePresenter:)）：自己的写不通知自己，防回环；
    /// - 闭包内 throw 不会传到 coordinate 之外：写错误必须用闭包外变量捕获后显式外抛，
    ///   否则写失败被吞、同步「看起来成功」。
    static func writeCoordinated(_ data: Data, to url: URL, presenter: NSFilePresenter? = nil) throws {
        // 数据保存子目录可能被用户误删过：每次写前补建（只补「Lietae数据同步」子目录）
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        var coordError: NSError?
        var writeError: Error?
        // 每次写操作新建 coordinator（coordinator 不应跨操作复用）
        let coordinator = presenter.map { NSFileCoordinator(filePresenter: $0) } ?? NSFileCoordinator()
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { writeURL in
            do {
                try data.write(to: writeURL, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let writeError { throw writeError }
        if let coordError { throw coordError }
    }

    /// 未下载预检（修复7）：iCloud Drive 里未落地的占位文件，协调读会阻塞 IO 队列数分钟。
    /// 是 ubiquitous 且未下载 → 触发系统下载并返回 false（本轮跳过该份，等下载完再来）；
    /// 其余情况（本地文件 / 已下载）返回 true。
    static func ensureDownloaded(_ url: URL) -> Bool {
        // iOS 上 ubiquitous 下载态只能查 NSURLUbiquitousItemDownloadingStatusKey
        // （.isDownloadedKey / .ubiquitousItemIsDownloadedKey 都是 macOS 专属）
        guard let values = try? url.resourceValues(
            forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        ) else {
            return true
        }
        guard values.isUbiquitousItem == true else { return true }
        switch values.ubiquitousItemDownloadingStatus {
        case .downloaded, .current:
            return true
        default:
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            NSLog("LT 云同步：iCloud 文件尚未下载，已请求下载，本轮跳过：\(url.lastPathComponent)")
            return false
        }
    }

    /// 同步目录里的候选快照：主文件 + iCloud 冲突副本（「lietae-sync 2.json」之类）。
    /// 归档副本前缀 resolved- 不匹配，天然出局。
    static func listCandidates(in dir: URL) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names
            .filter { $0.hasPrefix("lietae-sync") && $0.hasSuffix(".json") }
            .map { dir.appendingPathComponent($0) }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 文件变更监听（NSFilePresenter）

/// 监视同步文件的「他方修改」：另一台设备写完、iCloud Drive 把新版本拉到本机落地时触发。
/// 回调在任意后台队列，内部切回主线程。自己协调写文件是否也会触发：由
/// pullIfChanged 的内容哈希比对兜底（相等即跳过），不会形成回环。
final class CloudSyncFilePresenter: NSObject, NSFilePresenter {
    private let url: URL
    private let onChange: @MainActor () -> Void
    /// presenter 回调队列：专用串行队列（官方注解：直接回主队列容易死锁）
    private let callbackQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.name = "cloudsync.presenter"
        return q
    }()

    init(url: URL, onChange: @escaping @MainActor () -> Void) {
        self.url = url
        self.onChange = onChange
        super.init()
    }

    var presentedItemURL: URL? { url }
    var presentedItemOperationQueue: OperationQueue { callbackQueue }

    func presentedItemDidChange() {
        Task { @MainActor in onChange() }
    }
}

// MARK: - 合并统计

/// 三方合并的逐项计数。tombstoned / clockSkew 为新增维度；add() 供多份候选依次合并时累加。
struct MergeStats {
    var inserted = 0
    var updated = 0
    var remoteDeleted = 0
    var deduped = 0
    /// 墓碑拦截：远端想插入、但本地删除墓碑胜出而跳过的行数
    var tombstoned = 0
    /// 远端行 updatedAt 领先本机时钟超过 10 分钟 → 疑似设备时间不准
    var clockSkew = false
    var total: Int { inserted + updated + remoteDeleted + deduped + tombstoned }

    /// 修复6：多份候选（含 iCloud 冲突副本）依次参与合并时逐份累加
    mutating func add(_ other: MergeStats) {
        inserted += other.inserted
        updated += other.updated
        remoteDeleted += other.remoteDeleted
        deduped += other.deduped
        tombstoned += other.tombstoned
        clockSkew = clockSkew || other.clockSkew
    }

    var describe: String {
        var parts: [String] = []
        if inserted > 0 { parts.append("新增 \(inserted)") }
        if updated > 0 { parts.append("更新 \(updated)") }
        if remoteDeleted > 0 { parts.append("删除 \(remoteDeleted)") }
        if deduped > 0 { parts.append("合并重复 \(deduped)") }
        if tombstoned > 0 { parts.append("拦截复活 \(tombstoned)") }
        return parts.joined(separator: " / ")
    }
}

// MARK: - 同步服务

@MainActor
final class CloudSync: NSObject, ObservableObject {
    static let shared = CloudSync()

    /// 合并远端数据 / 导入备份期间写进 context.userInfo，让 willSave 跳过打戳，
    /// 保留远端 / 备份自带的 updatedAt（否则本机时间恒新，远端修改永远判负）。
    /// nonisolated：willSave 跑在非隔离上下文，直接引用不加 await
    nonisolated static let stampBypassUserInfoKey = "cloudSync.bypassUpdatedAtStamp"

    /// 用户可见的「数据保存文件夹」名（建在用户选的文件夹里面）
    static let syncFolderName = "Lietae数据同步"
    static let syncFileName = "lietae-sync.json"

    // UserDefaults 键
    private static let enabledKey = "cloudSync.enabled"
    private static let bookmarkKey = "cloudSync.folderBookmark"
    private static let hashKey = "cloudSync.lastContentHash"
    private static let lastSyncKey = "cloudSync.lastSyncTime"
    private static let resultKey = "cloudSync.lastResult"

    // MARK: 状态（设置页观察）

    @Published private(set) var isEnabled = false
    @Published private(set) var hasFolder = false
    @Published private(set) var folderDisplayName: String?
    @Published private(set) var isSyncing = false
    @Published private(set) var lastSyncTime: Date?
    @Published private(set) var lastResult: String?
    @Published private(set) var lastError: String?

    // MARK: 内部

    private weak var context: NSManagedObjectContext?
    private var folderURL: URL?
    private var folderAccessGranted = false
    private var filePresenter: CloudSyncFilePresenter?
    private var pushWork: DispatchWorkItem?
    private var presenterDebounce: DispatchWorkItem?
    private var isMerging = false
    /// 同步周期运行中又有新触发（如刚好保存了数据）→ 结束后补一轮
    private var needsAnotherCycle = false
    /// 三方合并的基准：上次同步成功时的全量快照，磁盘缓存（App Support）重启不丢
    private var baseDoc: BackupDocument?
    private var lastContentHash: String?
    private let ioQueue = DispatchQueue(label: "cloudsync.io", qos: .userInitiated)
    private var saveObserver: NSObjectProtocol?
    /// 修复2：对象删除观察器（ObjectsDidChange），本地删除当场记墓碑
    private var deleteObserver: NSObjectProtocol?
    /// 修复2：删除墓碑 id → 删除时刻（本机删除的权威记录；同 id 再删覆盖更新）
    private var tombstones: [UUID: Date] = [:]
    private var tombstonesLoaded = false

    private override init() {
        let d = UserDefaults.standard
        isEnabled = d.bool(forKey: Self.enabledKey)
        hasFolder = d.data(forKey: Self.bookmarkKey) != nil
        lastSyncTime = (d.object(forKey: Self.lastSyncKey) as? Date)
        lastResult = d.string(forKey: Self.resultKey)
        lastContentHash = d.string(forKey: Self.hashKey)
    }

    deinit {
        if let o = saveObserver { NotificationCenter.default.removeObserver(o) }
        if let o = deleteObserver { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: 路径

    private var syncDirectoryURL: URL? {
        folderURL?.appendingPathComponent(Self.syncFolderName)
    }

    private var syncFileURL: URL? {
        syncDirectoryURL?.appendingPathComponent(Self.syncFileName)
    }

    private var baseCacheURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("CloudSyncBase.json")
    }

    /// 修复2：墓碑持久化文件（[String:Double]，uuidString → 时间戳）
    private var tombstoneCacheURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("CloudSyncTombstones.json")
    }

    // MARK: 启动接线

    /// App 启动时（CloudSyncLifecycle.onAppear）调用：恢复书签、注册保存/删除监听；
    /// 已启用则立刻跑一轮同步（「每次打开 App 自动更新数据」）
    func start(context: NSManagedObjectContext) {
        self.context = context
        if saveObserver == nil {
            saveObserver = NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextDidSave, object: context, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.schedulePush() }
            }
        }
        // 修复2：无条件注册对象级变更观察器——本地删除必须当场落账墓碑，
        // 否则下一轮合并会把已删记录从云端快照原样插回来（删除被确定性复活）。
        // id 必须在通知闭包内同步提取（被删对象随后可能被 reset / 失效，事后取不到），
        // 提取完再回主线程记墓碑。合并发生在后台 context，其删除会经
        // automaticallyMergesChangesFromParent 合并进 viewContext 触发本通知，同样被记录
        //（远端删除的行不该被旧副本复活，记墓碑正是想要的）。
        if deleteObserver == nil {
            deleteObserver = NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: .main
            ) { [weak self] note in
                guard let deleted = note.userInfo?[NSDeletedObjectsKey] as? Set<NSManagedObject>,
                      !deleted.isEmpty else { return }
                let ids = deleted.compactMap { $0.value(forKey: "id") as? UUID }
                guard !ids.isEmpty else { return }
                Task { @MainActor [weak self] in self?.recordTombstones(ids) }
            }
        }
        // 修复1自愈（尽力早做）：哈希丢了但基线快照还在 → 回填落盘。
        // 权威路径在 runSyncNow 开头（与首轮同步串行，无竞态）；此处先做只是提前一步。
        if lastContentHash == nil {
            Task { await healContentHashFromBaseline() }
        }
        if isEnabled { enableRuntime() }
    }

    // MARK: 启用 / 停用

    /// 首次启用 / 更换文件夹（fileImporter 选完调用，URL 自带本次安全作用域授权）
    func activate(pickedURL: URL) {
        var granted = false
        do {
            // 先取长期授权（书签），再建数据保存子目录；授权本类持有，启用期间不释放
            granted = pickedURL.startAccessingSecurityScopedResource()
            // start 返回 false = 作用域授权没拿到：与 enableRuntime 同一守卫口径，
            // 绝不静默继续（否则书签落盘、开关置真，后续所有文件 IO 静默失败）
            guard granted else {
                lastError = "无法获得文件夹访问权限，请重新选择文件夹"
                return
            }
            let bookmark = try pickedURL.bookmarkData()
            let dir = pickedURL.appendingPathComponent(Self.syncFolderName)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            stopFolderAccess()
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
            UserDefaults.standard.set(true, forKey: Self.enabledKey)
            folderURL = pickedURL
            folderAccessGranted = granted
            folderDisplayName = pickedURL.lastPathComponent
            hasFolder = true
            isEnabled = true
            lastError = nil
            installPresenter()
            Task { await runSyncNow(reason: "启用") }
        } catch {
            // 失败路径必须释放已 start 的安全作用域（成功路径才由本类持有到停用），
            // 否则反复换文件夹失败会累积作用域引用
            if granted { pickedURL.stopAccessingSecurityScopedResource() }
            lastError = "无法启用：\(error.localizedDescription)（可尝试重新选择文件夹）"
        }
    }

    /// 同步开关：停用只关运行时，书签与云端文件保留（停用 ≠ 删除）
    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on {
            enableRuntime()
        } else {
            disableRuntime()
            isEnabled = false
        }
    }

    private func enableRuntime() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            lastError = "尚未选择同步文件夹"
            return
        }
        do {
            var stale = false
            let url = try URL(
                resolvingBookmarkData: data, options: [],
                relativeTo: nil, bookmarkDataIsStale: &stale
            )
            stopFolderAccess()
            // start 返回 false = 隐式安全域已失效（书签文档语义「最晚到重启前有效」，设备重启后
            // 常见）：当正常分支处理，报错引导重选，绝不静默继续（否则后续文件 IO 全部失败）
            guard url.startAccessingSecurityScopedResource() else {
                folderURL = nil
                folderDisplayName = nil
                isEnabled = false
                lastError = "同步文件夹授权已失效（常见于设备重启后），请重新选择文件夹"
                return
            }
            folderAccessGranted = true
            folderURL = url
            folderDisplayName = url.lastPathComponent
            if stale, let fresh = try? url.bookmarkData() {
                // 书签过期但解析成功：换新的一颗，避免下次直接失效
                UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
            }
            isEnabled = true
            lastError = nil
            installPresenter()
            Task { await runSyncNow(reason: "启动") }
        } catch {
            isEnabled = false
            lastError = "同步文件夹访问失效（\(error.localizedDescription)），请到设置里重新选择"
        }
    }

    private func disableRuntime() {
        removePresenter()
        pushWork?.cancel(); pushWork = nil
        presenterDebounce?.cancel(); presenterDebounce = nil
        stopFolderAccess()
    }

    private func stopFolderAccess() {
        if folderAccessGranted, let url = folderURL {
            url.stopAccessingSecurityScopedResource()
        }
        folderAccessGranted = false
    }

    // MARK: 前后台

    func noteScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if isEnabled {
                // 回前台：重注 presenter（退后台时注销过，防 fileproviderd 协调读写死锁）+ 拉取
                installPresenter()
                Task { await pullIfChanged() }
            }
        case .inactive:
            // 修复11：下拉通知中心 / 进多任务切换器这类瞬时 inactive 不跑完整周期，
            // 也不动 presenter——真退后台（.background）才 flush，回前台（.active）才拉取
            break
        case .background:
            if isEnabled {
                // 先注销 presenter：App 带着活跃 presenter 进后台，其他进程（fileproviderd）
                // 对同一文件做协调读写可能死锁。防抖窗口里的本机改动立刻落盘。
                // 修复10：声明后台任务，争取 iOS 的几秒宽限把写盘做完，而不是被直接挂起
                removePresenter()
                pushWork?.cancel(); pushWork = nil
                presenterDebounce?.cancel(); presenterDebounce = nil
                let task = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
                Task {
                    await runSyncNow(reason: "进后台")
                    if task != .invalid {
                        UIApplication.shared.endBackgroundTask(task)
                    }
                }
            }
        @unknown default:
            break
        }
    }

    // MARK: 推送调度（本机保存后 ~1 秒写入）

    /// Core Data 每次保存后防抖 1 秒推送：连点勾选/连敲键盘合并成一次写文件。
    /// 走 runSyncNow（先拉后推），避免「只推不拉」把另一台设备刚推上来的数据覆盖掉。
    /// 修复3：guard 去掉 !isMerging——合并已挪到后台 context，runSyncNow 自身
    /// isSyncing → needsAnotherCycle 已能防重入（周期内触发的推送会在周期结束后补一轮）。
    private func schedulePush() {
        guard isEnabled, context != nil else { return }
        guard !isSyncing else {
            // 同步周期内落库的保存不能直接丢弃：标记补一轮（runSyncNow 的 defer 会看到并再跑），
            // 否则本轮的编辑最坏要等 30s 轮询 / 进后台 flush 才推
            needsAnotherCycle = true
            return
        }
        pushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in await self?.runSyncNow(reason: "推送") }
        }
        pushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    // MARK: NSFilePresenter

    private func installPresenter() {
        guard let fileURL = syncFileURL else { return }
        removePresenter()
        let presenter = CloudSyncFilePresenter(url: fileURL) { [weak self] in
            self?.presenterFired()
        }
        NSFileCoordinator.addFilePresenter(presenter)
        filePresenter = presenter
    }

    private func removePresenter() {
        if let p = filePresenter {
            NSFileCoordinator.removeFilePresenter(p)
            filePresenter = nil
        }
    }

    /// 文件变了（多数是 iCloud Drive 落地了另一台设备的修改；自己写的也可能到这）。
    /// 0.5 秒防抖吸收连续通知，随后 runSyncNow 的内容哈希比对会自动跳过无变化的情况
    private func presenterFired() {
        guard isEnabled else { return }
        presenterDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in await self?.pullIfChanged() }
        }
        presenterDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: IO（串行队列 + 协调读写）

    /// 读全部候选快照（主文件 + iCloud 冲突副本），按 (exportedAt, 文件名) 字典序升序返回。
    /// 返回 (entries, unreadable)：entries 里 doc = nil 表示该份读不出来（未下载完 / 损坏）。
    /// **读不出来绝不能当作「云端为空」**，否则下一步会用本机全量把云端覆盖掉 ——
    /// 调用方见 unreadable > 0 要跳过本轮（不推不合并）。
    /// 修复7：读之前先做未下载预检——iCloud 占位文件的协调读会阻塞 IO 队列数分钟，
    /// 未下载的触发系统下载后按「读不出来」处理（文案提示等待下载）。
    private func readRemoteCandidates() async -> (entries: [(url: URL, doc: BackupDocument?)], unreadable: Int) {
        guard let dir = syncDirectoryURL else { return ([], 0) }
        return await withCheckedContinuation { cont in
            ioQueue.async {
                let urls = CloudSyncFileIO.listCandidates(in: dir)
                var entries: [(url: URL, doc: BackupDocument?)] = []
                var unreadable = 0
                for u in urls {
                    guard CloudSyncFileIO.ensureDownloaded(u) else {
                        entries.append((u, nil))
                        unreadable += 1
                        continue
                    }
                    if let data = CloudSyncFileIO.readCoordinated(at: u),
                       let doc = try? DataTransfer.decode(data) {
                        entries.append((u, doc))
                    } else {
                        entries.append((u, nil))
                        unreadable += 1
                    }
                }
                // 修复5：候选定序（升序）——多副本依次合并时旧者先入、新者覆盖/删除，
                // 删除语义才不会被旧副本复活
                // 不变量：doc == nil 的条目仅用于 unreadable 计数，runSyncNow 见 unreadable > 0
                // 直接早退，nil doc 永不参与合并——distantPast 哨兵只为排序不崩。若未来移除
                // 早退守卫，坏文件会被排到最前参与定序并静默覆盖正常数据，先改这里再加守卫。
                entries.sort {
                    ($0.doc?.exportedAt ?? .distantPast, $0.url.lastPathComponent) <
                    ($1.doc?.exportedAt ?? .distantPast, $1.url.lastPathComponent)
                }
                cont.resume(returning: (entries, unreadable))
            }
        }
    }

    private func writeRemote(_ data: Data) async throws {
        guard let url = syncFileURL else { throw CloudSyncError.noFolder }
        // 传自己的 presenter：自己的写不通知自己（NSFileCoordinator(filePresenter:)），
        // 从根上避免「写 → 自己的 presentedItemDidChange → 拉取」回环
        let presenter = filePresenter
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ioQueue.async {
                do {
                    try CloudSyncFileIO.writeCoordinated(data, to: url, presenter: presenter)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 基线快照落盘：编码 + 写全在 ioQueue（修复3：编码不再占主线程）
    private func persistBase(_ doc: BackupDocument) {
        let url = baseCacheURL
        ioQueue.async {
            do {
                let data = try DataTransfer.encodeSyncDocument(doc)
                try data.write(to: url, options: .atomic)
            } catch {
                // 基线写盘失败不再无声（原 try? 吞掉）：哈希与基线自此不一致时，
                // 下一轮 runSyncNow 的「基线缺失 → 强制合并」自愈会重建基线
                NSLog("LT 云同步基线落盘失败：\(error)")
            }
        }
    }

    private func loadBase() async -> BackupDocument? {
        let url = baseCacheURL
        return await withCheckedContinuation { cont in
            ioQueue.async {
                if let data = try? Data(contentsOf: url),
                   let doc = try? DataTransfer.decode(data) {
                    cont.resume(returning: doc)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: 哈希（规范化 + ioQueue）

    /// 修复4：规范化哈希——exportedAt 归零 + 六张表各自按 id.uuidString 升序排序后
    /// 编码取 SHA256。行序不同（设备间快照生成顺序差异）不再造成「同内容不同哈希」，
    /// 否则「云端 == 上次已知 → 跳过合并」永久失效，每 30 秒白跑一轮合并。
    /// 所有哈希比较（拉取判定、推送判定、基线自愈）一律走它，且都在 ioQueue 上算。
    nonisolated static func normalizedHash(_ doc: BackupDocument) -> String? {
        var d = doc
        d.exportedAt = Date(timeIntervalSince1970: 0)
        d.categories.sort { $0.id.uuidString < $1.id.uuidString }
        d.events.sort { $0.id.uuidString < $1.id.uuidString }
        d.plans.sort { $0.id.uuidString < $1.id.uuidString }
        d.todos.sort { $0.id.uuidString < $1.id.uuidString }
        d.dailyNotes.sort { $0.id.uuidString < $1.id.uuidString }
        d.periodNotes.sort { $0.id.uuidString < $1.id.uuidString }
        guard let data = try? DataTransfer.encodeSyncDocument(d) else { return nil }
        return CloudSyncFileIO.sha256(data)
    }

    /// 哈希计算挪到 ioQueue（修复3+4：编码是 O(记录数) 的开销，万级数据不能在主线程算）
    private func computeHash(_ doc: BackupDocument) async -> String? {
        await withCheckedContinuation { cont in
            ioQueue.async {
                cont.resume(returning: CloudSync.normalizedHash(doc))
            }
        }
    }

    /// 一批候选的哈希，一次 ioQueue 往返算完（避免逐个 await 串行往返）
    private func computeHashes(_ docs: [BackupDocument]) async -> [String?] {
        await withCheckedContinuation { cont in
            ioQueue.async {
                cont.resume(returning: docs.map { CloudSync.normalizedHash($0) })
            }
        }
    }

    // MARK: 编码（ioQueue）

    /// 修复3：JSON 编码挪到 ioQueue（主线程只拿到现成 Data 去写）
    private func encodeOnIO(_ doc: BackupDocument) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            ioQueue.async {
                do {
                    cont.resume(returning: try DataTransfer.encodeSyncDocument(doc))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: 墓碑（修复2）

    /// 记墓碑：同 id 覆盖更新（再删一次以最新时刻为准）。
    /// 内存即时更新；磁盘走 ioQueue 上的读-改-写合并（串行队列保证与并发加载/过期重写不互相覆盖）。
    private func recordTombstones(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let now = Date()
        for id in ids { tombstones[id] = now }
        let url = tombstoneCacheURL
        let stamp = now.timeIntervalSince1970
        ioQueue.async {
            var raw: [String: Double] = [:]
            if let data = try? Data(contentsOf: url),
               let existing = try? JSONDecoder().decode([String: Double].self, from: data) {
                raw = existing
            }
            for id in ids { raw[id.uuidString] = stamp }
            if let data = try? JSONEncoder().encode(raw) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// 墓碑懒加载（一次）：ioQueue 读盘 → 回主线程合并进内存。
    /// 只在 runSyncNow 开头 await 调用（唯一消费方，isSyncing 串行化，无加载/合并竞态）。
    private func ensureTombstonesLoaded() async {
        guard !tombstonesLoaded else { return }
        tombstonesLoaded = true
        let url = tombstoneCacheURL
        let map = await withCheckedContinuation { cont in
            ioQueue.async {
                var m: [UUID: Date] = [:]
                if let data = try? Data(contentsOf: url),
                   let raw = try? JSONDecoder().decode([String: Double].self, from: data) {
                    for (k, v) in raw {
                        if let id = UUID(uuidString: k) { m[id] = Date(timeIntervalSince1970: v) }
                    }
                }
                cont.resume(returning: m)
            }
        }
        // 只补空键：加载期间若有新删除落进内存，保留内存值（它的磁盘写已排队）
        for (k, v) in map where tombstones[k] == nil {
            tombstones[k] = v
        }
    }

    /// 修复2：墓碑 48 小时滚动过期——推送成功 ≠ iCloud 已上传 ≠ 对端已拉取，所以不在推送后清空；
    /// 只把 48 小时前的旧条目滚动清掉（正常传播链路远短于 48h），有变化才重写文件。
    private func expireTombstones() {
        guard tombstonesLoaded, !tombstones.isEmpty else { return }
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        let before = tombstones.count
        tombstones = tombstones.filter { $0.value >= cutoff }
        guard tombstones.count != before else { return }
        persistTombstonesSnapshot(tombstones)
    }

    private func persistTombstonesSnapshot(_ map: [UUID: Date]) {
        let url = tombstoneCacheURL
        let raw = Dictionary(
            uniqueKeysWithValues: map.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) }
        )
        ioQueue.async {
            if let data = try? JSONEncoder().encode(raw) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// 修复1：lastContentHash 旧版本从不落盘 → 升级/重启后丢失的自愈。
    /// 基线快照还在而哈希是 nil：用基线的规范化哈希回填并落盘。
    /// 没有它，冷启动每轮都判「云端 ≠ 上次已知」→ 无条件合并 → 未推送的本地删除被确定性复活。
    private func healContentHashFromBaseline() async {
        guard lastContentHash == nil else { return }
        guard let base = await loadBase() else { return }
        guard let h = await computeHash(base) else { return }
        lastContentHash = h
        UserDefaults.standard.set(h, forKey: Self.hashKey)
        if baseDoc == nil { baseDoc = base }
        NSLog("LT 云同步自愈：基线快照在而内容哈希缺失，已回填落盘")
    }

    // MARK: 同步主流程

    func pullIfChanged() async {
        await runSyncNow(reason: "检查更新")
    }

    /// 一个同步周期：拉取（读全部候选快照 → 三方合并）→ 推送（全量写文件）。
    /// 所有触发路径统一进这里，保证「先拉后推」，不会只用本机数据覆盖云端
    func runSyncNow(reason: String) async {
        guard isEnabled, context != nil else { return }
        guard !isSyncing else { needsAnotherCycle = true; return }
        isSyncing = true
        defer {
            expireTombstones()  // 修复2：48h 滚动过期（含早退路径，每轮收尾都过滤一次）
            isSyncing = false
            if needsAnotherCycle {
                needsAnotherCycle = false
                Task { await runSyncNow(reason: "补一轮") }
            }
        }
        do {
            await ensureTombstonesLoaded()
            if baseDoc == nil { baseDoc = await loadBase() }

            // 修复1（权威自愈路径）：哈希丢了但基线在 → 回填落盘。
            // 必须在「云端内容是否异于上次已知」判定之前完成，否则冷启动无条件合并。
            if lastContentHash == nil, let base = baseDoc, let h = await computeHash(base) {
                lastContentHash = h
                UserDefaults.standard.set(h, forKey: Self.hashKey)
                NSLog("LT 云同步自愈：基线快照在而内容哈希缺失，已回填落盘")
            }

            // 1) 拉取：读全部候选（主文件 + iCloud 冲突副本），按 (exportedAt, 文件名) 升序。
            //    有候选读不出来（未下载完 / 损坏）→ 本轮直接放弃：
            //    「读不出来」绝不能当「云端为空」，否则本机全量一推就把云端覆盖了
            let (entries, unreadable) = await readRemoteCandidates()
            if unreadable > 0 {
                lastSyncTime = Date()
                let msg = "云端同步文件暂时无法读取（\(unreadable)/\(entries.count) 份，可能仍在下载或已损坏），本轮跳过；若持续出现，请在文件 App 里检查「Lietae数据同步」文件夹"
                lastError = msg
                UserDefaults.standard.set(lastSyncTime, forKey: Self.lastSyncKey)
                NSLog("LT 云同步[\(reason)] \(msg)")
                return
            }

            // 2) 合并：任一可读候选的规范化哈希异于上次已知状态（哈希相等 = 就是我们写出去的那份）
            //    → 全部可读候选依次参与三方合并（修复6：冲突副本只取一份会丢另一份的增量）。
            //    合并、导出都在后台 context 上跑（修复3），主线程不落库不编码不算哈希。
            let readableDocs = entries.compactMap { $0.doc }
            var stats: MergeStats?
            if !readableDocs.isEmpty {
                let hashes = await computeHashes(readableDocs)
                // 基线缺失（CloudSyncBase.json 丢失/损坏）也强制合并一轮：合并后的
                // 推送 / 认基线分支都会重建基线，避免「哈希在、基线丢」的静默退化态
                // （该状态下远端删除因无 base 永不传播）
                let needMerge = lastContentHash == nil
                    || baseDoc == nil
                    || hashes.contains { $0 == nil || $0 != lastContentHash }
                if needMerge {
                    stats = try await applyMergeOnBackground(readableDocs, base: baseDoc)
                }
            }

            // 3) 推送：本机全量快照（合并后的最终状态）
            let doc = try await makeDocumentOnBackground()
            let h = await computeHash(doc) ?? UUID().uuidString
            // 主文件（url == syncFileURL）优先当「云端代表」；主文件不可读时取排序第一份
            let primaryDoc = entries.first { $0.url == syncFileURL }?.doc ?? readableDocs.first
            var didPush = false
            var adopted = false
            if h == lastContentHash, baseDoc != nil {
                // 本机无变化且基线健在：不写文件（基线缺失时落到下面分支借机重建）
            } else if let primaryDoc, let ph = await computeHash(primaryDoc), ph == h {
                // 纯拉取场景：本机内容已与云端一致，直接认作基线，不回写（省一次上传）
                lastContentHash = h
                UserDefaults.standard.set(h, forKey: Self.hashKey)
                baseDoc = doc
                persistBase(doc)
                adopted = true
            } else {
                let data = try await encodeOnIO(doc)
                try await writeRemote(data)
                lastContentHash = h
                UserDefaults.standard.set(h, forKey: Self.hashKey)
                baseDoc = doc
                persistBase(doc)
                didPush = true
            }

            // 修复6：推送成功 / 认基线后，非主文件（iCloud 冲突副本）改名归档。
            // 认基线分支同样安全：本机 == 主文件内容 ⇒ 副本数据 ⊆ 主文件（否则本机必 ⊋ 主文件，
            // 走的是推送分支），归档不丢数据；且避免副本每轮重复参与合并。
            // resolved- 前缀不匹配 lietae-sync，不再入选候选。
            if didPush || adopted {
                await archiveConflictCopies(entries)
            }

            // 4) 状态落盘（重启后设置页仍能看到上次结果）
            lastSyncTime = Date()
            let d = UserDefaults.standard
            d.set(lastSyncTime, forKey: Self.lastSyncKey)
            var parts: [String] = []
            if let stats, stats.total > 0 { parts.append("拉取合并：\(stats.describe)") }
            if didPush { parts.append("已推送本机数据") }
            if parts.isEmpty { parts.append("云端与本机一致") }
            if entries.count > 1, didPush || adopted {
                // 修复6：只在确有多份且已归档时提一句，不再每轮刷「请手动清理」警告
                parts.append("检测到 \(entries.count) 份快照（含 iCloud 冲突副本），已全部合并并归档旧副本")
            }
            if let stats, stats.clockSkew {
                // 修复13：远端时钟偏差告警
                parts.append("检测到远端时钟偏差，请检查设备时间")
            }
            let text = parts.joined(separator: " · ")
            lastResult = text
            d.set(text, forKey: Self.resultKey)
            lastError = nil
            NSLog("LT 云同步[\(reason)] 完成：\(text)")
        } catch {
            lastError = "同步失败：\(error.localizedDescription)"
            lastSyncTime = Date()
            UserDefaults.standard.set(lastSyncTime, forKey: Self.lastSyncKey)
            NSLog("LT 云同步[\(reason)] 失败：\(error)")
        }
    }

    // MARK: 后台合并 / 导出 / 归档（修复3：全部离开主线程）

    /// 修复3：多份候选在同一个后台 context 上依次三方合并，一次 save、失败整体 rollback。
    /// - mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy：内存对象胜，避免与 store 状态冲突；
    /// - userInfo 放 stampBypassUserInfoKey：willSave 跳过打戳，保留远端 updatedAt；
    /// - isMerging 标志仍在主线程 set/clear 包住整个 await（真实合并窗口的标志）。
    private func applyMergeOnBackground(_ remotes: [BackupDocument], base: BackupDocument?) async throws -> MergeStats {
        guard let context = context else { throw CloudSyncError.noContext }
        let tombstoneSnapshot = tombstones
        // container 拥有 coordinator，从 context 反向拿不到 NSPersistentContainer —— 用传统
        // privateQueue context 挂同一 coordinator 创建；viewContext 的
        // automaticallyMergesChangesFromParent 按 coordinator 配对，后台 save 照样自动回灌
        let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        bg.persistentStoreCoordinator = context.persistentStoreCoordinator
        bg.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        bg.userInfo[Self.stampBypassUserInfoKey] = true
        isMerging = true
        defer { isMerging = false }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<MergeStats, Error>) in
            bg.perform {
                var total = MergeStats()
                do {
                    for remote in remotes {
                        // 原逐实体合并逻辑（nonisolated static，无 save——save 统一在外层）
                        total.add(try CloudSync.mergeDocuments(
                            remote: remote, base: base, tombstones: tombstoneSnapshot, context: bg
                        ))
                    }
                    // 全部候选一次落库：任一份失败 / save 失败都走同一个 catch 整体 rollback，
                    // 半截状态绝不落库（沿用 replaceAll 的口径）
                    try bg.save()
                    cont.resume(returning: total)
                } catch {
                    bg.rollback()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 修复3：全量导出（六表全 fetch）也挪到后台 context——主线程只收结果
    private func makeDocumentOnBackground() async throws -> BackupDocument {
        guard let context = context else { throw CloudSyncError.noContext }
        let bg = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        bg.persistentStoreCoordinator = context.persistentStoreCoordinator
        bg.userInfo[Self.stampBypassUserInfoKey] = true
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<BackupDocument, Error>) in
            bg.perform {
                do {
                    cont.resume(returning: try DataTransfer.makeDocument(context: bg))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 修复6：把非主文件在 ioQueue 上 moveItem 改名为 resolved-<时间戳>-<原名>。
    /// 前缀不匹配 lietae-sync → 不再入选候选；用户仍能在文件 App 里找到归档副本。
    private func archiveConflictCopies(_ entries: [(url: URL, doc: BackupDocument?)]) async {
        guard let dir = syncDirectoryURL else { return }
        let others = entries.map(\.url).filter { $0 != syncFileURL }
        guard !others.isEmpty else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                let fm = FileManager.default
                for src in others {
                    let dst = dir.appendingPathComponent("resolved-\(stamp)-\(src.lastPathComponent)")
                    // 协调移动（与读/写同口径）：fileproviderd 正在对该文件上传/替换时，
                    // 裸 moveItem 可能失败或把半更新状态搬走
                    var coordErr: NSError?
                    NSFileCoordinator().coordinate(writingItemAt: src, options: .forMoving, error: &coordErr) { src in
                        do {
                            try fm.moveItem(at: src, to: dst)
                        } catch {
                            NSLog("LT 云同步归档冲突副本失败：\(error)")
                        }
                    }
                    if let e = coordErr {
                        NSLog("LT 云同步归档冲突副本协调失败：\(e)")
                    }
                }
                cont.resume()
            }
        }
    }

    // MARK: 三方合并核心

    /// 修复5：并列打破规则（设备无关，两端收敛同一胜者）。
    /// 时间戳（秒粒度，见 secs）不同 → 新者胜；同秒并列 → id.uuidString 字典序大者胜
    /// （rId 是非可选的远端 id；lId 缺失按 "" 参与比较）。
    /// 同一行（同 id）同秒真平局：返回 false（两端各保本地版本）——该行内容分歧保留到
    /// 下一次任一端编辑它时自然收敛；跨设备亚秒先后本就不可观测，属已文档化残差。
    nonisolated static func remoteWins(rTs: Date?, rId: UUID, lTs: Date?, lId: UUID?) -> Bool {
        let rs = secs(rTs)
        let ls = secs(lTs)
        if rs != ls { return rs > ls }
        if rId != lId { return rId.uuidString > (lId?.uuidString ?? "") }
        return false
    }

    /// 时间戳统一秒粒度：JSON 通道（iso8601）只有整秒精度，本机打戳却是亚秒——
    /// 直接比较会让「本机最后编辑过且已进基线的行」（本地 .5 vs 基线截断 .0）恒判「动过」，
    /// 远端删除永不落地、墓碑过期后删除被彻底复活。所有跨源比较（LWW / 六表删除分支 /
    /// 墓碑裁决 / 去重 keeper / clockSkew）一律经这里归一到整秒；同秒并列交给 id tie-break。
    nonisolated static func secs(_ d: Date?) -> TimeInterval {
        (d ?? .distantPast).timeIntervalSince1970.rounded(.down)
    }

    /// 三方合并核心（修复3：从主线程 applyMerge 迁来并改为 nonisolated static，
    /// 供后台 context 的 bg.perform 调用；去掉 save——由 applyMergeOnBackground 统一落库）。
    /// remote = 一份云端候选快照；base = 上次同步成功时的快照（nil = 首次同步）；
    /// tombstones = 本地删除墓碑（修复2：插入分支先查墓碑）。
    /// - 云端有、本机无：先查墓碑——墓碑时刻 ≥ 行 updatedAt → 删除胜出，跳过插入（tombstoned）；
    ///   墓碑早于行 updatedAt（删除后远端又改过）→ 远端编辑胜，照常插入；
    /// - 两边都有：remoteWins 判胜（修复5），远端胜则应用并保留其时间戳；
    /// - base 有、云端无 → 远端删除：本机未动过（≤ base 时间戳）则删、动过则保留（下轮推送带上去）；
    /// - base 无、云端无、本机有 → 本机新建，保留；
    /// - 修复13：远端行 updatedAt 领先本机时钟 600 秒以上 → stats.clockSkew，结果文案告警；
    /// - 去重（自然键实体）：修复9 键不再过 startOfDay / ?? Date()（时区相关 + 非确定键）；
    ///   修复5 keeper 按 (updatedAt, id) 元组取最大；修复8 空字段回填需 base 里
    ///   keeper 同 id 同字段也为空 / 无记录（防止静默撤销用户的清空）。
    /// 已知残留（自用可接受）：本机经由「云合并」删除的对象不会同步删系统日历/提醒事项里的
    /// 对应条目（EventKit 同步默认关，且另一台的 EventKit 墓碑会拦住复活链路）。
    nonisolated static func mergeDocuments(
        remote: BackupDocument,
        base: BackupDocument?,
        tombstones: [UUID: Date],
        context: NSManagedObjectContext
    ) throws -> MergeStats {
        var stats = MergeStats()
        let now = Date()
        let nowSecs = now.timeIntervalSince1970
        // 跨源比较统一秒粒度（见 CloudSync.secs）：本地亚秒戳 vs JSON/基线整秒戳的
        // 精度不对称会让删除分支误判「动过」。clockSkew 仍以秒阈值比较。
        func ts(_ d: Date?) -> TimeInterval { CloudSync.secs(d) }

        // —— TimeCategory ——
        var catLocal: [UUID: TimeCategory] = [:]
        for c in (try context.fetch(NSFetchRequest<TimeCategory>(entityName: "TimeCategory"))) {
            if let id = c.id { catLocal[id] = c }
        }
        var catRemote: [UUID: BackupCategory] = [:]
        for r in remote.categories { catRemote[r.id] = r }
        var catBase: [UUID: BackupCategory] = [:]
        for b in base?.categories ?? [] { catBase[b.id] = b }
        // parent 接线白名单：只有「远端胜出（字段已按远端覆盖）」或「新插入」的行，
        // 第二遍才允许用远端 parentId 接线。本机胜出的行整行保留（含 parent 关系）——
        // 否则离线冲突时用户在本机把分类移到新父级后，parent 仍被旧远端值回滚并反推上云。
        var remoteWonCats: Set<UUID> = []

        for rid in catRemote.keys {
            let r = catRemote[rid]!
            if ts(r.updatedAt) > nowSecs + 600 { stats.clockSkew = true }
            if let local = catLocal[rid] {
                if remoteWins(rTs: r.updatedAt, rId: rid, lTs: local.updatedAt, lId: local.id) {
                    local.name = r.name
                    local.colorHex = r.colorHex
                    local.icon = r.icon
                    local.isArchived = r.isArchived
                    local.order = Int32(clamping: r.order)
                    local.dailyTarget = Int32(clamping: r.dailyTarget)
                    local.updatedAt = r.updatedAt
                    remoteWonCats.insert(rid)
                    stats.updated += 1
                }
            } else if let t = tombstones[rid], ts(t) >= ts(r.updatedAt) {
                // 修复2：本地删除未被远端更新覆盖 → 不复活
                stats.tombstoned += 1
            } else {
                let c = TimeCategory(context: context)
                c.id = r.id
                c.name = r.name
                c.colorHex = r.colorHex
                c.icon = r.icon
                c.isArchived = r.isArchived
                c.order = Int32(clamping: r.order)
                c.dailyTarget = Int32(clamping: r.dailyTarget)
                c.updatedAt = r.updatedAt
                catLocal[rid] = c
                remoteWonCats.insert(rid)
                stats.inserted += 1
            }
        }
        // 父子关系第二遍：只对「远端胜出 / 新插入」的行用远端 parentId 接线（两遍式保留——
        // 父行可能刚在第一遍插入，此刻才全部就位；白名单见上方注释）
        for rid in remoteWonCats {
            guard let child = catLocal[rid], let r = catRemote[rid] else { continue }
            child.parent = r.parentId.flatMap { catLocal[$0] }
        }
        for lid in Array(catLocal.keys) {
            guard let local = catLocal[lid], catRemote[lid] == nil else { continue }
            if let b = catBase[lid], ts(local.updatedAt) <= ts(b.updatedAt) {
                // 上次同步时在、这次云端没了、本地没动过 → 远端删除
                context.delete(local)
                catLocal.removeValue(forKey: lid)
                stats.remoteDeleted += 1
            }
        }

        // —— TimeEvent ——
        var evLocal: [UUID: TimeEvent] = [:]
        for e in (try context.fetch(NSFetchRequest<TimeEvent>(entityName: "TimeEvent"))) {
            if let id = e.id { evLocal[id] = e }
        }
        var evRemote: [UUID: BackupEvent] = [:]
        for r in remote.events { evRemote[r.id] = r }
        var evBase: [UUID: BackupEvent] = [:]
        for b in base?.events ?? [] { evBase[b.id] = b }

        for rid in evRemote.keys {
            let r = evRemote[rid]!
            if ts(r.updatedAt) > nowSecs + 600 { stats.clockSkew = true }
            if let local = evLocal[rid] {
                if remoteWins(rTs: r.updatedAt, rId: rid, lTs: local.updatedAt, lId: local.id) {
                    local.note = r.note
                    local.start = r.start
                    local.end = r.end
                    local.category = r.categoryId.flatMap { catLocal[$0] }
                    local.updatedAt = r.updatedAt
                    stats.updated += 1
                }
            } else if let t = tombstones[rid], ts(t) >= ts(r.updatedAt) {
                stats.tombstoned += 1
            } else {
                let e = TimeEvent(context: context)
                e.id = r.id
                e.note = r.note
                e.start = r.start
                e.end = r.end
                e.category = r.categoryId.flatMap { catLocal[$0] }
                e.updatedAt = r.updatedAt
                evLocal[rid] = e
                stats.inserted += 1
            }
        }
        for lid in Array(evLocal.keys) {
            guard let local = evLocal[lid], evRemote[lid] == nil else { continue }
            if let b = evBase[lid], ts(local.updatedAt) <= ts(b.updatedAt) {
                context.delete(local)
                evLocal.removeValue(forKey: lid)
                stats.remoteDeleted += 1
            }
        }

        // —— PlanItem ——
        var plLocal: [UUID: PlanItem] = [:]
        for p in (try context.fetch(NSFetchRequest<PlanItem>(entityName: "PlanItem"))) {
            if let id = p.id { plLocal[id] = p }
        }
        var plRemote: [UUID: BackupPlanItem] = [:]
        for r in remote.plans { plRemote[r.id] = r }
        var plBase: [UUID: BackupPlanItem] = [:]
        for b in base?.plans ?? [] { plBase[b.id] = b }

        for rid in plRemote.keys {
            let r = plRemote[rid]!
            if ts(r.updatedAt) > nowSecs + 600 { stats.clockSkew = true }
            if let local = plLocal[rid] {
                if remoteWins(rTs: r.updatedAt, rId: rid, lTs: local.updatedAt, lId: local.id) {
                    local.date = r.date
                    local.text = r.text
                    local.isDone = r.isDone
                    // sortOrder 只在远端真的带了这个字段时才覆盖：旧设备/旧基线的记录里是 nil，
                    // 无条件写 0 会把本机手动调整过的顺序清掉（合并本身只是「远端较新」）
                    if let so = r.sortOrder { local.sortOrder = Int32(clamping: so) }
                    // hour 与 startMinute 必须双写一致：分别照抄远端两个字段时，
                    // 旧客户端/异常数据会出现 hour=-1 但 startMinute>=0 的组合，页面上同一条计划会重复显示
                    if let sm = r.startMinute {
                        let s = max(0, min(1435, sm))
                        local.startMinute = Int16(clamping: s)
                        local.endMinute = Int16(clamping: min(1440, max(s + 5, r.endMinute ?? s + 60)))
                        local.hour = Int16(clamping: s / 60)
                    } else if r.hour >= 0 {
                        local.hour = Int16(clamping: r.hour)
                        local.startMinute = Int16(clamping: r.hour * 60)
                        local.endMinute = Int16(clamping: min(1440, r.hour * 60 + 60))
                    } else {
                        local.hour = -1
                        local.startMinute = -1
                        local.endMinute = -1
                    }
                    local.updatedAt = r.updatedAt
                    stats.updated += 1
                }
            } else if let t = tombstones[rid], ts(t) >= ts(r.updatedAt) {
                stats.tombstoned += 1
            } else {
                let p = PlanItem(context: context)
                p.id = r.id
                p.date = r.date
                p.text = r.text
                p.isDone = r.isDone
                p.sortOrder = Int32(clamping: r.sortOrder ?? 0)
                // 与更新分支同一口径：minute 字段存在时 hour 由它派生，三个字段永远一致
                if let sm = r.startMinute {
                    let s = max(0, min(1435, sm))
                    p.startMinute = Int16(clamping: s)
                    p.endMinute = Int16(clamping: min(1440, max(s + 5, r.endMinute ?? s + 60)))
                    p.hour = Int16(clamping: s / 60)
                } else if r.hour >= 0 {
                    p.hour = Int16(clamping: r.hour)
                    p.startMinute = Int16(clamping: r.hour * 60)
                    p.endMinute = Int16(clamping: min(1440, r.hour * 60 + 60))
                } else {
                    p.hour = -1
                    p.startMinute = -1
                    p.endMinute = -1
                }
                p.updatedAt = r.updatedAt
                plLocal[rid] = p
                stats.inserted += 1
            }
        }
        for lid in Array(plLocal.keys) {
            guard let local = plLocal[lid], plRemote[lid] == nil else { continue }
            if let b = plBase[lid], ts(local.updatedAt) <= ts(b.updatedAt) {
                context.delete(local)
                plLocal.removeValue(forKey: lid)
                stats.remoteDeleted += 1
            }
        }

        // —— TodoItem ——
        var tdLocal: [UUID: TodoItem] = [:]
        for t in (try context.fetch(NSFetchRequest<TodoItem>(entityName: "TodoItem"))) {
            if let id = t.id { tdLocal[id] = t }
        }
        var tdRemote: [UUID: BackupTodoItem] = [:]
        for r in remote.todos { tdRemote[r.id] = r }
        var tdBase: [UUID: BackupTodoItem] = [:]
        for b in base?.todos ?? [] { tdBase[b.id] = b }

        for rid in tdRemote.keys {
            let r = tdRemote[rid]!
            if ts(r.updatedAt) > nowSecs + 600 { stats.clockSkew = true }
            if let local = tdLocal[rid] {
                if remoteWins(rTs: r.updatedAt, rId: rid, lTs: local.updatedAt, lId: local.id) {
                    local.title = r.title
                    local.isDone = r.isDone
                    local.createdAt = r.createdAt
                    local.dueDate = r.dueDate
                    local.repeatRule = r.repeatRule
                    local.lastDoneDate = r.lastDoneDate
                    local.repeatEndDate = r.repeatEndDate
                    local.updatedAt = r.updatedAt
                    stats.updated += 1
                }
            } else if let t = tombstones[rid], ts(t) >= ts(r.updatedAt) {
                stats.tombstoned += 1
            } else {
                let t = TodoItem(context: context)
                t.id = r.id
                t.title = r.title
                t.isDone = r.isDone
                t.createdAt = r.createdAt
                t.dueDate = r.dueDate
                t.repeatRule = r.repeatRule
                t.lastDoneDate = r.lastDoneDate
                t.repeatEndDate = r.repeatEndDate
                t.updatedAt = r.updatedAt
                tdLocal[rid] = t
                stats.inserted += 1
            }
        }
        for lid in Array(tdLocal.keys) {
            guard let local = tdLocal[lid], tdRemote[lid] == nil else { continue }
            if let b = tdBase[lid], ts(local.updatedAt) <= ts(b.updatedAt) {
                context.delete(local)
                tdLocal.removeValue(forKey: lid)
                stats.remoteDeleted += 1
            }
        }

        // —— DailyNote ——
        var dnLocal: [UUID: DailyNote] = [:]
        for n in (try context.fetch(NSFetchRequest<DailyNote>(entityName: "DailyNote"))) {
            if let id = n.id { dnLocal[id] = n }
        }
        var dnRemote: [UUID: BackupDailyNote] = [:]
        for r in remote.dailyNotes { dnRemote[r.id] = r }
        var dnBase: [UUID: BackupDailyNote] = [:]
        for b in base?.dailyNotes ?? [] { dnBase[b.id] = b }

        for rid in dnRemote.keys {
            let r = dnRemote[rid]!
            if ts(r.updatedAt) > nowSecs + 600 { stats.clockSkew = true }
            if let local = dnLocal[rid] {
                if remoteWins(rTs: r.updatedAt, rId: rid, lTs: local.updatedAt, lId: local.id) {
                    local.date = r.date
                    local.morning = r.morning
                    local.evening = r.evening
                    local.updatedAt = r.updatedAt
                    stats.updated += 1
                }
            } else if let t = tombstones[rid], ts(t) >= ts(r.updatedAt) {
                stats.tombstoned += 1
            } else {
                let n = DailyNote(context: context)
                n.id = r.id
                n.date = r.date
                n.morning = r.morning
                n.evening = r.evening
                n.updatedAt = r.updatedAt
                dnLocal[rid] = n
                stats.inserted += 1
            }
        }
        for lid in Array(dnLocal.keys) {
            guard let local = dnLocal[lid], dnRemote[lid] == nil else { continue }
            if let b = dnBase[lid], ts(local.updatedAt) <= ts(b.updatedAt) {
                context.delete(local)
                dnLocal.removeValue(forKey: lid)
                stats.remoteDeleted += 1
            }
        }

        // —— PeriodNote ——
        var pnLocal: [UUID: PeriodNote] = [:]
        for n in (try context.fetch(NSFetchRequest<PeriodNote>(entityName: "PeriodNote"))) {
            if let id = n.id { pnLocal[id] = n }
        }
        var pnRemote: [UUID: BackupPeriodNote] = [:]
        for r in remote.periodNotes { pnRemote[r.id] = r }
        var pnBase: [UUID: BackupPeriodNote] = [:]
        for b in base?.periodNotes ?? [] { pnBase[b.id] = b }

        for rid in pnRemote.keys {
            let r = pnRemote[rid]!
            if ts(r.updatedAt) > nowSecs + 600 { stats.clockSkew = true }
            if let local = pnLocal[rid] {
                if remoteWins(rTs: r.updatedAt, rId: rid, lTs: local.updatedAt, lId: local.id) {
                    local.anchorDate = r.anchorDate
                    local.scope = r.scope
                    local.text = r.text
                    local.updatedAt = r.updatedAt
                    stats.updated += 1
                }
            } else if let t = tombstones[rid], ts(t) >= ts(r.updatedAt) {
                stats.tombstoned += 1
            } else {
                let n = PeriodNote(context: context)
                n.id = r.id
                n.anchorDate = r.anchorDate
                n.scope = r.scope
                n.text = r.text
                n.updatedAt = r.updatedAt
                pnLocal[rid] = n
                stats.inserted += 1
            }
        }
        for lid in Array(pnLocal.keys) {
            guard let local = pnLocal[lid], pnRemote[lid] == nil else { continue }
            if let b = pnBase[lid], ts(local.updatedAt) <= ts(b.updatedAt) {
                context.delete(local)
                pnLocal.removeValue(forKey: lid)
                stats.remoteDeleted += 1
            }
        }

        // —— 去重（自然键实体）——
        // 新设备首启播种 9 个分类后开同步，会拉进另一台设备的同名分类（id 不同）；
        // 两台设备各建过同一天 / 同一锚点的批注同理。不去重会永远双份。

        // TimeCategory 按 name 去重：保 (updatedAt, id) 元组最大者（修复5：同秒并列也收敛同一 keeper），
        // 事件 / 子分类改挂保留者再删重复行。（用户故意建两个同名分类属病态用法，合并可接受）
        let cats = try context.fetch(NSFetchRequest<TimeCategory>(entityName: "TimeCategory"))
        var catByName: [String: [TimeCategory]] = [:]
        for c in cats { catByName[c.name, default: []].append(c) }
        for name in catByName.keys {
            guard let group = catByName[name], group.count > 1 else { continue }
            let keeper = group.max {
                (ts($0.updatedAt), $0.id?.uuidString ?? "") < (ts($1.updatedAt), $1.id?.uuidString ?? "")
            }!
            for loser in group where loser != keeper {
                for e in (loser.events as? Set<TimeEvent>) ?? [] { e.category = keeper }
                // 合并目标：keeper 顶级 → 直接收编；keeper 本身是 loser 的子分类（同名父子病态）
                // → 删 loser 后 keeper 升顶级，也收编；keeper 是别家的子分类 → 挂到 keeper.parent，
                // 否则会出现第三级层级，破坏 hierarchicalName / 统计聚合的两级口径
                let target: TimeCategory? = (keeper.parent == nil || keeper.parent == loser) ? keeper : keeper.parent
                for child in (loser.children as? Set<TimeCategory>) ?? [] where child !== keeper {
                    // child 恰好是 target 本身时挂 target 会自引用 → 提到顶级断环
                    child.parent = (child === target) ? nil : target
                }
                context.delete(loser)
                stats.deduped += 1
            }
        }

        // DailyNote 去重（修复9：按 n.date 原值分组——不再用 LTData.startOfDay 折算「日」，
        // 读方时区不同会把笔记归错天、把不同天的串并；同一绝对时刻才视为同一条重复）。
        // UI 按日期检索取第一条：保 (updatedAt, id) 元组最大者；空字段从 loser 回填
        // 仅限 base 里 keeper 同字段也为空 / 无记录（修复8：静默回填会撤销用户清空的字段）。
        let notes = try context.fetch(NSFetchRequest<DailyNote>(entityName: "DailyNote"))
        var noteByDay: [Date: [DailyNote]] = [:]
        for n in notes {
            if let d = n.date { noteByDay[d, default: []].append(n) }
        }
        for day in noteByDay.keys {
            guard let group = noteByDay[day], group.count > 1 else { continue }
            let keeper = group.max {
                (ts($0.updatedAt), $0.id?.uuidString ?? "") < (ts($1.updatedAt), $1.id?.uuidString ?? "")
            }!
            let keeperBase = keeper.id.flatMap { dnBase[$0] }
            for loser in group where loser != keeper {
                if keeper.morning.isEmpty, (keeperBase?.morning ?? "").isEmpty {
                    keeper.morning = loser.morning
                }
                if keeper.evening.isEmpty, (keeperBase?.evening ?? "").isEmpty {
                    keeper.evening = loser.evening
                }
                context.delete(loser)
                stats.deduped += 1
            }
        }

        // PeriodNote 按「anchorDate 原值（nil→0 哨兵）+ scope」去重（修复9：不再用 ?? Date()
        // 非确定键、不再过 startOfDay）。保 (updatedAt, id) 元组最大者，
        // 空正文回填同修复8 规则（base 里 keeper 同 id 正文也为空 / 无记录才回填）。
        let periodNotes = try context.fetch(NSFetchRequest<PeriodNote>(entityName: "PeriodNote"))
        var pnByKey: [String: [PeriodNote]] = [:]
        for n in periodNotes {
            let key = "\(n.anchorDate.map { Int($0.timeIntervalSince1970) } ?? 0)|\(n.scope)"
            pnByKey[key, default: []].append(n)
        }
        for key in pnByKey.keys {
            guard let group = pnByKey[key], group.count > 1 else { continue }
            let keeper = group.max {
                (ts($0.updatedAt), $0.id?.uuidString ?? "") < (ts($1.updatedAt), $1.id?.uuidString ?? "")
            }!
            let keeperBase = keeper.id.flatMap { pnBase[$0] }
            for loser in group where loser != keeper {
                if keeper.text.isEmpty, (keeperBase?.text ?? "").isEmpty {
                    keeper.text = loser.text
                }
                context.delete(loser)
                stats.deduped += 1
            }
        }

        // 无 save：由 applyMergeOnBackground 在全部候选合并完后统一 save / rollback
        return stats
    }
}

enum CloudSyncError: LocalizedError {
    case noFolder
    /// 后台合并 / 导出需要从 viewContext 拿 persistentStoreContainer，此时若尚未 start() 接线
    case noContext
    var errorDescription: String? {
        switch self {
        case .noFolder: return "尚未选择同步文件夹"
        case .noContext: return "同步服务尚未接管数据上下文（请重启 App）"
        }
    }
}

// MARK: - 设置页二级页

struct CloudSyncScreen: View {
    @ObservedObject private var sync = CloudSync.shared
    @State private var showFolderPicker = false

    var body: some View {
        List {
            Section {
                if sync.hasFolder {
                    Toggle("启用iCloud数据同步", isOn: Binding(
                        get: { sync.isEnabled },
                        set: { sync.setEnabled($0) }
                    ))

                    HStack {
                        Text("同步文件夹")
                        Spacer()
                        Text(sync.folderDisplayName ?? "—")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("更换同步文件夹…", systemImage: "folder.badge.gearshape")
                    }
                } else {
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("选择iCloud Drive文件夹…", systemImage: "folder.badge.plus")
                    }
                }
            } header: {
                Label("iCloud数据同步", systemImage: "icloud")
            } footer: {
                Text("此功能依赖 iCloud Drive：请选择 iCloud Drive 里的文件夹（可直接选 iCloud Drive 主目录，Lietae 会在其中创建「Lietae数据同步」数据保存文件夹。）请勿删除该文件夹，否则同步数据会丢失。")
            }

            Section {
                Button {
                    Task { await sync.runSyncNow(reason: "手动") }
                } label: {
                    HStack {
                        if sync.isSyncing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text("立即同步")
                    }
                }
                .disabled(!sync.isEnabled || sync.isSyncing)

                HStack {
                    Text("上次同步")
                    Spacer()
                    Text(sync.lastSyncTime.map { "\(Fmt.fullDay($0)) \(Fmt.clock($0))" } ?? "尚未同步")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                }

                if let r = sync.lastResult {
                    Text(r)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let e = sync.lastError {
                    Text(e)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            } header: {
                Label("同步状态", systemImage: "clock.arrow.circlepath")
            } footer: {
                Text("打开 App、回到前台、以及使用期间每 30 秒会自动检查云端更新。")
            }
        }
        .readableContent(maxWidth: 640)
        .floatingTabCompensation(0, regular: 24)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("iCloud数据同步")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder]
        ) { result in
            if case .success(let url) = result {
                sync.activate(pickedURL: url)
            }
        }
    }
}

// MARK: - 生命周期接线

/// App 启动 / 前后台 / 定时轮询接线（挂在 RootTabView 上）：
/// - 启动：恢复书签并跑一轮同步（每次打开 App 自动更新数据）；
/// - 回前台：拉取一次；进后台：立刻把防抖中的修改落盘（带后台任务声明）；
/// - 30 秒轮询：与 NSFilePresenter 的推送式通知互为补充（file provider 有时不通知）。
///   修复12：run loop mode 用 .default——滚动列表（tracking mode）期间不触发，
///   避免同步周期打断 / 干扰 UI 交互时机。
struct CloudSyncLifecycle: ViewModifier {
    let context: NSManagedObjectContext
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onAppear { CloudSync.shared.start(context: context) }
            .onChange(of: phase) { _, new in
                CloudSync.shared.noteScenePhase(new)
            }
            .onReceive(Timer.publish(every: 30, on: .main, in: .default).autoconnect()) { _ in
                guard phase == .active, CloudSync.shared.isEnabled else { return }
                Task { await CloudSync.shared.pullIfChanged() }
            }
    }
}
