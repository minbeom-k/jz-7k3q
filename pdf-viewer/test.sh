#!/bin/bash
# 앱을 띄우지 않고 그리기, 검색, 링크, 메모리 한도를 확인한다.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
sources=(Sources/PDFFile.swift Sources/TextEngine.swift Sources/PageView.swift Sources/Document.swift)
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos12.0" "${sources[@]}" Tests/main.swift -o build/tests
./build/tests "$@"
