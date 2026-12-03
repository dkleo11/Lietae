import SwiftUI
import CoreData
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 备份 JSON 结构（导出/导入都用这一份定义）

/// 全量备份文档。字段名保持稳定，导出文件本身就是用户可长期保存的档案。
/// BackupDocument 只走默认合成编码，容错解码单独实现。
struct BackupDocument: Codable {
    var version: Int
    var exportedAt: Date
    var categories: [BackupCategory]
    var events: [BackupEvent]
    var plans: [BackupPlanItem]
    var todos: [BackupTodoItem]
    var dailyNotes: [BackupDailyNote]
    var periodNotes: [BackupPeriodNote]

    /// 容错解码：允许备份文件里缺数组字段（前向兼容）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        categories = try c.decodeIfPresent([BackupCategory].self, forKey: .categories) ?? []
        events = try c.decodeIfPresent([BackupEvent].self, forKey: .events) ?? []
        plans = try c.decodeIfPresent([BackupPlanItem].self, forKey: .plans) ?? []
        todos = try c.decodeIfPresent([BackupTodoItem].self, forKey: .todos) ?? []
        dailyNotes = try c.decodeIfPresent([BackupDailyNote].self, forKey: .dailyNotes) ?? []
        periodNotes = try c.decodeIfPresent([BackupPeriodNote].self, forKey: .periodNotes) ?? []
    }

    init(
        version: Int,
        exportedAt: Date,
        categories: [BackupCategory],
        events: [BackupEvent],
        plans: [BackupPlanItem],
        todos: [BackupTodoItem],
        dailyNotes: [BackupDailyNote],
        periodNotes: [BackupPeriodNote]
    ) {
        self.version = version
        self.exportedAt = exportedAt
        self.categories = categories
        self.events = events
        self.plans = plans
        self.todos = todos
        self.dailyNotes = dailyNotes
        self.periodNotes = periodNotes
    }
}

struct BackupCategory: Codable {
    var id: UUID
    var name: String
    var colorHex: String
    var icon: String
    var isArchived: Bool
    var order: Int
    var dailyTarget: Int
    /// 父分类 id（nil = 顶级）；旧备份缺此字段按顶级处理
    var parentId: UUID?
    /// 最后修改时刻（云同步 LWW 判新）；旧备份缺此字段解码为 nil
    var updatedAt: Date?
}

struct BackupEvent: Codable {
    var id: UUID
    var categoryId: UUID?
    var note: String
    var start: Date
    /// nil = 进行中
    var end: Date?
    var updatedAt: Date?
}

struct BackupPlanItem: Codable {
    var id: UUID
    var date: Date
    var text: String
    var isDone: Bool
    var hour: Int
    var updatedAt: Date?
}

struct BackupTodoItem: Codable {
    var id: UUID
    var title: String
    var isDone: Bool
    var createdAt: Date?
    var dueDate: Date?
    /// 循环规则 "hour:N"/"day:N"/"week:N"（v1 备份可能没有，解码为 nil）
    var repeatRule: String?
    var lastDoneDate: Date?
    /// 循环结束日（可选字段）：旧备份没有它 → 解码为 nil = 永不结束
    var repeatEndDate: Date?
    var updatedAt: Date?
}

struct BackupDailyNote: Codable {
    var id: UUID
    var date: Date
    var morning: String
    var evening: String
    var updatedAt: Date?
}

struct BackupPeriodNote: Codable {
    var id: UUID
    var anchorDate: Date
    var scope: String
    var text: String
    var updatedAt: Date?
}

struct ImportSummary {
    var categories = 0
    var events = 0
    var plans = 0
    var todos = 0
    var dailyNotes = 0
    var periodNotes = 0

    var describe: String {
        "分类 \(categories) · 记录 \(events) · 计划 \(plans) · 待办 \(todos) · 日志 \(dailyNotes) · 批注 \(periodNotes)"
    }
}

// MARK: - 导出 / 导入逻辑

enum DataTransferError: LocalizedError {
    case fileUnreadable
    case notJSON
    case corrupted(String)

    var errorDescription: String? {
        switch self {
        case .fileUnreadable: return "文件无法读取，可能已损坏"
        case .notJSON: return "选中的不是 Lietae 的备份文件"
        case .corrupted(let detail): return "备份格式不兼容或已损坏：\(detail)"
        }
    }
}

enum DataTransfer {

    static var backupVersion: Int { 1 }

    // MARK: 导出

