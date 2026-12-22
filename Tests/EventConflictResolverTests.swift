import CoreData
import Foundation

// 独立红绿测试：编译 LT/EventConflictResolver.swift + 本目录测试支持文件后直接运行。
// 覆盖：裁切两侧、夹在中间拆分（保留分类/备注）、完全覆盖、半开相邻不碰、
//       正在计时记录以 A 起点结束 / 无正时长完全移除、跨日、已有目标移动、保存失败回滚。

private var passedChecks = 0
private var failedChecks = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if condition() {
        passedChecks += 1
    } else {
        failedChecks += 1
        print("  FAIL: \(message)")
    }
}

private func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual == expected {
        passedChecks += 1
    } else {
        failedChecks += 1
        print("  FAIL: \(message) — 实际 \(actual)，期望 \(expected)")
    }
}

private struct SimulatedSaveError: Error {}

@main
struct EventConflictResolverTestRunner {
    static func main() {
        let tests: [(String, () throws -> Void)] = [
            ("裁切两侧：头被裁 / 尾被裁，保留分类备注", testTrimBothSides),
            ("拆分：新区间夹在中间拆两段，保留分类备注与头段 id", testSplitMiddle),
            ("完全覆盖：区间内记录移除并登记删除", testFullyCoveredRemoved),
            ("半开相邻：端点相接不碰", testAdjacentHalfOpenUntouched),
            ("计时截断：正在计时 B 在 A 起点结束", testRunningTruncatedAtStart),
            ("计时完全覆盖：B 不早于 A 起点则移除且不造负段", testRunningCovered),
            ("跨日：跨零点事件正确拆分/裁切，其他日期不受影响", testCrossDay),
            ("已有目标：移动时间保留原对象 id，并裁掉新时间冲突", testExistingTargetMoved),
            ("已有目标：自身旧区间落在新区间内也不算冲突", testExistingTargetOverlappingOwnNewRangeIsNotAConflict),
            ("保存失败回滚：目标与冲突记录都不留半截改动", testAtomicRollback),
            ("零时长 A：不碰任何记录", testZeroLengthTargetNoConflicts),
        ]

        for (name, body) in tests {
            let before = failedChecks
            print("• \(name)")
            do {
                try body()
            } catch {
                failedChecks += 1
                print("  FAIL: 抛出意外错误 \(error)")
            }
            if failedChecks == before { print("  PASS") }
        }

        print("\n检查通过 \(passedChecks) 项，失败 \(failedChecks) 项")
        if failedChecks > 0 { exit(1) }
    }

    // MARK: - 用例

    static func testTrimBothSides() throws {
        let store = TestContext()
        let tailTrimmed = store.event(
            T(22, 11), T(22, 12, 30),
            category: "家务", note: "家务、梳洗", id: UUID()
        )
        let headTrimmed = store.event(
            T(22, 12, 30), T(22, 14),
            category: "工作", note: "写报告", id: UUID()
        )
        let tailID = tailTrimmed.id!
        let headID = headTrimmed.id!
        store.save()

        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("家务"), note: "手动补录",
            in: store.context
        )

        check(report.hasChanges, "报告应包含改动")
        checkEqual(report.changes.count, 2, "应改动两条记录")
        checkEqual(report.start, T(22, 12), "报告新时段起点")
        checkEqual(report.end, T(22, 13), "报告新时段终点")

        let all = store.events()
        checkEqual(all.count, 3, "裁剪后应为 原两条 + 新 A")
        let saved = all.first { $0.note == "手动补录" }
        check(saved != nil, "新 A 应已保存")
        checkEqual(saved?.start, T(22, 12), "A 起点原样")
        checkEqual(saved?.end, T(22, 13), "A 终点原样")
        checkEqual(saved?.category?.name, "家务", "A 分类")

        let t = all.first { $0.id == tailID }
        check(t != nil, "尾被裁的记录应保留")
        checkEqual(t?.start, T(22, 11), "尾被裁：起点不动")
        checkEqual(t?.end, T(22, 12), "尾被裁：终点裁到 A 起点")
        checkEqual(t?.note, "家务、梳洗", "尾被裁：备注保留")
        checkEqual(t?.category?.name, "家务", "尾被裁：分类保留")

        let h = all.first { $0.id == headID }
        check(h != nil, "头被裁的记录应保留")
        checkEqual(h?.start, T(22, 13), "头被裁：起点裁到 A 终点")
        checkEqual(h?.end, T(22, 14), "头被裁：终点不动")
        checkEqual(h?.note, "写报告", "头被裁：备注保留")
        checkEqual(h?.category?.name, "工作", "头被裁：分类保留")

