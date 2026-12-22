#!/usr/bin/env bash
# 独立逻辑测试：不启动模拟器/真机，直接用 macOS SDK 编译运行。
# 抽取 TodoScreen.swift / PlanDayView.swift 中带 >>> / <<< 标记的纯逻辑块，
# 连同 LT/Persistence.swift 一起编译成命令行测试程序；
# 末尾再做源码级入口约束检查（删除入口只能来自时间线）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lt-timeline-info-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

extract_block() {
    local file="$1" start="$2" end="$3" out="$4"
    {
        printf 'import CoreData\nimport Foundation\n\n'
        awk -v s="$start" -v e="$end" '
            $0 == s { extracting = 1 }
            extracting { print }
            $0 == e { extracting = 0; exit }
        ' "$ROOT/$file"
    } > "$out"
}

extract_block "LT/TodoScreen.swift" "// >>> TodoDeleteActions" "// <<< TodoDeleteActions" "$WORK/TodoDeleteActions.swift"
extract_block "LT/PlanDayView.swift" "// >>> PlanInfoActions" "// <<< PlanInfoActions" "$WORK/PlanInfoActions.swift"

if [ ! -s "$WORK/TodoDeleteActions.swift" ] || ! grep -q "enum TodoDeleteCopy" "$WORK/TodoDeleteActions.swift" || ! grep -q "enum TodoDeleteAction" "$WORK/TodoDeleteActions.swift"; then
    echo "错误：LT/TodoScreen.swift 中找不到 TodoDeleteActions 源码块" >&2
    exit 2
fi
if [ ! -s "$WORK/PlanInfoActions.swift" ] || ! grep -q "enum PlanEditSchedulePolicy" "$WORK/PlanInfoActions.swift" || ! grep -q "enum PlanDeleteAction" "$WORK/PlanInfoActions.swift"; then
    echo "错误：LT/PlanDayView.swift 中找不到 PlanInfoActions 源码块" >&2
    exit 2
fi

cat > "$WORK/TestStubs.swift" <<'EOF'
import SwiftUI

enum CloudSync {
    static let stampBypassUserInfoKey = "bypass"
}

extension Color {
    init(hex: String) { self = .gray }
}
EOF

SDK="$(xcrun --sdk macosx --show-sdk-path)"
swiftc -swift-version 5 \
    -sdk "$SDK" \
    "$ROOT/LT/Persistence.swift" \
    "$WORK/TestStubs.swift" \
    "$WORK/TodoDeleteActions.swift" \
    "$WORK/PlanInfoActions.swift" \
    "$ROOT/tests/TimelineInfoDeleteTests.swift" \
    -o "$WORK/TimelineInfoDeleteTests"

"$WORK/TimelineInfoDeleteTests"

fail=0
expect_contains() {
    if ! grep -Fq "$2" "$ROOT/$1"; then
        echo "FAIL: $1 缺少约束：$2"
        fail=1
    else
        echo "PASS: $1 包含约束：$2"
    fi
}
expect_not_contains() {
    if grep -Fq "$2" "$ROOT/$1"; then
        echo "FAIL: $1 不应包含：$2"
        fail=1
    else
        echo "PASS: $1 不包含：$2"
    fi
}

# 仅时间线计划卡启用 i；PlanDayView 自身调用点不启用
expect_contains "LT/TimelineScreen.swift" "allowsInfoEdit: true"
expect_not_contains "LT/PlanDayView.swift" "allowsInfoEdit: true"

# 计划编辑器的删除只从 PlanPointRow 的 i 入口传给目标；长按/时间轴块入口不启用删除
expect_contains "LT/PlanDayView.swift" "if allowsInfoEdit"
expect_contains "LT/TimelineScreen.swift" "TodoEditor(todo: todo, allowsDelete: true)"
expect_not_contains "LT/TodoScreen.swift" "allowsDelete: true"
expect_contains "LT/TodoScreen.swift" "let allowsDelete: Bool"
expect_contains "LT/TodoScreen.swift" "allowsDelete: Bool = false"
expect_contains "LT/TodoScreen.swift" "if allowsDelete, let"
expect_contains "LT/PlanDayView.swift" "if target.allowsDelete, let"
expect_contains "LT/PlanDayView.swift" "PlanDeleteAction.run("
expect_contains "LT/TodoScreen.swift" "TodoDeleteAction.run("
expect_contains "LT/TodoScreen.swift" "TodoDeleteCopy.title(isRepeating:"
expect_contains "LT/PlanDayView.swift" "移除时间安排"

# PlanDayView 内的 allowsDelete: true 必须且只能出现在 PlanPointRow 的 i 入口里
plan_row_true=$(awk '
    /^struct PlanPointRow: View/ { inrow = 1 }
    /^struct PlanEditorTarget: Identifiable/ { inrow = 0 }
    inrow && /allowsDelete: true/ { c++ }
    END { print c + 0 }
' "$ROOT/LT/PlanDayView.swift")
plan_outside_true=$(awk '
    /^struct PlanPointRow: View/ { inrow = 1 }
    /^struct PlanEditorTarget: Identifiable/ { inrow = 0 }
    !inrow && /allowsDelete: true/ { c++ }
    END { print c + 0 }
' "$ROOT/LT/PlanDayView.swift")
if [ "$plan_row_true" = "1" ] && [ "$plan_outside_true" = "0" ]; then
    echo "PASS: PlanDayView 仅 PlanPointRow 的时间线 i 开启计划删除"
else
    echo "FAIL: PlanDayView 计划删除入口范围异常（row=$plan_row_true outside=$plan_outside_true）"
    fail=1
fi

# 计划删除实现不得先 clearSchedule（删除整条对象，不是移除时间安排）
if awk '/private func deleteExisting/,/^    }/' "$ROOT/LT/PlanDayView.swift" | grep -q "clearSchedule"; then
    echo "FAIL: deleteExisting 不应调用 clearSchedule"
    fail=1
else
    echo "PASS: deleteExisting 不先移除时间安排"
fi
if awk '/private func deleteExisting/,/^    }/' "$ROOT/LT/PlanDayView.swift" | grep -q "PlanDeleteAction.run"; then
    echo "PASS: deleteExisting 删除整条计划对象"
else
    echo "FAIL: deleteExisting 未调用 PlanDeleteAction.run"
    fail=1
fi

# 待办删除实现必须走 helper，并把既有 EventKit unmap 注入（先 unmap 再删 Core Data）
todo_delete_body=$(awk '/private func deleteTodo/,/^    }/' "$ROOT/LT/TodoScreen.swift")
if echo "$todo_delete_body" | grep -q "TodoDeleteAction.run" \
   && echo "$todo_delete_body" | grep -q "EventKitSync.shared.unmapTodo"; then
    echo "PASS: deleteTodo 走统一 unmap→删除 helper，且使用既有 EventKit unmapTodo"
else
    echo "FAIL: deleteTodo 未调用 TodoDeleteAction.run 或未使用 EventKitSync.shared.unmapTodo"
    fail=1
fi

if [ "$fail" != "0" ]; then
    echo "RESULT: SOURCE CHECKS FAILED"
    exit 1
fi
echo "RESULT: ALL CHECKS PASSED"