    /// 从当前 Core Data 里抓出全量数据。抓取失败必须抛出，
    /// 否则会静默导出一份「看起来成功、实际是空」的备份
    static func makeDocument(context: NSManagedObjectContext) throws -> BackupDocument {
        let categories = try context.fetch(NSFetchRequest<TimeCategory>(entityName: "TimeCategory"))
        let events = try context.fetch(NSFetchRequest<TimeEvent>(entityName: "TimeEvent"))
        let plans = try context.fetch(NSFetchRequest<PlanItem>(entityName: "PlanItem"))
        let todos = try context.fetch(NSFetchRequest<TodoItem>(entityName: "TodoItem"))
        let dailyNotes = try context.fetch(NSFetchRequest<DailyNote>(entityName: "DailyNote"))
        let periodNotes = try context.fetch(NSFetchRequest<PeriodNote>(entityName: "PeriodNote"))

        return BackupDocument(
            version: backupVersion,
            exportedAt: Date(),
            categories: categories.map {
                BackupCategory(
                    id: $0.id ?? UUID(),
                    name: $0.name,
                    colorHex: $0.colorHex,
                    icon: $0.icon,
                    isArchived: $0.isArchived,
                    order: Int($0.order),
                    dailyTarget: Int($0.dailyTarget),
                    parentId: $0.parent?.id,
                    updatedAt: $0.updatedAt
                )
            },
            events: events.map {
                BackupEvent(
                    id: $0.id ?? UUID(),
                    categoryId: $0.category?.id,
                    note: $0.note,
                    start: $0.start ?? Date(),
                    end: $0.end,
                    updatedAt: $0.updatedAt
                )
            },
            plans: plans.map {
                BackupPlanItem(
                    id: $0.id ?? UUID(),
                    date: $0.date ?? Date(),
                    text: $0.text,
                    isDone: $0.isDone,
                    hour: Int($0.hour),
                    updatedAt: $0.updatedAt
                )
            },
            todos: todos.map {
                BackupTodoItem(
                    id: $0.id ?? UUID(),
                    title: $0.title,
                    isDone: $0.isDone,
                    createdAt: $0.createdAt,
                    dueDate: $0.dueDate,
                    repeatRule: $0.repeatRule,
                    lastDoneDate: $0.lastDoneDate,
                    repeatEndDate: $0.repeatEndDate,
                    updatedAt: $0.updatedAt
                )
            },
            dailyNotes: dailyNotes.map {
                BackupDailyNote(
                    id: $0.id ?? UUID(),
                    date: $0.date ?? Date(),
                    morning: $0.morning,
                    evening: $0.evening,
                    updatedAt: $0.updatedAt
                )
            },
            periodNotes: periodNotes.map {
                BackupPeriodNote(
                    id: $0.id ?? UUID(),
                    anchorDate: $0.anchorDate ?? Date(),
                    scope: $0.scope,
                    text: $0.text,
                    updatedAt: $0.updatedAt
                )
            }
        )
    }

    /// 写入 App 的 Documents 目录（开了文件共享，文件 App 里「我的 iPhone → Lietae」可见）
    /// 返回文件 URL，供分享面板继续使用
    @discardableResult
    static func writeBackupFile(document: BackupDocument) throws -> URL {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent(fileName(for: document.exportedAt))
        try data.write(to: url, options: .atomic)
        return url
    }

    /// 云同步文件的编码：与备份文件同构（可直接当备份导入），但紧凑且键序稳定，
    /// 便于做「内容有没有变」的哈希比对
    static func encodeSyncDocument(_ doc: BackupDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(doc)
    }

    static func fileName(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        // 精确到秒：同分钟内连导两次不再静默覆盖上一份（.atomic 覆盖无痕）
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "Lietae备份-\(f.string(from: date)).json"
    }

    // MARK: 导入（覆盖式）

