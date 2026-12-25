import AppKit

final class ViewerWindowController: NSWindowController, NSWindowDelegate {
    private struct Stamp: Equatable { let seconds: Int, nanoseconds: Int, size: off_t, inode: ino_t }

    let pageView: PageView
    let sidebar: SidebarController
    private let split = SplitController()
    private let scrollView = NSScrollView()

    // 도구 막대
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .find)
    private var historyItem: NSToolbarItemGroup!
    private var layoutItem: NSToolbarItemGroup!
    private var highlightItem: NSMenuToolbarItem!

    // 찾기
    private let findBar = NSTitlebarAccessoryViewController()
    private let findCount = NSTextField(labelWithString: "")
    private(set) var hits: [SearchHit] = []
    private var currentHit: Int?
    private var searchDelay: DispatchWorkItem?
    private var marksAreStale = false

    private var saveDelay: DispatchWorkItem?
    private var suspendDelay: DispatchWorkItem?
    private var watchTimer: Timer?
    private var loadedStamp: Stamp?
    private var seenStamp: Stamp?

    init(file: PDFFile) {
        pageView = PageView(file: file)
        sidebar = SidebarController(file: file)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "viewer"
        super.init(window: window)
        shouldCascadeWindows = false
        buildContent(in: window)
        buildToolbar(in: window)
        window.contentMinSize = CGSize(width: 420, height: 320)
        if !window.setFrameUsingName("viewer") { window.center() }
        window.setFrameAutosaveName("viewer")
        window.delegate = self

        pageView.onChange = { [weak self] in self?.viewChanged() }
        sidebar.onSelectPage = { [weak self] in self?.pageView.jump(to: $0) }
        sidebar.onSelectTarget = { [weak self] in self?.pageView.follow($0) }
        window.layoutIfNeeded()
        if let saved = ViewState.load(file.url) {
            pageView.restore(position: saved.position, layout: saved.layout, fit: saved.fit, scale: saved.scale)
        } else {
            pageView.goToPage(0)
        }
        window.makeFirstResponder(pageView)
        viewChanged()

        loadedStamp = stamp(of: file.url)
        seenStamp = loadedStamp
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkFile() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        watchTimer = timer
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildContent(in window: NSWindow) {
        // 문서는 도구 막대 아래까지 펼쳐지고, 가린 만큼은 시스템이 여백으로 알려 준다.
        scrollView.documentView = pageView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.backgroundColor = .underPageBackgroundColor
        let content = NSViewController()
        content.view = scrollView

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 170
        sidebarItem.maximumThickness = 340
        sidebarItem.canCollapse = true
        let contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = 420  // 창이 이보다 좁아지면 사이드바가 저절로 접힌다
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        split.splitView.dividerStyle = .thin
        split.splitView.autosaveName = "viewer"
        window.contentViewController = split
        window.setContentSize(CGSize(width: 1100, height: 900))

        let previous = NSButton(image: .symbol("chevron.left", "이전 결과"), target: self, action: #selector(findPrevious(_:)))
        let next = NSButton(image: .symbol("chevron.right", "다음 결과"), target: self, action: #selector(findNext(_:)))
        let done = NSButton(title: "완료", target: self, action: #selector(closeFind(_:)))
        for button in [previous, next, done] { button.bezelStyle = .texturedRounded }
        findCount.textColor = .secondaryLabelColor
        findCount.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let bar = NSStackView(views: [NSView(), findCount, previous, next, done])
        bar.edgeInsets = NSEdgeInsets(top: 4, left: 16, bottom: 6, right: 16)
        bar.setCustomSpacing(12, after: next)
        bar.setCustomSpacing(12, after: findCount)
        bar.frame.size = CGSize(width: 400, height: 34)
        findBar.view = bar
        findBar.layoutAttribute = .bottom
        findBar.isHidden = true
        window.addTitlebarAccessoryViewController(findBar)
    }

    // MARK: 상태

    private func viewChanged() {
        let pages = pageView.currentPages
        let place = pages.count == 2 ? "\(pages.lowerBound + 1)–\(pages.upperBound + 1)" : "\(pages.lowerBound + 1)"
        window?.subtitle = "\(place) / \(pageView.pageCount)쪽 · \(Int((pageView.scale * 100).rounded()))%"
        sidebar.follow(pages)
        updateToolbar()
        saveDelay?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveView() }
        saveDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func saveView() {
        ViewState(position: pageView.topPosition, layout: pageView.pageLayout, fit: pageView.fit, scale: pageView.scale)
            .save(pageView.file.url)
    }

    func show(_ edits: Edits) {
        let changed = edits.pagesChanged(from: pageView.edits)
        pageView.show(edits)
        sidebar.redraw(changed)
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { (document as? NSDocument)?.undoManager }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        suspendDelay?.cancel()
        if window?.occlusionState.contains(.visible) == true {
            pageView.resume()
            sidebar.resume()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pageView.suspend()
            self?.sidebar.suspend()
        }
        suspendDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func windowWillClose(_ notification: Notification) {
        saveView()
        [saveDelay, suspendDelay, searchDelay].forEach { $0?.cancel() }
        watchTimer?.invalidate()
        pageView.file.text.cancelSearch()
        pageView.suspend()
        sidebar.suspend()
    }

    // MARK: 바뀐 파일 다시 읽기

    private func stamp(of url: URL) -> Stamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
                     size: info.st_size, inode: info.st_ino)
    }

    /// LaTeX가 쓰는 도중에 읽지 않도록, 두 번 이어서 같은 상태일 때만 다시 읽는다.
    func checkFile() {
        guard let document = document as? PDFFileDocument, let url = document.fileURL, window?.attachedSheet == nil,
              let now = stamp(of: url) else { return }
        defer { seenStamp = now }
        guard now != loadedStamp, now == seenStamp else { return }
        loadedStamp = now
        guard !document.edits.isEmpty, let window = window else { return document.reload(from: url) }

        let alert = NSAlert()
        alert.messageText = "다른 앱이 이 파일을 바꿨습니다."
        alert.informativeText = "새로 읽으면 저장하지 않은 형광펜이 사라집니다."
        alert.addButton(withTitle: "그대로 두기")
        alert.addButton(withTitle: "새로 읽기")
        alert.beginSheetModal(for: window) { [weak document] response in
            if response == .alertSecondButtonReturn { document?.reload(from: url) }
        }
    }

    func replaceFile(with file: PDFFile) {
        loadedStamp = stamp(of: file.url)
        seenStamp = loadedStamp
        pageView.replaceFile(with: file)
        sidebar.replaceFile(with: file)
        viewChanged()
        if !findBar.isHidden { startSearch(jumps: false) }
    }

    // MARK: 찾기

    @objc func showFind(_ sender: Any?) {
        guard let toolbar = window?.toolbar else { return }
        toolbar.isVisible = true
        if !toolbar.items.contains(where: { $0.itemIdentifier == .find }) {
            toolbar.insertItem(withItemIdentifier: .find, at: toolbar.items.count)
        }
        searchItem.beginSearchInteraction()
    }

    @objc func closeFind(_ sender: Any?) {
        searchItem.searchField.stringValue = ""
        clearSearch()
        searchItem.endSearchInteraction()
        window?.makeFirstResponder(pageView)
    }

    private func clearSearch() {
        searchDelay?.cancel()
        pageView.file.text.cancelSearch()
        findBar.isHidden = true
        hits = []
        currentHit = nil
        pageView.setHits([], current: nil)
    }

    func startSearch(jumps: Bool) {
        let query = searchItem.searchField.stringValue
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return clearSearch() }
        searchDelay?.cancel()
        hits = []
        currentHit = nil
        findBar.isHidden = false
        findCount.stringValue = "찾는 중…"
        pageView.setHits([], current: nil)
        let startPage = pageView.currentPage
        pageView.file.text.search(query) { [weak self] found, finished in
            guard let self = self else { return }
            let firstNew = self.hits.count
            self.hits += found
            if self.currentHit == nil, jumps {
                if let hit = found.first, hit.page >= startPage {
                    self.showHit(firstNew)
                } else if finished, !self.hits.isEmpty {
                    self.showHit(0)
                }
            }
            if !found.isEmpty || finished { self.refreshHits(searching: !finished) }
        }
    }

    /// 결과가 수천 개여도 화면 표시는 0.1초에 한 번만 고친다.
    private func refreshHits(searching: Bool) {
        let place = currentHit.map { "\($0 + 1) / " } ?? ""
        findCount.stringValue = hits.isEmpty && !searching ? "결과 없음" : "\(place)\(hits.count)개\(searching ? "…" : "")"
        guard !marksAreStale else { return }
        marksAreStale = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }
            self.marksAreStale = false
            self.pageView.setHits(self.hits, current: self.currentHit)
        }
    }

    private func showHit(_ index: Int) {
        currentHit = index
        pageView.reveal(hits[index])
        refreshHits(searching: false)
    }

    @objc func findNext(_ sender: Any?) {
        guard !hits.isEmpty else { return }
        showHit(((currentHit ?? -1) + 1) % hits.count)
    }

    @objc func findPrevious(_ sender: Any?) {
        guard !hits.isEmpty else { return }
        showHit(((currentHit ?? 0) - 1 + hits.count) % hits.count)
    }

    // MARK: 메뉴 동작

    /// 찾기 칸에 커서가 있어도 확대나 사이드바 같은 메뉴가 듣게 한다.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        for target in [pageView, split] as [NSResponder] where target.responds(to: action) { return target }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    @objc func showPagesSidebar(_ sender: Any?) { showSidebar(.pages) }
    @objc func showOutlineSidebar(_ sender: Any?) { showSidebar(.outline) }

    private func showSidebar(_ mode: SidebarController.Mode) {
        sidebar.show(mode)
        split.splitViewItems[0].animator().isCollapsed = false
    }

    var isSidebarCollapsed: Bool { split.splitViewItems[0].isCollapsed }

    private func changeLayout(_ change: (inout PageLayout) -> Void) {
        var layout = pageView.pageLayout
        change(&layout)
        pageView.setLayout(layout)
    }

    @objc func useSinglePage(_ sender: Any?) { changeLayout { $0.twoUp = false } }
    @objc func useTwoPages(_ sender: Any?) { changeLayout { $0.twoUp = true } }
    @objc func toggleCover(_ sender: Any?) { changeLayout { $0.cover.toggle() } }
    @objc func toggleContinuous(_ sender: Any?) { changeLayout { $0.continuous.toggle() } }
    @objc func toggleInverted(_ sender: Any?) { pageView.inverted.toggle() }

    @objc func chooseHighlightColor(_ sender: NSMenuItem) {
        guard let color = (sender.representedObject as? String).flatMap(HighlightColor.init) else { return }
        pageView.highlightColor = color
        if pageView.selection != nil { pageView.highlight(nil) } else { pageView.highlightMode = true }
    }

    @objc func askPage(_ sender: Any?) {
        guard let window = window else { return }
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
        let alert = NSAlert.ask("이동할 쪽 (1–\(pageView.pageCount))", field: field, button: "이동")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn, let page = Int(field.stringValue),
                  (1...self.pageView.pageCount).contains(page) else { return }
            self.pageView.jump(to: page - 1)
        }
    }

    @objc func openInPreview(_ sender: Any?) {
        guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else { return }
        NSWorkspace.shared.open([pageView.file.url], withApplicationAt: preview,
                                configuration: NSWorkspace.OpenConfiguration())
    }
}

