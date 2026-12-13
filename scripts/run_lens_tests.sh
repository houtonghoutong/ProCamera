#!/bin/bash
# 焦段兼容离线测试：把纯逻辑文件和测试一起编译成命令行程序运行，不需要真机或模拟器。
set -euo pipefail
cd "$(dirname "$0")/.."
dir="$(mktemp -d)"
cp scripts/lens_catalog_tests.swift "$dir/main.swift"
xcrun swiftc -O ProCamera/Sources/Camera/LensCatalog.swift "$dir/main.swift" -o "$dir/lens_tests"
"$dir/lens_tests"
