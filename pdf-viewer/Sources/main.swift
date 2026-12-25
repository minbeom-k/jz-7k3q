import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) { NSApp.mainMenu = makeMenu() }

    /// 파일 없이 켜면 빈 창 대신 열기 창을 띄운다.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        NSDocumentController.shared.openDocument(nil)
        return true
    }

    /// 마지막 창을 닫으면 앱도 끝나서 쓰던 메모리를 모두 돌려준다.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    private func makeMenu() -> NSMenu {
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            submenu.items = items
            parent.submenu = submenu
            return parent
        }
        let highlightColors = NSMenuItem(title: "형광펜 색", action: nil, keyEquivalent: "")
        highlightColors.submenu = ViewerWindowController.highlightColorMenu()
        let windowMenu = menu("윈도우", [
            item("최소화", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("확대/축소", #selector(NSWindow.performZoom(_:))),
        ])
        let bar = NSMenu()
        bar.items = [
            menu("SlimPDF", [
                item("SlimPDF에 관하여", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
                .separator(),
                item("SlimPDF 가리기", #selector(NSApplication.hide(_:)), "h"),
                item("SlimPDF 종료", #selector(NSApplication.terminate(_:)), "q"),
            ]),
            menu("파일", [
                item("열기…", #selector(NSDocumentController.openDocument(_:)), "o"),
                menu("최근 사용 열기", [
                    item("메뉴 지우기", #selector(NSDocumentController.clearRecentDocuments(_:))),
                ]),
                item("Preview에서 열기", #selector(ViewerWindowController.openInPreview(_:))),
                .separator(),
                item("닫기", #selector(NSWindow.performClose(_:)), "w"),
                item("저장", #selector(NSDocument.save(_:)), "s"),
                item("사본 저장…", #selector(NSDocument.saveTo(_:)), "s", [.command, .shift]),
                .separator(),
                item("페이지 설정…", #selector(NSDocument.runPageLayout(_:)), "p", [.command, .shift]),
                item("인쇄…", #selector(NSDocument.printDocument(_:)), "p"),
            ]),
            menu("편집", [
                item("실행 취소", Selector(("undo:")), "z"),
                item("실행 복귀", Selector(("redo:")), "z", [.command, .shift]),
                .separator(),
                item("복사", #selector(PageView.copy(_:)), "c"),
                item("붙여넣기", #selector(NSText.paste(_:)), "v"),
                item("전체 선택", #selector(NSText.selectAll(_:)), "a"),
                .separator(),
                item("형광펜", #selector(PageView.highlight(_:)), "h", [.command, .control]),
                highlightColors,
                item("형광펜 지우기", #selector(PageView.deleteHighlight(_:))),
                .separator(),
                item("찾기…", #selector(ViewerWindowController.showFind(_:)), "f"),
                item("다음 찾기", #selector(ViewerWindowController.findNext(_:)), "g"),
                item("이전 찾기", #selector(ViewerWindowController.findPrevious(_:)), "g", [.command, .shift]),
            ]),
            menu("보기", [
                item("한 쪽", #selector(ViewerWindowController.useSinglePage(_:)), "1"),
                item("두 쪽", #selector(ViewerWindowController.useTwoPages(_:)), "2"),
                item("첫 쪽을 표지로", #selector(ViewerWindowController.toggleCover(_:))),
                item("연속 스크롤", #selector(ViewerWindowController.toggleContinuous(_:)), "3"),
                .separator(),
                item("확대", #selector(PageView.zoomIn(_:)), "="),
                item("축소", #selector(PageView.zoomOut(_:)), "-"),
                item("실제 크기", #selector(PageView.zoomToActualSize(_:)), "0"),
                item("너비에 맞추기", #selector(PageView.zoomToFitWidth(_:)), "9"),
                item("쪽 전체 보기", #selector(PageView.zoomToFitPage(_:)), "8"),
                .separator(),
                item("색 뒤집기", #selector(ViewerWindowController.toggleInverted(_:)), "i", [.command, .shift]),
                .separator(),
                item("사이드바 가리기", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
                item("쪽 미리보기", #selector(ViewerWindowController.showPagesSidebar(_:)), "1", [.command, .option]),
                item("목차", #selector(ViewerWindowController.showOutlineSidebar(_:)), "2", [.command, .option]),
                .separator(),
                item("도구 막대 가리기/보기", #selector(NSWindow.toggleToolbarShown(_:)), "t", [.command, .option]),
                item("도구 막대 사용자화…", #selector(NSWindow.runToolbarCustomizationPalette(_:))),
                item("전체 화면", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
            ]),
            menu("이동", [
                item("뒤로", #selector(PageView.goBack(_:)), "["),
                item("앞으로", #selector(PageView.goForward(_:)), "]"),
                .separator(),
                item("이전 쪽", #selector(PageView.goToPreviousPage(_:))),
                item("다음 쪽", #selector(PageView.goToNextPage(_:))),
                item("쪽으로 이동…", #selector(ViewerWindowController.askPage(_:)), "g", [.command, .option]),
            ]),
            windowMenu,
        ]
        NSApp.windowsMenu = windowMenu.submenu
        return bar
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
