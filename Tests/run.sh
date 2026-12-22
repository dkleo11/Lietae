#!/bin/sh
# 独立红绿测试：只编译 LT/EventConflictResolver.swift + Tests 支持文件（macOS Core Data，无需模拟器/设备）。
# 产物写到 worktree 的 DerivedData-overlap/tests（.gitignore 已忽略），不污染仓库。
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/DerivedData-overlap/tests"
mkdir -p "$OUT"
swiftc -swift-version 5 -parse-as-library \
  "$ROOT/LT/EventConflictResolver.swift" \
  "$ROOT/Tests/ResolverTestSupport.swift" \
  "$ROOT/Tests/EventConflictResolverTests.swift" \
  -o "$OUT/event-conflict-tests"
"$OUT/event-conflict-tests"
