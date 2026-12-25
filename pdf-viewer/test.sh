#!/bin/bash
# 그리기, 검색, 링크, 메모리 한도를 확인한다. 시험용 창이 잠깐 뜬다.
# ./test.sh show 폴더 는 예제 문서를 띄워 화면을 찍는다.
# ./test.sh bench folio 처럼 쓰면 한 방식의 메모리 사용량만 잰다 (folio, folio2x, keep, pdfview).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
sources=()
for f in Sources/*.swift; do [ "$f" = Sources/main.swift ] || sources+=("$f"); done
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos12.0" "${sources[@]}" Tests/main.swift -o build/tests
./build/tests "$@"
