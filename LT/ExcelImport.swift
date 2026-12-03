import SwiftUI
import CoreData
import UniformTypeIdentifiers
import Compression

// MARK: - 极简 XLSX 读取器（零第三方依赖：zip 解包 + DEFLATE + sheet XML）

enum XLSXError: LocalizedError {
    case notZip
    case corruptZip
    case missingEntry(String)
    case decompressFailed(String)

    var errorDescription: String? {
        switch self {
        case .notZip: return "文件不是有效的 Excel（xlsx）文件"
        case .corruptZip: return "Excel 文件内部结构已损坏"
        case .missingEntry(let n): return "Excel 文件缺少 \(n)，可能不是时间日志的导出文件"
        case .decompressFailed(let n): return "解压 \(n) 失败，文件可能已损坏"
        }
    }
}

/// 只实现本功能需要的最小子集：中央目录定位 + 单条目解压。
/// 不处理 zip64 / 加密 / 分卷——时间日志类 App 的导出就是最普通的 zip。
struct XLSXFile {
    private struct Entry {
        let method: UInt16
        let compSize: Int
        let uncompSize: Int
        let localOffset: Int
    }

    private let bytes: [UInt8]
    private let entries: [String: Entry]

    init(data: Data) throws {
        let b = [UInt8](data)
        self.bytes = b
        // 从尾部回找 EOCD（签名 0x06054b50）。zip 注释上限 64KB，留余量扫 64KB+
        guard b.count > 22 else { throw XLSXError.notZip }
        var eocd = -1
        let lower = max(0, b.count - 22 - 65536)
        var i = b.count - 22
        while i >= lower {
            if b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 0x05, b[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else { throw XLSXError.notZip }

        let count = Int(Self.u16(b, eocd + 10))
        var cdOffset = Int(Self.u32(b, eocd + 16))
        var map: [String: Entry] = [:]
        for _ in 0..<count {
            guard cdOffset + 46 <= b.count, Self.u32(b, cdOffset) == 0x02014B50 else {
                throw XLSXError.corruptZip
            }
            let method = Self.u16(b, cdOffset + 10)
            let compSize = Int(Self.u32(b, cdOffset + 20))
            let uncompSize = Int(Self.u32(b, cdOffset + 24))
            let nameLen = Int(Self.u16(b, cdOffset + 28))
            let extraLen = Int(Self.u16(b, cdOffset + 30))
            let commentLen = Int(Self.u16(b, cdOffset + 32))
            let localOffset = Int(Self.u32(b, cdOffset + 42))
            guard cdOffset + 46 + nameLen <= b.count else { throw XLSXError.corruptZip }
            let name = String(decoding: b[(cdOffset + 46)..<(cdOffset + 46 + nameLen)], as: UTF8.self)
            map[name] = Entry(
                method: method,
                compSize: compSize,
                uncompSize: uncompSize,
                localOffset: localOffset
            )
            cdOffset += 46 + nameLen + extraLen + commentLen
        }
        self.entries = map
    }

    func entryData(_ name: String) throws -> Data {
        guard let e = entries[name] else { throw XLSXError.missingEntry(name) }
        let p = e.localOffset
        guard p + 30 <= bytes.count, Self.u32(bytes, p) == 0x04034B50 else {
            throw XLSXError.corruptZip
        }
        let nameLen = Int(Self.u16(bytes, p + 26))
        let extraLen = Int(Self.u16(bytes, p + 28))
        let start = p + 30 + nameLen + extraLen
        guard start + e.compSize <= bytes.count else { throw XLSXError.corruptZip }
        let comp = Data(bytes[start..<(start + e.compSize)])
        switch e.method {
        case 0:
            return comp
        case 8:
            return try Self.inflate(comp, size: e.uncompSize, name: name)
        default:
            throw XLSXError.decompressFailed(name)
        }
    }

    // Apple Compression 的 COMPRESSION_ZLIB 实际收发的是不带 zlib 头的 raw DEFLATE，
    // 恰好与 zip method 8 的载荷一致（实测验证，见工程根 MUSSE-IMPORT-REPORT.md）
    private static func inflate(_ input: Data, size: Int, name: String) throws -> Data {
        guard size > 0 else { return Data() }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { inp in
                compression_decode_buffer(
                    out.bindMemory(to: UInt8.self).baseAddress!, size,
                    inp.bindMemory(to: UInt8.self).baseAddress!, input.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written == size else { throw XLSXError.decompressFailed(name) }
        return output
    }

    private static func u16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}

// MARK: - 工作簿：sheet 名 → 路径、共享字符串

struct XLSXWorkbook {
    private let file: XLSXFile
    private let sharedStrings: [String]
    private let sheetPaths: [String: String]

    init(data: Data) throws {
        file = try XLSXFile(data: data)
        guard let wbData = try? file.entryData("xl/workbook.xml") else {
            throw XLSXError.missingEntry("xl/workbook.xml")
        }
        // sheet 名 → r:id
        let sheetParser = ElementAttributesParser(elementName: "sheet")
        let wp = XMLParser(data: wbData)
        wp.delegate = sheetParser
        guard wp.parse() else { throw XLSXError.corruptZip }
        // r:id → 目标路径
        let relsData: Data
        do { relsData = try file.entryData("xl/_rels/workbook.xml.rels") }
        catch { throw XLSXError.missingEntry("xl/_rels/workbook.xml.rels") }
        let relsParser = ElementAttributesParser(elementName: "Relationship")
        let rp = XMLParser(data: relsData)
        rp.delegate = relsParser
        guard rp.parse() else { throw XLSXError.corruptZip }
        var rels: [String: String] = [:]
        for r in relsParser.results {
            if let id = r["Id"], let target = r["Target"] { rels[id] = target }
        }
        var paths: [String: String] = [:]
        for s in sheetParser.results {
            guard let name = s["name"], let rid = s["rId"] ?? s["r:id"] ?? s["id"],
                  let target = rels[rid] else { continue }
            // rels 目标相对 xl/ 目录；"/" 开头是包内绝对路径（极少见）
            let full = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
            paths[name] = full
        }
        sheetPaths = paths
        // 共享字符串可能缺失（全 inline 的文件），按空表处理
        if let ssData = try? file.entryData("xl/sharedStrings.xml") {
            let sp = SharedStringsParser()
            let p = XMLParser(data: ssData)
            p.delegate = sp
            guard p.parse() else { throw XLSXError.corruptZip }
            sharedStrings = sp.strings
        } else {
            sharedStrings = []
        }
    }

    /// 按工作表名取整个表：返回按列序排列的单元格字符串（空单元格为 ""）
    func sheetRows(_ name: String) throws -> [[String]] {
        guard let path = sheetPaths[name] else {
            throw ExcelImportError.missingSheet(name)
        }
        let data = try file.entryData(path)
        let sp = SheetParser(shared: sharedStrings)
        let parser = XMLParser(data: data)
        parser.delegate = sp
        guard parser.parse() else { throw XLSXError.corruptZip }
        return sp.rows
    }
}

// MARK: - XML 解析委托

/// 收集某个元素的所有实例属性（供 workbook.xml 的 <sheet> 和 rels 的 <Relationship> 用）
private final class ElementAttributesParser: NSObject, XMLParserDelegate {
    private let elementName: String
    private(set) var results: [[String: String]] = []

    init(elementName: String) {
        self.elementName = elementName
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        guard elementName == self.elementName else { return }
        results.append(attributeDict)
    }
}

/// sharedStrings：<si> 里可能有多段 <r><t>，全部拼起来
private final class SharedStringsParser: NSObject, XMLParserDelegate {
    private(set) var strings: [String] = []
    private var inSI = false
    private var buffer = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        if elementName == "si" {
            inSI = true
            buffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inSI { buffer += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName == "si" {
            strings.append(buffer)
            inSI = false
        }
    }
}

/// 工作表：<row><c r="A1" t="s"><v>0</v></c>… → [[String]]
/// 只处理 t="s"（共享字符串索引）、无 t（原始数值/文本）、t="str"（公式字符串）、t="inlineStr"（内联文本）
private final class SheetParser: NSObject, XMLParserDelegate {
    private let shared: [String]
    private(set) var rows: [[String]] = []

    private var rowCells: [Int: String] = [:]
    private var maxCol = 0
    private var col = 0
    /// 上一个单元格的列号：部分生成器（Numbers / 三方库）省略 r 属性依赖隐式递增，
    /// 缺 r 时按 lastCol+1 推进，否则整行全部落到第 0 列互相覆盖
    private var lastCol = -1
    private var type = ""
    private var valueText = ""
    private var inV = false
    private var inInlineT = false

    init(shared: [String]) {
        self.shared = shared
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        switch elementName {
        case "row":
            rowCells = [:]
            maxCol = 0
            lastCol = -1
        case "c":
            if let r = attributeDict["r"] {
                col = Self.colIndex(r)
            } else {
                // 无 r 属性：隐式列号 = 前一列 + 1
                col = lastCol + 1
            }
            lastCol = col
            type = attributeDict["t"] ?? ""
            valueText = ""
            inV = false
            inInlineT = false
        case "v":
            inV = true
        case "t":
            // <is><t>…</t></is> 的内联文本（不在 <v> 里）
            if !inV { inInlineT = true }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inV || inInlineT { valueText += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "row":
            var row = [String](repeating: "", count: maxCol + 1)
            for (c, v) in rowCells { row[c] = v }
            rows.append(row)
        case "v":
            inV = false
        case "t":
            inInlineT = false
        case "c":
            let value: String
            if type == "s" {
                if let idx = Int(valueText.trimmingCharacters(in: .whitespaces)),
                   idx >= 0, idx < shared.count {
                    value = shared[idx]
                } else {
                    value = ""
                }
            } else {
                value = valueText
            }
            rowCells[col] = value
            if col > maxCol { maxCol = col }
        default:
            break
        }
    }

    /// "A1" → 0，"AB12" → 27
    private static func colIndex(_ ref: String) -> Int {
        var n = 0
        for ch in ref {
            if let a = ch.asciiValue, a >= 65, a <= 90 {
                n = n * 26 + Int(a - 64)
            } else if let a = ch.asciiValue, a >= 97, a <= 122 {
                n = n * 26 + Int(a - 96)
            } else {
                break
            }
        }
        return max(0, n - 1)
    }
}

// MARK: - 时间日志 Excel 导入（解析 + 合并落库）

enum ExcelImportError: LocalizedError {
    case notExcel
    case missingSheet(String)
    case badContent(String)
    case applyFailed(String)

    var errorDescription: String? {
        switch self {
        case .notExcel: return "选中的不是可读取的 Excel 导出文件"
        case .missingSheet(let n): return "Excel 里找不到「\(n)」工作表"
        case .badContent(let d): return "Excel 内容对不上：\(d)"
        case .applyFailed(let d): return "写入数据库失败：\(d)"
        }
    }
}

/// 分类：Lietae 只有两级，源数据最多三级——取首段为顶级、末段为子分类
struct ExcelCategory {
    let top: String
    /// 空 = 顶级分类
    let leaf: String
    let colorHex: String
    var isArchived: Bool

    var key: String { top + ExcelImport.catSeparator + leaf }
}

struct ExcelEvent {
    let start: Date
    let end: Date
    let catKey: String
    let note: String
}

struct ExcelTodo {
    let title: String
    let repeatRule: String?
    let dueDate: Date?
    let createdAt: Date?
}

struct ExcelImportPlan {
    var exportDate = Date()
    var categories: [ExcelCategory] = []
    var events: [ExcelEvent] = []
    var todos: [ExcelTodo] = []
    /// 无法解析 / 缺结束时间的行
    var skippedRows = 0
}

struct ExcelImportResult {
    var newCategories = 0
    var newEvents = 0
    var newTodos = 0
    var skippedExistingEvents = 0
    var skippedExistingTodos = 0
}

enum ExcelImport {
    static let catSeparator = "\u{1}"

    /// 全文件唯一的时间解析格式「yyyy-MM-dd HH:mm」。
    /// 静态缓存 + autoupdatingCurrent 时区（与 Fmt 的口径一致，换时区不会冻结旧值）
    private static let dateTimeF: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.timeZone = .autoupdatingCurrent
        return f
    }()

    // MARK: 解析

    static func parse(data: Data) throws -> ExcelImportPlan {
        let wb: XLSXWorkbook
        do { wb = try XLSXWorkbook(data: data) }
        catch { throw ExcelImportError.notExcel }

        var plan = ExcelImportPlan()
        plan.exportDate = exportDate(from: wb) ?? Date()

        // -- 时间记录（必需） --
        let evRows = try wb.sheetRows("时间记录")
        guard evRows.count > 1 else { throw ExcelImportError.badContent("「时间记录」工作表没有数据") }
        let evHeader = evRows[0].map { $0.trimmingCharacters(in: .whitespaces) }
        let iStart = evHeader.firstIndex(of: "开始时间")
        let iEnd = evHeader.firstIndex(of: "结束时间")
        let iCat = evHeader.firstIndex(of: "分类")
        guard let iStart, let iEnd, let iCat else {
            throw ExcelImportError.badContent("「时间记录」缺少 开始时间/结束时间/分类 列")
        }
        let iNote = evHeader.firstIndex(of: "备注")
        for row in evRows.dropFirst() {
            let s = cell(row, iStart)
            let e = cell(row, iEnd)
            guard let sd = dateTimeF.date(from: s),
                  let ed = dateTimeF.date(from: e),
                  ed > sd else {
                // 缺结束时间的是导出时仍在计时的记录，导入成「进行中」会让历史日期
                // 出现一条幽灵计时，直接跳过并计数
                plan.skippedRows += 1
                continue
            }
            plan.events.append(ExcelEvent(
                start: sd,
                end: ed,
                catKey: pathKey(cell(row, iCat)),
                note: cell(row, iNote)
            ))
        }

        // -- 分类清单（可选；缺了就从事件路径合成灰色分类） --
        if let catRows = try? wb.sheetRows("分类清单"), catRows.count > 1 {
            let h = catRows[0].map { $0.trimmingCharacters(in: .whitespaces) }
            let iPath = h.firstIndex(of: "层级路径")
            let iStatus = h.firstIndex(of: "状态")
            let iColor = h.firstIndex(of: "颜色")
            for row in catRows.dropFirst() {
                let segs = pathComponents(cell(row, iPath))
                guard let top = segs.first, !top.isEmpty else { continue }
                let leaf = segs.count > 1 ? segs[segs.count - 1] : ""
                let status = cell(row, iStatus)
                let archived = status.contains("隐藏") || status.contains("归档")
                let color = normalizeColor(cell(row, iColor))
                let key = top + catSeparator + leaf
                if let idx = plan.categories.firstIndex(where: { $0.key == key }) {
                    // 同名合并（源数据有跨层级重建的同名分类）：任一行启用就算启用
                    if !archived { plan.categories[idx].isArchived = false }
                } else {
                    plan.categories.append(ExcelCategory(
                        top: top, leaf: leaf, colorHex: color, isArchived: archived
                    ))
                }
            }
        }
        // 事件引用了清单之外的分类（防御分支）：补灰色未归档分类，保证事件不丢
        for e in plan.events where !e.catKey.isEmpty {
            if plan.categories.first(where: { $0.key == e.catKey }) == nil {
                let parts = e.catKey.components(separatedBy: catSeparator)
                plan.categories.append(ExcelCategory(
                    top: parts[0], leaf: parts.count > 1 ? parts[1] : "",
                    colorHex: "#8E8E93", isArchived: false
                ))
            }
        }

        // -- 待办事项（可选；只导「进行中」的模板，已完成的历史循环实例是日志不是待办） --
        if let todoRows = try? wb.sheetRows("待办事项"), todoRows.count > 1 {
            let h = todoRows[0].map { $0.trimmingCharacters(in: .whitespaces) }
            let iTitle = h.firstIndex(of: "标题")
            let iStatus = h.firstIndex(of: "状态")
            let iSched = h.firstIndex(of: "时间安排")
            let iRule = h.firstIndex(of: "重复规则")
            let iCreated = h.firstIndex(of: "创建时间")
            if let iTitle, let iStatus {
                for row in todoRows.dropFirst() {
                    guard cell(row, iStatus) == "进行中" else { continue }
                    let title = cell(row, iTitle)
                    guard !title.isEmpty else { continue }
                    plan.todos.append(ExcelTodo(
                        title: title,
                        repeatRule: iRule.flatMap { parseRepeatRule(cell(row, $0)) },
                        dueDate: iSched.flatMap { parseDueDate(cell(row, $0), base: plan.exportDate) },
                        createdAt: iCreated.flatMap { dateTimeF.date(from: cell(row, $0)) }
                    ))
                }
            }
        }

        return plan
    }

    // MARK: 落库（合并式：按内容去重，绝不动现有数据）

    static func apply(plan: ExcelImportPlan, in context: NSManagedObjectContext) throws -> ExcelImportResult {
        var result = ExcelImportResult()
        let existingCats = try context.fetch(NSFetchRequest<TimeCategory>(entityName: "TimeCategory"))
        var byKey: [String: TimeCategory] = [:]
        for c in existingCats { byKey[catKey(c)] = c }
        var nextOrder: Int32 = (existingCats.map { $0.order }.max() ?? 1000) + 1

        func makeCategory(name: String, colorHex: String, archived: Bool, parent: TimeCategory?) -> TimeCategory {
            let c = TimeCategory(context: context)
            c.id = UUID()
            c.name = name
            c.icon = "circle"
            c.colorHex = colorHex
            c.isArchived = archived
            c.order = nextOrder
            nextOrder += 1
            c.dailyTarget = 0
            c.parent = parent
            result.newCategories += 1
            return c
        }

        // 1. 顶级分类
        for cat in plan.categories where cat.leaf.isEmpty {
            if byKey[cat.key] == nil {
                byKey[cat.key] = makeCategory(name: cat.top, colorHex: cat.colorHex, archived: cat.isArchived, parent: nil)
            }
        }
        // 2. 子分类（顶级清单行缺失时用子分类颜色补建顶级）
        for cat in plan.categories where !cat.leaf.isEmpty {
            guard byKey[cat.key] == nil else { continue }
            var parent = byKey[cat.top + catSeparator]
            if parent == nil {
                parent = makeCategory(name: cat.top, colorHex: cat.colorHex, archived: cat.isArchived, parent: nil)
                byKey[cat.top + catSeparator] = parent
            }
            byKey[cat.key] = makeCategory(name: cat.leaf, colorHex: cat.colorHex, archived: cat.isArchived, parent: parent)
        }

        // 3. 时间记录：指纹 = 起止秒 + 分类 + 备注，与库里已有的比对去重
        let existingEvents = try context.fetch(NSFetchRequest<TimeEvent>(entityName: "TimeEvent"))
        var seen: Set<String> = []
        for e in existingEvents {
            let start = e.start ?? Date()
            let end = e.end ?? Date()
            seen.insert(eventFP(start: start, end: end, note: e.note, catKey: e.category.map { catKey($0) } ?? "未分类"))
        }
        for e in plan.events {
            let cat = e.catKey.isEmpty ? nil : byKey[e.catKey]
            let fp = eventFP(start: e.start, end: e.end, note: e.note, catKey: cat.map { catKey($0) } ?? "未分类")
            if seen.contains(fp) {
                result.skippedExistingEvents += 1
                continue
            }
            let ev = TimeEvent(context: context)
            ev.id = UUID()
            ev.note = e.note
            ev.start = e.start
            ev.end = e.end
            ev.category = cat
            seen.insert(fp)
            result.newEvents += 1
        }

        // 4. 待办：按「标题 + 重复规则」与已有去重
        let existingTodos = try context.fetch(NSFetchRequest<TodoItem>(entityName: "TodoItem"))
        var todoKeys: Set<String> = []
        for t in existingTodos { todoKeys.insert(t.title + "|" + (t.repeatRule ?? "-")) }
        for t in plan.todos {
            let key = t.title + "|" + (t.repeatRule ?? "-")
            if todoKeys.contains(key) {
                result.skippedExistingTodos += 1
                continue
            }
            let item = TodoItem(context: context)
            item.id = UUID()
            item.title = t.title
            item.isDone = false
            item.createdAt = t.createdAt
            item.dueDate = t.dueDate
            item.repeatRule = t.repeatRule
            item.lastDoneDate = nil
            item.repeatEndDate = nil
            todoKeys.insert(key)
            result.newTodos += 1
        }

        do {
            try context.save()
        } catch {
            // 单次 save 里全部是新增，失败整体回滚即可（没有删除/覆盖）
            context.rollback()
            throw ExcelImportError.applyFailed(error.localizedDescription)
        }
        return result
    }

    // MARK: 私有工具

    private static func catKey(_ c: TimeCategory) -> String {
        if let p = c.parent { return p.name + catSeparator + c.name }
        return c.name + catSeparator
    }

    private static func eventFP(start: Date, end: Date, note: String, catKey: String) -> String {
        "\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(catKey)|\(note)"
    }

    private static func cell(_ row: [String], _ index: Int?) -> String {
        guard let index, index >= 0, index < row.count else { return "" }
        return row[index].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func pathComponents(_ p: String) -> [String] {
        p.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// 三级路径取「首段 + 末段」；一级路径 leaf 为空
    private static func pathKey(_ p: String) -> String {
        let segs = pathComponents(p)
        guard let top = segs.first else { return "" }
        return top + catSeparator + (segs.count > 1 ? segs[segs.count - 1] : "")
    }

    /// "#FF228FBD"（AARRGGBB）→ "#228FBD"；异常回退默认灰
    private static func normalizeColor(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#") { t.removeFirst() }
        if t.count == 8 { t = String(t.suffix(6)) }
        guard t.count == 6, t.allSatisfy({ $0.isHexDigit }) else { return "#8E8E93" }
        return "#" + t.uppercased()
    }

    private static func exportDate(from wb: XLSXWorkbook) -> Date? {
        guard let rows = try? wb.sheetRows("导出概览") else { return nil }
        for row in rows.dropFirst() where cell(row, 0) == "导出时间" {
            return dateTimeF.date(from: cell(row, 1))
        }
        return nil
    }

    /// "每3天" → "day:3"；"每1个月的 1日" → "month:1"；"每小时" → "hour:1"；其他 → nil
    static func parseRepeatRule(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("每") else { return nil }
        var num = 0
        var idx = t.index(after: t.startIndex)
        while idx < t.endIndex, let d = t[idx].wholeNumberValue {
            num = num * 10 + d
            idx = t.index(after: idx)
        }
        if num <= 0 { num = 1 }
        if t.contains("小时") { return "hour:\(num)" }
        if t.contains("天") { return "day:\(num)" }
        if t.contains("周") || t.contains("星期") { return "week:\(num)" }
        if t.contains("个月") || t.contains("月") { return "month:\(num)" }
        if t.contains("年") { return "year:\(num)" }
        return nil
    }

    /// "今天 本周三 17:38" / "明天 本周四 21:40" / "11月30日 本周一 17:38"（无年份取离导出日最近的候选年）
    static func parseDueDate(_ s: String, base: Date) -> Date? {
        let parts = s.split(separator: " ").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let timePart = parts.last, timePart.contains(":") else { return nil }
        let hm = timePart.split(separator: ":")
        guard hm.count == 2, let h = Int(hm[0]), let m = Int(hm[1]) else { return nil }

        let cal = Calendar.current
        var day: Date?
        if let first = parts.first {
            switch first {
            case "今天": day = base
            case "明天": day = cal.date(byAdding: .day, value: 1, to: base)
            case "昨天": day = cal.date(byAdding: .day, value: -1, to: base)
            default:
                // "M月D日"：年取 base 年±1 里离 base 最近的一个
                let tokens = first
                    .replacingOccurrences(of: "月", with: " ")
                    .replacingOccurrences(of: "日", with: " ")
                    .split(separator: " ")
                    .compactMap { Int($0) }
                if tokens.count == 2 {
                    let year = cal.component(.year, from: base)
                    var best: Date?
                    for dy in -1...1 {
                        var comps = DateComponents()
                        comps.year = year + dy
                        comps.month = tokens[0]
                        comps.day = tokens[1]
                        if let cand = cal.date(from: comps) {
                            if best == nil || abs(cand.timeIntervalSince(base)) < abs(best!.timeIntervalSince(base)) {
                                best = cand
                            }
                        }
                    }
                    day = best
                }
            }
        }
        guard let day else { return nil }
        var comps = cal.dateComponents([.year, .month, .day], from: day)
        comps.hour = h
        comps.minute = m
        return cal.date(from: comps)
    }
}

// MARK: - 数据管理页里的「历史数据导入」区块（自包含）

struct ExcelImportControls: View {
    @Environment(\.managedObjectContext) private var context

    @State private var showImporter = false
    @State private var working = false
    @State private var pending: ExcelImportPlan?
    @State private var confirmImport = false
    @State private var message: String?
    @State private var messageToken = UUID()

    private static let xlsxType: UTType = {
        UTType("org.openxmlformats.spreadsheetml.sheet") ?? UTType(filenameExtension: "xlsx") ?? .data
    }()

    var body: some View {
        Section {
            Button {
                showImporter = true
            } label: {
                if working {
                    HStack {
                        Label("正在解析 Excel…", systemImage: "hourglass")
                        Spacer()
                        ProgressView()
                    }
                } else {
                    Label("从 Excel 导入历史数据", systemImage: "square.and.arrow.down.on.square")
                }
            }
            .disabled(working)

            if let message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .id(messageToken)
            }
        } header: {
            Label("历史数据", systemImage: "tray.and.arrow.down")
        } footer: {
            Text("支持时间日志类 App 导出的 Excel（含「时间记录」「分类清单」「待办事项」工作表）。合并式导入：按内容去重，现有数据不会被覆盖或删除；已完成的循环待办实例视为历史日志，不导入。")
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [Self.xlsxType]
        ) { result in
            handlePicked(result)
        }
        .confirmationDialog(
            "导入这份 Excel 里的历史数据？",
            isPresented: $confirmImport,
            titleVisibility: .visible
        ) {
            Button("导入") { runImport() }
            Button("取消", role: .cancel) {}
        } message: {
            if let pending {
                Text("解析出 \(pending.events.count) 条时间记录、\(pending.categories.count) 个分类、\(pending.todos.count) 个待办（另有 \(pending.skippedRows) 行无法解析已跳过）。与现有数据重复的内容会自动跳过。")
            }
        }
    }

    // MARK: 选文件 → 后台解析

    private func handlePicked(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let secured = url.startAccessingSecurityScopedResource()
        // Data(contentsOf:) 同步拷进内存后才释放安全作用域，异步阶段不依赖该 URL
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            working = true
            Task.detached(priority: .userInitiated) {
                let outcome: Result<ExcelImportPlan, Error>
                do { outcome = .success(try ExcelImport.parse(data: data)) }
                catch { outcome = .failure(error) }
                await MainActor.run {
                    working = false
                    switch outcome {
                    case .success(let plan):
                        if plan.events.isEmpty {
                            showMessage("Excel 中没有可导入的时间记录")
                        } else {
                            pending = plan
                            confirmImport = true
                        }
                    case .failure(let error):
                        showMessage("解析失败：\(error.localizedDescription)")
                    }
                }
            }
        } catch {
            showMessage("读取文件失败：\(error.localizedDescription)")
        }
    }

    private func runImport() {
        guard let plan = pending else { return }
        do {
            let r = try ExcelImport.apply(plan: plan, in: context)
            Haptics.success()
            showMessage("已导入：新增分类 \(r.newCategories) 个 · 时间记录 \(r.newEvents) 条（跳过已有 \(r.skippedExistingEvents) 条）· 待办 \(r.newTodos) 个")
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