/// 사이드바 메뉴 제목을 지금 상태에 맞춘다.
private final class SplitController: NSSplitViewController {
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleSidebar(_:)), let menuItem = item as? NSMenuItem {
            menuItem.title = splitViewItems[0].isCollapsed ? "사이드바 보기" : "사이드바 가리기"
        }
        return super.validateUserInterfaceItem(item)
    }
}

extension ViewerWindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let layout = pageView.pageLayout
        func mark(_ on: Bool) { item.state = on ? .on : .off }
        switch item.action {
        case #selector(findNext(_:)), #selector(findPrevious(_:)): return !hits.isEmpty
        case #selector(useSinglePage(_:)): mark(!layout.twoUp)
        case #selector(useTwoPages(_:)): mark(layout.twoUp)
        case #selector(toggleCover(_:)): mark(layout.cover); return layout.twoUp
        case #selector(toggleContinuous(_:)): mark(layout.continuous)
        case #selector(toggleInverted(_:)): mark(pageView.inverted)
        case #selector(showPagesSidebar(_:)): mark(!isSidebarCollapsed && sidebar.mode == .pages)
        case #selector(showOutlineSidebar(_:)): mark(!isSidebarCollapsed && sidebar.mode == .outline)
        case #selector(chooseHighlightColor(_:)):
            mark(item.representedObject as? String == pageView.highlightColor.rawValue)
            return pageView.file.canAnnotate
        default: break
        }
        return true
    }
}

