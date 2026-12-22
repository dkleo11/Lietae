import CoreData
import Foundation

/// 时间区间（半开区间 [start, end)）
struct EventTimeRange: Equatable {
    let start: Date
    let end: Date
}

/// 一次保存对某条冲突记录的改动，用于保存后提示用户
struct EventConflictChange: Equatable {
    /// 改动前所属分类名（nil = 未分类）
    let categoryName: String?
    let note: String
    let originalStart: Date
    /// 改动前终点；nil 表示改动前正在计时（end == nil）
    let originalEnd: Date?
    /// 改动后保留的时段：0 段 = 已完全覆盖移除，1 段 = 裁切/计时截断，2 段 = 中间被拆开
    let keptRanges: [EventTimeRange]
}

struct EventConflictReport: Equatable {
    /// 本次手动保存（原样保留）的新时段
    let start: Date
    let end: Date
    let changes: [EventConflictChange]
    var hasChanges: Bool { !changes.isEmpty }
}

enum EventConflictError: Error {
    /// 编辑目标已被删除/换库，不能写入（也不能只改冲突记录）
    case targetUnavailable
    /// 冲突查询失败：不能当成「没有冲突」继续保存
    case fetchFailed(Error)
    case saveFailed(Error)
}

/// 时间记录保存时的冲突裁决：手动保存的时段 [newStart, newEnd) 原样优先。
///
/// 规则：
/// - 其它已结束记录只裁掉重叠部分：头被压 → 起点改到 newEnd；尾被压 → 终点改到 newStart；
///   新区间夹在中间 → 拆成头段（原对象）+ 尾段（新对象，沿用分类/备注）；完全覆盖 → 删除。
/// - 全部按半开区间判断：end == newStart 或 start == newEnd 的相邻记录不碰。
/// - 正在计时的记录（end == nil）与新区间相交时以 newStart 结束（不续计）；
///   若它本来就在 newStart 或之后开始（裁到 newStart 没有正时长），则整条移除、不造零/负段。
/// - 只取真正与新区间有交集的记录，不按「日期 ±1 天」窗口误扫/误改其它日期。
/// - 本记录与所有冲突改动在同一次 Core Data save 中提交；失败回滚并抛错，
///   删除回调也推迟到 save 成功之后，避免半截写入或外部映射被提前清掉。
enum EventConflictResolver {
    @discardableResult
    static func saveTakingPriority(
        target: TimeEvent?,
        newStart: Date,
        newEnd: Date,
        category: TimeCategory?,
        note: String,
        in context: NSManagedObjectContext,
        onDelete: ((UUID) -> Void)? = nil,
        save: (NSManagedObjectContext) throws -> Void = { try $0.save() }
    ) throws -> EventConflictReport {
        if let target {
            guard target.managedObjectContext === context, !target.isDeleted else {
                throw EventConflictError.targetUnavailable
            }
        }

        let start = newStart
        let end = max(newEnd, newStart)
        let conflicts: [TimeEvent] = end > start
            ? try fetchConflicts(from: start, to: end, target: target, in: context)
            : []

        var deletedIDs: [UUID] = []
        var changes: [EventConflictChange] = []

        for other in conflicts {
            guard !other.isDeleted, other.managedObjectContext === context,
                  let otherStart = other.start else { continue }
            let categoryName = other.category?.name
            let otherNote = other.note

            if let otherEnd = other.end {
                // 已结束记录：只裁重叠部分（零时长记录没有正区间，不算重叠）
                guard otherEnd > otherStart, otherStart < end, otherEnd > start else { continue }
                if otherStart >= start && otherEnd <= end {
                    // 完全覆盖
                    if let id = other.id { deletedIDs.append(id) }
                    context.delete(other)
                    changes.append(EventConflictChange(
                        categoryName: categoryName,
                        note: otherNote,
                        originalStart: otherStart,
                        originalEnd: otherEnd,
                        keptRanges: []
                    ))
                } else if otherStart < start && otherEnd <= end {
                    // 尾巴被压：保留头段
                    other.end = start
                    changes.append(EventConflictChange(
                        categoryName: categoryName,
                        note: otherNote,
                        originalStart: otherStart,
                        originalEnd: otherEnd,
                        keptRanges: [EventTimeRange(start: otherStart, end: start)]
                    ))
                } else if otherStart >= start && otherEnd > end {
                    // 头被压：保留尾段
                    other.start = end
                    changes.append(EventConflictChange(
                        categoryName: categoryName,
                        note: otherNote,
                        originalStart: otherStart,
                        originalEnd: otherEnd,
                        keptRanges: [EventTimeRange(start: end, end: otherEnd)]
                    ))
                } else if otherStart < start && otherEnd > end {
                    // 新区间夹在对方中间：头段留在原记录，尾段另建一条（新 UUID、沿用分类与备注）
                    other.end = start
                    let tail = TimeEvent(context: context)
                    tail.id = UUID()
                    tail.start = end
                    tail.end = otherEnd
                    tail.note = otherNote
                    tail.category = other.category
                    changes.append(EventConflictChange(
                        categoryName: categoryName,
                        note: otherNote,
                        originalStart: otherStart,
                        originalEnd: otherEnd,
                        keptRanges: [
                            EventTimeRange(start: otherStart, end: start),
                            EventTimeRange(start: end, end: otherEnd),
                        ]
                    ))
                }
            } else {
                // 正在计时：以新时段起点结束；没有正时长则完全覆盖移除
                guard otherStart < end else { continue }
                if otherStart < start {
                    other.end = start
                    changes.append(EventConflictChange(
                        categoryName: categoryName,
                        note: otherNote,
                        originalStart: otherStart,
                        originalEnd: nil,
                        keptRanges: [EventTimeRange(start: otherStart, end: start)]
                    ))
                } else {
                    if let id = other.id { deletedIDs.append(id) }
                    context.delete(other)
                    changes.append(EventConflictChange(
                        categoryName: categoryName,
                        note: otherNote,
                        originalStart: otherStart,
                        originalEnd: nil,
                        keptRanges: []
                    ))
                }
            }
        }

        // 手动保存的本记录原样写入（新建或更新原对象，保留原 id）
        let saved: TimeEvent
        if let target {
            saved = target
        } else {
            saved = TimeEvent(context: context)
            saved.id = UUID()
        }
        saved.start = start
        saved.end = end
        saved.note = note
        saved.category = category

        do {
            try save(context)
        } catch {
            // 整笔回滚：目标与所有冲突记录的改动都不留在 context 里
            context.rollback()
            throw EventConflictError.saveFailed(error)
        }

        // 落库成功后再清系统日历映射/记墓碑，避免保存失败却提前破坏映射
        if let onDelete {
            for id in deletedIDs { onDelete(id) }
        }

        return EventConflictReport(start: start, end: end, changes: changes)
    }

