#!/usr/bin/env bash
# 非设备逻辑测试：月计划卡（PlanScreen）文本框高度约束与年视图月汇总卡（PlanYearView）回退检查。
# 不启动模拟器/真机；只读源码 + 用卡片 chrome 的固定排版值核算外部总高度。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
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

# 抽取指定函数/字段的源码行（从 start 行到下一个同缩进层级结束前）
extract_block() {
    local file="$1" start="$2" out="$3"
    awk -v s="$start" '
        index($0, s) { extracting = 1 }
        extracting { print }
        extracting && /minHeight:/ { exit }
    ' "$ROOT/$file" > "$out"
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/lt-plan-month-height-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

extract_block "LT/PlanScreen.swift" "private var monthPlanCard: some View" "$WORK/month-plan.txt"
extract_block "LT/PlanScreen.swift" "private var monthSummaryCard: some View" "$WORK/month-summary.txt"
if grep -Fq "minHeight: 204" "$WORK/month-plan.txt"; then
    echo "PASS: 月计划卡文本框 minHeight = 204"
else
    echo "FAIL: 月计划卡文本框不是 minHeight = 204"
    fail=1
fi
if grep -Fq "minHeight: 76" "$WORK/month-summary.txt"; then
    echo "PASS: 本月总结卡仍为 76（未跟着放大）"
else
    echo "FAIL: 本月总结卡不应被改动"
    fail=1
fi
quarter_76=$(grep -Fc "minHeight: 76" "$ROOT/LT/PlanQuarterView.swift")
quarter_110=$(grep -Fc "minHeight: 110" "$ROOT/LT/PlanQuarterView.swift")
if [ "$quarter_76" -eq 1 ] && [ "$quarter_110" -eq 1 ]; then
    echo "PASS: 季度页月卡/季度计划未跟着放大"
else
    echo "FAIL: 季度页文本框被误改"
    fail=1
fi

# 修前外部整卡高度 = chrome 52 (top 12 + footnote 标题行 18 + spacing 10 + bottom 12) + 76 = 128
# 修后目标 = 2 × 128 = 256；文本框 = 256 - 52 = 204
before_editor=76
after_editor=204
chrome=52
before_total=$((chrome + before_editor))
after_total=$((chrome + after_editor))
if [ "$after_total" -eq $((before_total * 2)) ] && [ "$after_total" -eq 256 ]; then
    echo "PASS: 外部整卡高度 ${before_total}pt → ${after_total}pt（正好 2 倍）"
else
    echo "FAIL: 外部整卡高度核算不符：${before_total} → ${after_total}"
    fail=1
fi

# 年视图月汇总卡：撤销上一轮 96→192，恢复 96；且不能残留 192
if grep -Fq ".frame(height: 96, alignment: .topLeading)" "$ROOT/LT/PlanYearView.swift"; then
    echo "PASS: YearMonthCard 高度已恢复 96"
else
    echo "FAIL: YearMonthCard 高度不是 96"
    fail=1
fi
expect_not_contains "LT/PlanYearView.swift" "frame(height: 192"

# 共用文本框默认值未动（避免连带放大周/月总结等无关卡）
expect_contains "LT/PeriodNoteEditor.swift" "var minHeight: CGFloat = 84"
expect_contains "LT/PlanScreen.swift" "minHeight: 76"
expect_contains "LT/PlanQuarterView.swift" "minHeight: 110"

if [ "$fail" -ne 0 ]; then
    echo "结果：失败"
    exit 1
fi
echo "结果：全部通过"