        let tailChange = report.changes.first { $0.originalStart == T(22, 11) }
        checkEqual(tailChange?.originalEnd, T(22, 12, 30), "报告原时段")
        checkEqual(tailChange?.keptRanges, [EventTimeRange(start: T(22, 11), end: T(22, 12))], "报告保留时段")
        let headChange = report.changes.first { $0.originalStart == T(22, 12, 30) }
        checkEqual(headChange?.keptRanges, [EventTimeRange(start: T(22, 13), end: T(22, 14))], "报告保留时段")
    }

    static func testSplitMiddle() throws {
        let store = TestContext()
        let b = store.event(
            T(22, 11), T(22, 14),
            category: "家务", note: "家务、梳洗", id: UUID()
        )
        let originalID = b.id!
        store.save()

        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("工作"), note: "新记录",
            in: store.context
        )

        let all = store.events()
        checkEqual(all.count, 3, "拆分后应为 头段 + A + 尾段")
        let head = all.first { $0.id == originalID }
        check(head != nil, "头段沿用原对象 id")
        checkEqual(head?.start, T(22, 11), "头段起点")
        checkEqual(head?.end, T(22, 12), "头段终点到 A 起点")
        checkEqual(head?.note, "家务、梳洗", "头段保留备注")
        checkEqual(head?.category?.name, "家务", "头段保留分类")

        let tail = all.first { $0.start == T(22, 13) && $0.end == T(22, 14) }
        check(tail != nil, "尾段应新建")
        check(tail?.id != originalID, "尾段使用新 id")
        checkEqual(tail?.note, "家务、梳洗", "尾段保留备注")
        checkEqual(tail?.category?.name, "家务", "尾段保留分类")

        let saved = all.first { $0.note == "新记录" }
        checkEqual(saved?.start, T(22, 12), "A 起点")
        checkEqual(saved?.end, T(22, 13), "A 终点")

        checkEqual(report.changes.count, 1, "报告一条拆分")
        checkEqual(report.changes.first?.keptRanges, [
            EventTimeRange(start: T(22, 11), end: T(22, 12)),
            EventTimeRange(start: T(22, 13), end: T(22, 14)),
        ], "报告拆分段")
    }

    static func testFullyCoveredRemoved() throws {
        let store = TestContext()
        let b = store.event(
            T(22, 12, 10), T(22, 12, 50),
            category: "家务", note: "家务、梳洗", id: UUID()
        )
        let deletedID = b.id!
        store.save()

        var unmapped: [UUID] = []
        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("工作"), note: "新记录",
            in: store.context,
            onDelete: { unmapped.append($0) }
        )

        let all = store.events()
        checkEqual(all.count, 1, "完全覆盖后只剩 A")
        check(all.allSatisfy { $0.id != deletedID }, "被覆盖记录已删除")
        checkEqual(all.first?.note, "新记录", "A 已保存")
        checkEqual(unmapped, [deletedID], "删除回调应收到被移除记录的 id")

        checkEqual(report.changes.count, 1, "报告一条移除")
        checkEqual(report.changes.first?.keptRanges, [], "移除后无保留时段")
        checkEqual(report.changes.first?.originalStart, T(22, 12, 10), "报告原起点")
        checkEqual(report.changes.first?.originalEnd, T(22, 12, 50), "报告原终点")
        checkEqual(report.changes.first?.categoryName, "家务", "报告分类")
        checkEqual(report.changes.first?.note, "家务、梳洗", "报告备注")
    }

    static func testAdjacentHalfOpenUntouched() throws {
        let store = TestContext()
        let before = store.event(T(22, 11), T(22, 12), category: "家务", note: "前一条", id: UUID())
        let after = store.event(T(22, 13), T(22, 14), category: "工作", note: "后一条", id: UUID())
        let farAway = store.event(T(21, 12), T(21, 13), category: "学习", note: "前一天", id: UUID())
        let beforeID = before.id!
        let afterID = after.id!
        let farID = farAway.id!
        store.save()

        var unmapped: [UUID] = []
        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("工作"), note: "新记录",
            in: store.context,
            onDelete: { unmapped.append($0) }
        )

        check(!report.hasChanges, "半开相邻不应产生改动报告")
        checkEqual(unmapped.count, 0, "相邻不应触发删除")
        let all = store.events()
        checkEqual(all.count, 4, "原记录 + A 全部保留")
        let b = all.first { $0.id == beforeID }
        checkEqual(b?.start, T(22, 11), "前一条起点不变")
        checkEqual(b?.end, T(22, 12), "前一条终点不变")
        let a = all.first { $0.id == afterID }
        checkEqual(a?.start, T(22, 13), "后一条起点不变")
        checkEqual(a?.end, T(22, 14), "后一条终点不变")
        let f = all.first { $0.id == farID }
        checkEqual(f?.start, T(21, 12), "前一天记录不变")
        checkEqual(f?.end, T(21, 13), "前一天记录不变")
    }

    static func testRunningTruncatedAtStart() throws {
        let store = TestContext()
        let running = store.event(
            T(22, 11, 30), nil,
            category: "梳洗", note: "梳洗", id: UUID()
        )
        let runningID = running.id!
        store.save()

        var unmapped: [UUID] = []
        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("家务"), note: "新记录",
            in: store.context,
            onDelete: { unmapped.append($0) }
        )

        checkEqual(unmapped.count, 0, "被截断的计时记录不应删除")
        let all = store.events()
        checkEqual(all.count, 2, "A 与截断后的计时记录都应保留")
        let b = all.first { $0.id == runningID }
        check(b != nil, "计时记录仍在")
        checkEqual(b?.start, T(22, 11, 30), "计时记录起点不变")
        checkEqual(b?.end, T(22, 12), "计时记录以 A 起点结束")
        check(b?.end != nil, "计时记录不再续计")
        checkEqual(b?.note, "梳洗", "计时记录备注保留")
        checkEqual(b?.category?.name, "梳洗", "计时记录分类保留")

        checkEqual(report.changes.count, 1, "报告一条计时截断")
        let change = report.changes.first
        checkEqual(change?.originalEnd, nil, "报告标记原为计时中")
        checkEqual(change?.keptRanges, [EventTimeRange(start: T(22, 11, 30), end: T(22, 12))], "报告保留时段")
    }

    static func testRunningCovered() throws {
        let store = TestContext()
        let equalStart = store.event(T(22, 12), nil, category: "梳洗", note: "正好起点", id: UUID())
        let inside = store.event(T(22, 12, 30), nil, category: "梳洗", note: "区间内开始", id: UUID())
        let adjacentAfter = store.event(T(22, 13), nil, category: "学习", note: "A 结束才开始的计时", id: UUID())
        let id1 = equalStart.id!
        let id2 = inside.id!
        let id3 = adjacentAfter.id!
        store.save()

        var unmapped: [UUID] = []
        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("家务"), note: "新记录",
            in: store.context,
            onDelete: { unmapped.append($0) }
        )

        checkEqual(Set(unmapped), Set([id1, id2]), "无正时长的计时记录应移除并登记删除")
        let all = store.events()
        checkEqual(all.count, 2, "只剩 A 与 A 结束才开始的计时记录")
        check(all.allSatisfy { $0.id != id1 && $0.id != id2 }, "无正时长计时记录已删除")
        let later = all.first { $0.id == id3 }
        check(later != nil, "A 结束之后才开始的计时记录不受影响")
        checkEqual(later?.end, nil, "不受影响的计时记录仍在计时")
        check(all.allSatisfy { ($0.start ?? .distantPast) < ($0.end ?? .distantFuture) || $0.end == nil },
              "不应产生零/负时长段")

        checkEqual(report.changes.count, 2, "报告两条移除")
        check(report.changes.allSatisfy { $0.originalEnd == nil && $0.keptRanges.isEmpty },
              "两条均报告为原计时记录且无保留时段")
    }

    static func testCrossDay() throws {
        let store = TestContext()
        // 22:00 → 次日 02:00，被 A（当日 23:30 → 次日 00:30）从中间拆开
        let overnight = store.event(T(22, 22), T(23, 2), category: "睡眠", note: "跨夜", id: UUID())
        let otherDay = store.event(T(21, 20), T(21, 21), category: "学习", note: "前一天", id: UUID())
        // 次日 00:15 → 01:00，头被 A 裁掉
        let nextDayHead = store.event(T(23, 0, 15), T(23, 1), category: "工作", note: "次日", id: UUID())
        // 次日 00:30 → 01:30，与 A 终点相邻，不碰
        let nextDayAdjacent = store.event(T(23, 0, 30), T(23, 1, 30), category: "娱乐", note: "相邻", id: UUID())
        let overnightID = overnight.id!
        let otherID = otherDay.id!
        let headID = nextDayHead.id!
        let adjacentID = nextDayAdjacent.id!
        store.save()

        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 23, 30), newEnd: T(23, 0, 30),
            category: store.category("家务"), note: "跨夜新记录",
            in: store.context
        )

        let all = store.events()
        checkEqual(all.count, 6, "跨夜拆分后：头段 + A + 尾段 + 前一天 + 次日裁切 + 相邻")
        let head = all.first { $0.id == overnightID }
        checkEqual(head?.start, T(22, 22), "跨夜头段起点")
        checkEqual(head?.end, T(22, 23, 30), "跨夜头段终点")
        checkEqual(head?.note, "跨夜", "跨夜头段备注")
        let tail = all.first { $0.start == T(23, 0, 30) && $0.note == "跨夜" }
        check(tail != nil, "跨夜尾段应新建")
        checkEqual(tail?.end, T(23, 2), "跨夜尾段终点")
        checkEqual(tail?.category?.name, "睡眠", "跨夜尾段分类")
        check(tail?.id != overnightID, "跨夜尾段新 id")

        let other = all.first { $0.id == otherID }
        checkEqual(other?.start, T(21, 20), "前一天记录不受影响")
        checkEqual(other?.end, T(21, 21), "前一天记录不受影响")
        let h = all.first { $0.id == headID }
        checkEqual(h?.start, T(23, 0, 30), "次日头被裁到 A 终点")
        checkEqual(h?.end, T(23, 1), "次日记录终点不变")
        let adj = all.first { $0.id == adjacentID }
        checkEqual(adj?.start, T(23, 0, 30), "次日相邻记录起点不变")
        checkEqual(adj?.end, T(23, 1, 30), "次日相邻记录终点不变")

        checkEqual(report.changes.count, 2, "报告跨夜拆分 + 次日裁切")
        check(report.changes.allSatisfy { $0.note != "前一天" && $0.note != "相邻" }, "报告不含未受影响日期")
    }

    static func testExistingTargetMoved() throws {
        let store = TestContext()
        let target = store.event(T(22, 9), T(22, 10), category: "家务", note: "原备注", id: UUID())
        let other = store.event(T(22, 12, 30), T(22, 14), category: "工作", note: "写报告", id: UUID())
        let targetID = target.id!
        let otherID = other.id!
        store.save()

        let report = try EventConflictResolver.saveTakingPriority(
            target: target,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("家务"), note: "改后备注",
            in: store.context
        )

        let all = store.events()
        checkEqual(all.count, 2, "移动目标并裁切后仍为两条")
        let a = all.first { $0.id == targetID }
        check(a != nil, "目标保留原对象 id")
        checkEqual(a?.start, T(22, 12), "目标新起点")
        checkEqual(a?.end, T(22, 13), "目标新终点")
        checkEqual(a?.note, "改后备注", "目标备注更新")
        let o = all.first { $0.id == otherID }
        checkEqual(o?.start, T(22, 13), "重叠记录头裁到目标终点")
        checkEqual(o?.end, T(22, 14), "重叠记录终点不变")
        checkEqual(report.changes.count, 1, "报告一条裁切")
    }

    static func testExistingTargetOverlappingOwnNewRangeIsNotAConflict() throws {
        let store = TestContext()
        // 目标旧区间本就在新区间内部：不能把自己当成冲突记录删掉/裁掉
        let target = store.event(T(22, 12, 15), T(22, 12, 45), category: "家务", note: "原", id: UUID())
        let other = store.event(T(22, 12, 30), T(22, 14), category: "工作", note: "其它", id: UUID())
        let targetID = target.id!
        let otherID = other.id!
        store.save()

        let report = try EventConflictResolver.saveTakingPriority(
            target: target,
            newStart: T(22, 12), newEnd: T(22, 13),
            category: store.category("家务"), note: "新",
            in: store.context
        )

        let all = store.events()
        checkEqual(all.count, 2, "目标 + 其它记录共两条")
        let a = all.first { $0.id == targetID }
        check(a != nil, "目标仍是原对象")
        checkEqual(a?.start, T(22, 12), "目标原样扩展到新起点")
        checkEqual(a?.end, T(22, 13), "目标原样扩展到新终点")
        checkEqual(a?.note, "新", "目标备注已更新")
        let o = all.first { $0.id == otherID }
        checkEqual(o?.start, T(22, 13), "其它记录头被裁")
        checkEqual(o?.end, T(22, 14), "其它记录终点不变")
        checkEqual(report.changes.count, 1, "只报告其它记录")
        check(report.changes.allSatisfy { $0.note == "其它" }, "目标自身不在改动报告里")
    }

    static func testAtomicRollback() throws {
        let store = TestContext()
        let target = store.event(T(22, 9), T(22, 10), category: "家务", note: "原记录", id: UUID())
        let ended = store.event(T(22, 11), T(22, 12, 30), category: "工作", note: "会被裁", id: UUID())
        let running = store.event(T(22, 11, 45), nil, category: "梳洗", note: "计时中", id: UUID())
        let targetID = target.id!
        let endedID = ended.id!
        let runningID = running.id!
        let covered = store.event(T(22, 12, 20), T(22, 12, 40), category: "学习", note: "会被完全覆盖", id: UUID())
        let coveredID = covered.id!
        store.save()

        var unmapped: [UUID] = []
        var threw = false
        do {
            _ = try EventConflictResolver.saveTakingPriority(
                target: target,
                newStart: T(22, 12), newEnd: T(22, 13),
                category: store.category("家务"), note: "改后备注",
                in: store.context,
                onDelete: { unmapped.append($0) },
                save: { _ in throw SimulatedSaveError() }
            )
        } catch EventConflictError.saveFailed {
            threw = true
        } catch {
            check(false, "应抛出 saveFailed，实际 \(error)")
        }
        check(threw, "保存失败应抛出 saveFailed")
        checkEqual(unmapped.count, 0, "保存失败时不应触发删除回调/清映射")

        // 回滚后所有对象恢复原状，没有半截写入的拆分尾段 / 删除
        let all = store.events()
        checkEqual(all.count, 4, "回滚后仍为原四条记录")
        let t = all.first { $0.id == targetID }
        checkEqual(t?.start, T(22, 9), "目标起点已回滚")
        checkEqual(t?.end, T(22, 10), "目标终点已回滚")
        checkEqual(t?.note, "原记录", "目标备注已回滚")
        let e = all.first { $0.id == endedID }
        checkEqual(e?.start, T(22, 11), "已结束记录起点未被裁")
        checkEqual(e?.end, T(22, 12, 30), "已结束记录终点未被裁")
        let c = all.first { $0.id == coveredID }
        check(c != nil, "会被完全覆盖的记录已回滚保留")
        checkEqual(c?.start, T(22, 12, 20), "完全覆盖记录起点回滚")
        checkEqual(c?.end, T(22, 12, 40), "完全覆盖记录终点回滚")
        let r = all.first { $0.id == runningID }
        check(r != nil, "计时记录未被删除")
        checkEqual(r?.end, nil, "计时记录仍为计时中")
        check(all.allSatisfy { $0.note != "改后备注" }, "目标新备注未落库")
        checkEqual(store.context.hasChanges, false, "回滚后 context 无残留改动")

        // 新建目标的路径同样整笔回滚：不留下插入一半的新对象/尾段
        do {
            _ = try EventConflictResolver.saveTakingPriority(
                target: nil,
                newStart: T(22, 12), newEnd: T(22, 13),
                category: store.category("家务"), note: "新建失败",
                in: store.context,
                save: { _ in throw SimulatedSaveError() }
            )
            check(false, "新建目标保存失败也应抛错")
        } catch EventConflictError.saveFailed {
            // 预期
        } catch {
            check(false, "新建目标应抛出 saveFailed，实际 \(error)")
        }
        let after = store.events()
        checkEqual(after.count, 4, "新建目标回滚后仍为原四条记录")
        check(after.allSatisfy { $0.note != "新建失败" }, "新建目标未落库")
    }

    static func testZeroLengthTargetNoConflicts() throws {
        let store = TestContext()
        let ended = store.event(T(22, 11), T(22, 13), category: "工作", note: "已有", id: UUID())
        let running = store.event(T(22, 11, 30), nil, category: "梳洗", note: "计时", id: UUID())
        let endedID = ended.id!
        let runningID = running.id!
        store.save()

        let report = try EventConflictResolver.saveTakingPriority(
            target: nil,
            newStart: T(22, 12), newEnd: T(22, 12),
            category: store.category("家务"), note: "零时长",
            in: store.context
        )

        check(!report.hasChanges, "零时长区间是空集，不产生冲突")
        let all = store.events()
        checkEqual(all.count, 3, "原记录 + 零时长 A 共三条")
        let e = all.first { $0.id == endedID }
        checkEqual(e?.start, T(22, 11), "已结束记录不变")
        checkEqual(e?.end, T(22, 13), "已结束记录不变")
        let r = all.first { $0.id == runningID }
        checkEqual(r?.end, nil, "计时记录仍计时")
    }
}