    /// 精确取与 [start, end) 有交集的其它记录：
    /// - 已结束：start < end 且 end > start（半开，端点相接不算）
    /// - 计时中：start < end（无终点，视为延伸到无限；start == end 相邻不算）
    /// 不再用「前后各 1 天」窗口，避免大于 1 天的跨日记录被漏掉、也避免误扫无关日期。
    private static func fetchConflicts(
        from start: Date,
        to end: Date,
        target: TimeEvent?,
        in context: NSManagedObjectContext
    ) throws -> [TimeEvent] {
        let request = NSFetchRequest<TimeEvent>(entityName: "TimeEvent")
        request.predicate = NSPredicate(
            format: "(start != nil AND end != nil AND start < %@ AND end > %@) OR (start != nil AND end == nil AND start < %@)",
            end as NSDate, start as NSDate, end as NSDate
        )
        let fetched: [TimeEvent]
        do {
            fetched = try context.fetch(request)
        } catch {
            throw EventConflictError.fetchFailed(error)
        }
        return fetched
            .filter { other in
                if let target, other === target { return false }
                return !other.isDeleted && other.managedObjectContext === context
            }
            .sorted { a, b in
                let as_ = a.start ?? .distantPast
                let bs = b.start ?? .distantPast
                if as_ != bs { return as_ < bs }
                // 同起点稳定排序，提示文案顺序可复现
                return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
            }
    }
}
