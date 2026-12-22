#!/usr/bin/env bash
# 独立逻辑测试：不启动模拟器/真机，直接用 macOS SDK 编译运行。
# 从 LT/TimelineScreen.swift 抽出与 UI 解耦的 TimelineTodoDayFilter 源码块，
# 连同 LT/Persistence.swift 一起编译成命令行测试程序。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/lt-todo-filter-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

{
    printf 'import CoreData\nimport Foundation\n\n'
    awk '
        /^\/\/ >>> TimelineTodoDayFilter$/ { extracting = 1 }
        extracting { print }
        /^\/\/ <<< TimelineTodoDayFilter$/ { extracting = 0; exit }
    ' "$ROOT/LT/TimelineScreen.swift"
} > "$WORK/TimelineTodoDayFilter.swift"

if [ ! -s "$WORK/TimelineTodoDayFilter.swift" ] || ! grep -q "enum TimelineTodoDayFilter" "$WORK/TimelineTodoDayFilter.swift"; then
    echo "错误：LT/TimelineScreen.swift 中找不到 TimelineTodoDayFilter 源码块" >&2
    exit 2
fi

cat > "$WORK/TestStubs.swift" <<'EOF'
import SwiftUI

// Persistence.swift 里只用到云同步打戳开关的常量；测试不需要完整 CloudSync。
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
    "$WORK/TimelineTodoDayFilter.swift" \
    "$ROOT/tests/TimelineTodoDayFilterTests.swift" \
    -o "$WORK/TimelineTodoDayFilterTests"

"$WORK/TimelineTodoDayFilterTests"
