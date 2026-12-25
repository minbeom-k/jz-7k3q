#!/bin/bash
# 사용법: ./build.sh          build/SlimPDF.app을 만든다
#         ./build.sh install  만든 앱을 ~/Applications에 넣는다
set -euo pipefail
cd "$(dirname "$0")"
command -v swiftc >/dev/null || { echo "먼저 xcode-select --install 을 실행하세요."; exit 1; }

app=build/SlimPDF.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos12.0" Sources/*.swift -o "$app/Contents/MacOS/SlimPDF"
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
echo "만들었습니다: $PWD/$app"

if [ "${1:-}" = install ]; then
    mkdir -p ~/Applications
    rm -rf ~/Applications/SlimPDF.app
    cp -R "$app" ~/Applications/
    echo "설치했습니다: ~/Applications/SlimPDF.app"
fi
