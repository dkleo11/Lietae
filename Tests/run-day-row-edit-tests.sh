#!/usr/bin/env bash
# 独立逻辑测试：不启动模拟器/真机，直接用 macOS SDK 编译运行。
# 抽取 PlanDayView.swift 中带 >>> / <<< 标记的行点击编辑策略块，
# 连同 PlanInfoActions 与 Persistence.swift 一起编译成命令行测试程序；
# 末尾再做源码级命中区/入口约束检查（编辑命中铺满圆圈右边白色行含右侧 inset）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lt-day-row-edit-tests.XXXXXX")"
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

extract_block "LT/PlanDayView.swift" "// >>> PlanPointRowEditPolicy" "// <<< PlanPointRowEditPolicy" "$WORK/PlanPointRowEditPolicy.swift"
extract_block "LT/PlanDayView.swift" "// >>> PlanInfoActions" "// <<< PlanInfoActions" "$WORK/PlanInfoActions.swift"

if [ ! -s "$WORK/PlanPointRowEditPolicy.swift" ] || ! grep -q "enum PlanPointRowEditPolicy" "$WORK/PlanPointRowEditPolicy.swift"; then
    echo "FAIL: LT/PlanDayView.swift 中找不到 PlanPointRowEditPolicy 源码块（日页要点行点击编辑策略）"
    exit 1
fi
if [ ! -s "$WORK/PlanInfoActions.swift" ] || ! grep -q "enum PlanEditSchedulePolicy" "$WORK/PlanInfoActions.swift"; then
    echo "FAIL: LT/PlanDayView.swift 中找不到 PlanInfoActions 源码块"
    exit 1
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
    "$WORK/PlanPointRowEditPolicy.swift" \
    "$WORK/PlanInfoActions.swift" \
    "$ROOT/Tests/DayRowEditTests.swift" \
    -o "$WORK/DayRowEditTests"

"$WORK/DayRowEditTests"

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

# 日页要点行开启点击编辑模式；时间线卡不开启，保持原交互
expect_contains "LT/PlanDayView.swift" "var editsOnRowTap: Bool = false"
expect_not_contains "LT/TimelineScreen.swift" "editsOnRowTap"

unscheduled=$(awk '
    /private var unscheduledRows: some View/ { extracting = 1 }
    extracting { print }
    extracting && /private var timelineSection: some View/ { exit }
' "$ROOT/LT/PlanDayView.swift")
if echo "$unscheduled" | grep -Fq "editsOnRowTap: true" \
   && echo "$unscheduled" | grep -Fq ".listRowInsets(EdgeInsets())" \
   && echo "$unscheduled" | grep -Fq ".onDelete"; then
    echo "PASS: unscheduledRows 开启行点击编辑并铺满整行（零 List inset），左滑删除保留"
else
    echo "FAIL: unscheduledRows 未正确开启行点击编辑/整行铺满/保留左滑删除"
    fail=1
fi

editable=$(awk '
    /private var editableRow: some View/ { extracting = 1 }
    extracting { print }
    extracting && /private var legacyRow: some View/ { exit }
' "$ROOT/LT/PlanDayView.swift")
if echo "$editable" | grep -Fq "Button(action: toggleDone)" \
   && echo "$editable" | grep -Fq "CompletionCircle(done: item.isDone, size: 21)" \
   && echo "$editable" | grep -Fq ".buttonStyle(.plain)"; then
    echo "PASS: 左侧圆圈为独立 Button，只切换完成"
else
    echo "FAIL: 左侧圆圈不是独立完成按钮"
    fail=1
fi
if echo "$editable" | grep -Fq ".padding(.trailing, 16)" \
   && echo "$editable" | grep -Fq ".contentShape(Rectangle())" \
   && echo "$editable" | grep -Fq "handleRowTap()"; then
    echo "PASS: 编辑命中区覆盖圆圈右侧至原右侧 inset 的整行白底"
else
    echo "FAIL: 编辑命中区未铺满圆圈右边白色行（含原右侧 List inset）"
    fail=1
fi
if echo "$editable" | grep -Fq "openEditor()" \
   || echo "$editable" | grep -Fq "handleRowTap()"; then
    echo "PASS: 行点击路由走统一 handleRowTap"
else
    echo "FAIL: 行点击未路由到编辑"
    fail=1
fi

# 日页行编辑目标：保持未排、不启用删除
open_editor=$(awk '
    /private func openEditor\(\)/ { extracting = 1 }
    extracting { print }
    extracting && /private var currentHourMinute/ { exit }
' "$ROOT/LT/PlanDayView.swift")
if echo "$open_editor" | grep -Fq "preservesUnscheduled: PlanPointRowEditPolicy.preservesUnscheduled(isScheduled: item.isScheduled)" \
   && echo "$open_editor" | grep -Fq "allowsDelete: PlanPointRowEditPolicy.allowsDelete()" \
   && echo "$open_editor" | grep -Fq "rowSheet = .block(target)"; then
    echo "PASS: 行点击编辑复用保持未排的 PlanBlockEditor 路由且不启用删除"
else
    echo "FAIL: 行点击编辑目标未保持未排/错误启用删除/未走现有 sheet 路由"
    fail=1
fi

if [ "$fail" != "0" ]; then
    echo "RESULT: SOURCE CHECKS FAILED"
    exit 1
fi
echo "RESULT: ALL CHECKS PASSED"
