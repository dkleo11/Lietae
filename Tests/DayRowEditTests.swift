import CoreData
import Foundation

@main
struct DayRowEditTests {
    private static var failures = 0

    private static func check(_ condition: Bool, _ message: String) {
        if condition {
            print("PASS: \(message)")
        } else {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func main() {
        // 1. 日页要点行：点圆圈右边的白色行打开编辑；圆圈永远只切换完成；时间线卡旧行为不变
        do {
            check(PlanPointRowEditPolicy.rowTap(editsOnRowTap: true) == .editPlan,
                  "day plan row tap opens edit when row edit mode is enabled")
            check(PlanPointRowEditPolicy.rowTap(editsOnRowTap: false) == .toggleDone,
                  "legacy row tap (timeline card) still toggles completion")
            check(PlanPointRowEditPolicy.circleTap() == .toggleDone,
                  "left completion circle only toggles completion, never opens editor")
        }

        // 2. 日页行编辑目标：未排计划保持未排、不启用删除（沿用时间线 ⓘ 的保持未排模式）
        do {
            check(PlanPointRowEditPolicy.preservesUnscheduled(isScheduled: false),
                  "unscheduled plan row target preserves unscheduled state")
            check(!PlanPointRowEditPolicy.preservesUnscheduled(isScheduled: true),
                  "scheduled plan row target does not use unscheduled-preserve mode")
            check(!PlanPointRowEditPolicy.allowsDelete(),
                  "day plan row edit target does not enable delete")

            let action = PlanEditSchedulePolicy.action(
                existingIsScheduled: false,
                preservesUnscheduled: PlanPointRowEditPolicy.preservesUnscheduled(isScheduled: false),
                scheduleEnabled: false,
                startMinute: 540,
                endMinute: 600
            )
            check(action == .preserveUnscheduled,
                  "editing only text from day row keeps unscheduled plan unscheduled")

            let optIn = PlanEditSchedulePolicy.action(
                existingIsScheduled: false,
                preservesUnscheduled: PlanPointRowEditPolicy.preservesUnscheduled(isScheduled: false),
                scheduleEnabled: true,
                startMinute: 540,
                endMinute: 600
            )
            check(optIn == .set(startMinute: 540, endMinute: 600),
                  "explicitly enabling schedule in editor still schedules the plan")
        }

        if failures > 0 {
            print("RESULT: \(failures) FAILED")
            exit(1)
        }
        print("RESULT: ALL PASSED")
    }
}