extension ViewerWindowController: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        searchDelay?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startSearch(jumps: true) }
        searchDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { findPrevious(nil) } else { findNext(nil) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            closeFind(nil)
            return true
        default:
            return false
        }
    }
}

// MARK: - 도구 막대

extension NSToolbarItem.Identifier {
    static let history = Self("history"), pageLayout = Self("pageLayout"), zoom = Self("zoom")
    static let highlight = Self("highlight"), find = Self("find"), printPDF = Self("printPDF")
}

extension NSImage {
    static func symbol(_ name: String, _ label: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
    }
}

extension ViewerWindowController: NSToolbarDelegate {
    static let symbols = ["chevron.backward", "chevron.forward", "chevron.left", "chevron.right", "rectangle.portrait",
                          "rectangle.portrait.split.2x1", "minus.magnifyingglass", "plus.magnifyingglass",
                          "highlighter", "printer"]

    /// 앞쪽은 이동, 가운데는 보기, 뒤쪽은 형광펜과 찾기. 모든 기능은 메뉴에도 있다.
    private func buildToolbar(in window: NSWindow) {
        historyItem = group(.history, "이동", [("chevron.backward", "뒤로"), ("chevron.forward", "앞으로")],
                            mode: .momentary, action: #selector(historyClicked(_:)))
        historyItem.isNavigational = true
        layoutItem = group(.pageLayout, "쪽 배치", [("rectangle.portrait", "한 쪽"), ("rectangle.portrait.split.2x1", "두 쪽")],
                           mode: .selectOne, action: #selector(layoutClicked(_:)))

        let highlight = NSMenuToolbarItem(itemIdentifier: .highlight)
        highlight.label = "형광펜"
        highlight.toolTip = "고른 글자를 칠합니다. 고른 글자가 없으면 드래그하는 대로 칠합니다."
        highlight.target = self
        highlight.action = #selector(highlightClicked)
        highlight.menu = Self.highlightColorMenu()
        highlight.menu.items.forEach { $0.target = self }
        highlight.isEnabled = pageView.file.canAnnotate
        highlightItem = highlight

        searchItem.label = "찾기"
        searchItem.searchField.placeholderString = "이 문서에서 찾기"
        searchItem.searchField.delegate = self
        // 검색어 입력이 문서의 되돌리기 목록에 섞이지 않게 한다.
        (searchItem.searchField.cell as? NSTextFieldCell)?.allowsUndo = false

        let toolbar = NSToolbar(identifier: "viewer")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        updateToolbar()
    }

    static func highlightColorMenu() -> NSMenu {
        let menu = NSMenu(title: "형광펜 색")
        for color in HighlightColor.allCases {
            let item = menu.addItem(withTitle: color.title, action: #selector(chooseHighlightColor(_:)), keyEquivalent: "")
            item.representedObject = color.rawValue
            item.image = color.swatch
        }
        return menu
    }

    private func group(_ identifier: NSToolbarItem.Identifier, _ label: String, _ parts: [(symbol: String, label: String)],
                       mode: NSToolbarItemGroup.SelectionMode, action: Selector) -> NSToolbarItemGroup {
        let group = NSToolbarItemGroup(itemIdentifier: identifier, images: parts.map { .symbol($0.symbol, $0.label) },
                                       selectionMode: mode, labels: parts.map(\.label), target: self, action: action)
        group.label = label
        group.paletteLabel = label
        group.autovalidates = false
        if mode == .momentary { group.controlRepresentation = .expanded }
        for (item, part) in zip(group.subitems, parts) {
            item.toolTip = part.label
            item.autovalidates = false
        }
        return group
    }

    private func updateToolbar() {
        historyItem.subitems[0].isEnabled = pageView.canGoBack
        historyItem.subitems[1].isEnabled = pageView.canGoForward
        layoutItem.selectedIndex = pageView.pageLayout.twoUp ? 1 : 0
        let image = NSImage.symbol("highlighter", "형광펜")
        let on = NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor])
        highlightItem.image = pageView.highlightMode ? image.withSymbolConfiguration(on) : image
        highlightItem.isEnabled = pageView.file.canAnnotate
    }

    @objc private func historyClicked(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { pageView.goBack(nil) } else { pageView.goForward(nil) }
    }
    @objc private func layoutClicked(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { useSinglePage(nil) } else { useTwoPages(nil) }
    }
    @objc private func zoomClicked(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { pageView.zoomOut(nil) } else { pageView.zoomIn(nil) }
    }
    @objc private func highlightClicked() { pageView.highlight(nil) }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .history, .flexibleSpace, .pageLayout, .zoom, .highlight, .find]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.printPDF, .space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar inserted: Bool) -> NSToolbarItem? {
        switch identifier {
        case .history: return historyItem
        case .pageLayout: return layoutItem
        case .zoom:
            return group(.zoom, "확대와 축소", [("minus.magnifyingglass", "축소"), ("plus.magnifyingglass", "확대")],
                         mode: .momentary, action: #selector(zoomClicked(_:)))
        case .highlight: return highlightItem
        case .find: return searchItem
        case .printPDF:
            let item = NSToolbarItem(itemIdentifier: .printPDF)
            item.label = "인쇄"
            item.toolTip = "인쇄"
            item.image = .symbol("printer", "인쇄")
            item.action = #selector(NSDocument.printDocument(_:))
            return item
        default: return nil
        }
    }
}