    static func decode(_ data: Data) throws -> BackupDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(BackupDocument.self, from: data)
        } catch let error as DecodingError {
            // JSON 本身合法、解码对不上：更像「版本过老/写坏的备份」，别归因成「选错文件」误导排障
            throw DataTransferError.corrupted("\(error)")
        } catch {
            throw DataTransferError.notJSON
        }
    }

    /// 清空当前六张表，再按备份重建。
    /// 删除与插入放在**同一次 save** 里：中途出错就整体 rollback，
    /// 不会出现「旧数据已删、新数据没进来」的半截状态
    static func replaceAll(with doc: BackupDocument, context: NSManagedObjectContext) throws -> ImportSummary {
        // 先删（事件引用分类，所以最后删分类）。删除阶段的 fetch 也可能抛错（store 一时性故障），
        // 此时删除已挂起未提交：必须立刻回滚——否则错误上抛后，之后任何一次 App 内保存
        // （任意勾选/编辑）都会把这批删除一起提交，出现「半库被清空」
        do {
            for name in ["TimeEvent", "PlanItem", "TodoItem", "DailyNote", "PeriodNote", "TimeCategory"] {
                let req = NSFetchRequest<NSManagedObject>(entityName: name)
                for object in (try context.fetch(req)) {
                    context.delete(object)
                }
            }
        } catch {
            context.rollback()
            throw error
        }

        // 分类先建，事件按 categoryId 接回
        var categoryMap: [UUID: TimeCategory] = [:]
        for b in doc.categories {
            let c = TimeCategory(context: context)
            c.id = b.id
            c.name = b.name
            c.colorHex = b.colorHex
            c.icon = b.icon
            c.isArchived = b.isArchived
            c.order = Int32(clamping: b.order)
            c.dailyTarget = Int32(clamping: b.dailyTarget)
            // LWW 判新时刻：旧备份没有该字段 → 按导入时刻算（覆盖导入 = 本机为最新）
            c.updatedAt = b.updatedAt ?? Date()
            categoryMap[b.id] = c
        }
        // 父子关系在所有分类建好后再接（两遍式），找不到的父 id 按顶级处理
        for b in doc.categories {
            guard let pid = b.parentId, let child = categoryMap[b.id], let parentCat = categoryMap[pid] else { continue }
            child.parent = parentCat
        }

        for b in doc.events {
            let e = TimeEvent(context: context)
            e.id = b.id
            e.note = b.note
            e.start = b.start
            e.end = b.end
            e.category = b.categoryId.flatMap { categoryMap[$0] }
            e.updatedAt = b.updatedAt ?? Date()
        }

        for b in doc.plans {
            let p = PlanItem(context: context)
            p.id = b.id
            p.date = b.date
            p.text = b.text
            p.isDone = b.isDone
            p.hour = Int16(clamping: b.hour)
            p.updatedAt = b.updatedAt ?? Date()
        }

        for b in doc.todos {
            let t = TodoItem(context: context)
            t.id = b.id
            t.title = b.title
            t.isDone = b.isDone
            t.createdAt = b.createdAt
            t.dueDate = b.dueDate
            t.repeatRule = b.repeatRule
            t.lastDoneDate = b.lastDoneDate
            // 旧备份没有该字段 → 解码即 nil，导入后仍是「永不结束」
            t.repeatEndDate = b.repeatEndDate
            t.updatedAt = b.updatedAt ?? Date()
        }

        for b in doc.dailyNotes {
            let n = DailyNote(context: context)
            n.id = b.id
            n.date = b.date
            n.morning = b.morning
            n.evening = b.evening
            n.updatedAt = b.updatedAt ?? Date()
        }

        for b in doc.periodNotes {
            let n = PeriodNote(context: context)
            n.id = b.id
            n.anchorDate = b.anchorDate
            n.scope = b.scope
            n.text = b.text
            n.updatedAt = b.updatedAt ?? Date()
        }

        // 导入期间停用 willSave 打戳：保留上面写入的备份 updatedAt（云同步 LWW 需要）。
        // 备份缺该字段的记录已在上面按导入时刻补值。
        // defer 清理：save 抛错（rollback 后 throw）时标志也必须移除，否则泄漏的 bypass
        // 会让之后所有本机编辑不打戳 —— updatedAt 停在旧值，远端修改恒判胜、静默丢数据
        context.userInfo[CloudSync.stampBypassUserInfoKey] = true
        defer { context.userInfo.removeObject(forKey: CloudSync.stampBypassUserInfoKey) }
        do {
            try context.save()
        } catch {
            // 同一次 save 里的删除+插入一起回滚，原数据不会丢
            context.rollback()
            throw error
        }

        return ImportSummary(
            categories: doc.categories.count,
            events: doc.events.count,
            plans: doc.plans.count,
            todos: doc.todos.count,
            dailyNotes: doc.dailyNotes.count,
            periodNotes: doc.periodNotes.count
        )
    }
}

// MARK: - 设置页里的备份区块（自包含，插进 Form 即可用）

struct DataTransferControls: View {
    @Environment(\.managedObjectContext) private var context

    @State private var shareItem: IdentifiedURL?
    @State private var showImporter = false
    @State private var pending: BackupDocument?
    @State private var confirmImport = false
    @State private var message: String?
    @State private var messageToken = UUID()

