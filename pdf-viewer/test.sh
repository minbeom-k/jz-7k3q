#!/bin/bash
# 그리기, 검색, 링크, 메모리 한도를 확인한다. 시험용 창이 잠깐 뜬다.
# ./test.sh bench slim 처럼 쓰면 한 방식의 메모리 사용량만 잰다 (slim, keep, pdfview).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
sources=(Sources/PDFFile.swift Sources/TextEngine.swift Sources/PageView.swift Sources/Document.swift)
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos12.0" "${sources[@]}" Tests/main.swift -o build/tests
./build/tests "$@"