    var body: some View {
        Section {
            Button {
                exportTapped()
            } label: {
                Label("导出备份", systemImage: "square.and.arrow.up")
            }

            Button {
                showImporter = true
            } label: {
                Label("导入备份", systemImage: "square.and.arrow.down")
            }

            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .id(messageToken)
            }
        } header: {
            Label("备份", systemImage: "externaldrive.badge.timemachine")
        } footer: {
            Text("导出的 JSON 保存在文件 App「我的 iPhone/Lietae」里，可再存到 iCloud Drive 或隔空投送到另一台设备；导入是覆盖式，会替换这台设备上的全部数据。")
        }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json]
        ) { result in
            handlePicked(result)
        }
        .confirmationDialog(
            "用备份覆盖当前数据？",
            isPresented: $confirmImport,
            titleVisibility: .visible
        ) {
            Button("覆盖导入", role: .destructive) {
                runImport()
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let pending {
                Text("备份导出于 \(Fmt.fullDay(pending.exportedAt))，包含：\(ImportSummary.placeholder(pending).describe)。当前全部数据会被替换，操作无法撤销。")
            }
        }
    }

    // MARK: 导出流程

    private func exportTapped() {
        do {
            let doc = try DataTransfer.makeDocument(context: context)
            let url = try DataTransfer.writeBackupFile(document: doc)
            shareItem = IdentifiedURL(url: url)
            Haptics.success()
            showMessage("已导出 \(url.lastPathComponent)（\(doc.events.count) 条记录 · \(doc.plans.count) 项计划）")
        } catch {
            showMessage("导出失败：\(error.localizedDescription)")
        }
    }

    // MARK: 导入流程

    private func handlePicked(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let doc = try DataTransfer.decode(data)
            pending = doc
            confirmImport = true
        } catch {
            showMessage("导入失败：\(error.localizedDescription)")
        }
    }

    private func runImport() {
        guard let doc = pending else { return }
        do {
            let summary = try DataTransfer.replaceAll(with: doc, context: context)
            // 整库被覆盖后旧的系统同步映射已无意义：留着会造成「本地对象 ↔ 系统对象」错配
            EventKitSync.shared.resetMappings()
            Haptics.success()
            showMessage("已导入：\(summary.describe)")
        } catch {
            showMessage("导入失败：\(error.localizedDescription)")
        }
        pending = nil
    }

    private func showMessage(_ text: String) {
        message = text
        messageToken = UUID()
    }
}

/// 只用于确认弹窗里展示备份规模的临时对象
private extension ImportSummary {
    static func placeholder(_ doc: BackupDocument) -> ImportSummary {
        ImportSummary(
            categories: doc.categories.count,
            events: doc.events.count,
            plans: doc.plans.count,
            todos: doc.todos.count,
            dailyNotes: doc.dailyNotes.count,
            periodNotes: doc.periodNotes.count
        )
    }
}

// MARK: - 系统分享面板

#if os(macOS)
/// macOS 没有 UIActivityViewController：用一个 sheet 承载 NSSharingServicePicker。
/// sheet 本身有文字和「完成」按钮（不会空白），picker 锚在按钮上，可重复弹出。
private struct ShareSheet: View {
    let items: [Any]
    @Environment(\.dismiss) private var dismiss
    @State private var token = 0

    var body: some View {
        VStack(spacing: 12) {
            Text("系统分享")
                .font(.headline)
            Text("共享菜单已在本窗口弹出；若没有出现，或想换一个分享目标，点下方按钮。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("打开共享菜单") { token += 1 }
                    .background(SharePickerAnchor(items: items, token: token))
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { token = 1 }
    }
}

/// NSSharingServicePicker 必须在 view 进了 window 之后才 show，
/// 所以 updateNSView 里带重试，等 SwiftUI 把 sheet 挂到窗口上。
private struct SharePickerAnchor: NSViewRepresentable {
    let items: [Any]
    let token: Int

    final class Coordinator {
        var lastToken = -1
        var picker: NSSharingServicePicker?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard token > 0, context.coordinator.lastToken != token else { return }
        context.coordinator.lastToken = token
        present(nsView, coordinator: context.coordinator, attempt: 0)
    }

    private func present(_ view: NSView, coordinator: Coordinator, attempt: Int) {
        if view.window == nil, attempt < 40 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak view] in
                guard let view else { return }
                present(view, coordinator: coordinator, attempt: attempt + 1)
            }
            return
        }
        guard view.window != nil else { return }
        let picker = NSSharingServicePicker(items: items)
        coordinator.picker = picker
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}
#else
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif

/// 分享面板需要 Identifiable 的载体；不给 Foundation 的 URL 加协议扩展
struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}