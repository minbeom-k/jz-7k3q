import AppKit

@objc(PDFFileDocument)
final class PDFFileDocument: NSDocument {
    private(set) var file: PDFFile!

    override class var autosavesInPlace: Bool { false }
    override var isDocumentEdited: Bool { false }

    override func read(from url: URL, ofType typeName: String) throws {
        do {
            file = try PDFFile(url: url)
        } catch PDFFile.OpenError.needsPassword {
            file = try askPassword(for: url)
        } catch {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError,
                          userInfo: [NSLocalizedDescriptionKey: "‘\(url.lastPathComponent)’ 파일을 PDF로 읽을 수 없습니다."])
        }
    }

    private func askPassword(for url: URL) throws -> PDFFile {
        var message = "‘\(url.lastPathComponent)’의 암호를 입력하세요."
        while true {
            let field = NSSecureTextField(frame: CGRect(x: 0, y: 0, width: 240, height: 24))
            guard NSAlert.ask(message, field: field, button: "열기").runModal() == .alertFirstButtonReturn else {
                throw CocoaError(.userCancelled)
            }
            if let file = try? PDFFile(url: url, password: field.stringValue) { return file }
            message = "암호가 맞지 않습니다. 다시 입력하세요."
        }
    }

    override func makeWindowControllers() { addWindowController(ViewerWindowController(file: file)) }
}

extension NSAlert {
    static func ask(_ message: String, field: NSTextField, button: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.accessoryView = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field
        return alert
    }
}

/// 파일마다 마지막으로 보던 자리. 최근 300개만 남긴다.
enum SavedPositions {
    private static let key = "positions"

    static func load(_ url: URL) -> (position: PageView.Position, scale: CGFloat?)? {
        guard let entry = (UserDefaults.standard.dictionary(forKey: key)?[url.path]) as? [String: Double],
              let page = entry["page"], let x = entry["x"], let y = entry["y"] else { return nil }
        return (.init(page: Int(page), point: CGPoint(x: x, y: y)), entry["scale"].map { CGFloat($0) })
    }

    static func save(_ url: URL, position: PageView.Position, scale: CGFloat?) {
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]]) ?? [:]
        var entry = ["page": Double(position.page), "x": Double(position.point.x), "y": Double(position.point.y),
                     "time": Date().timeIntervalSince1970]
        if let scale = scale { entry["scale"] = Double(scale) }
        all[url.path] = entry
        if all.count > 300, let oldest = all.min(by: { ($0.value["time"] ?? 0) < ($1.value["time"] ?? 0) }) {
            all[oldest.key] = nil
        }
        UserDefaults.standard.set(all, forKey: key)
    }
}

final class ViewerWindowController: NSWindowController, NSWindowDelegate {
    private struct Stamp: Equatable { let modified: timespecPair, size: off_t, inode: ino_t }
    fileprivate struct timespecPair: Equatable { let seconds: Int, nanoseconds: Int }

    let pageView: PageView
    private let scrollView = NSScrollView()
    private let findBar = NSStackView()
    private let findField = NSSearchField()
    private let findCount = NSTextField(labelWithString: "")
    private let splitView = NSSplitView()
    private let outlineScroll = NSScrollView()
    private let outlineView = NSOutlineView()
    private var outline: [OutlineNode] = []

    private var hits: [SearchHit] = []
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
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 1000),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.tabbingMode = .preferred
        window.tabbingIdentifier = "viewer"
        window.minSize = CGSize(width: 360, height: 300)
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        if !window.setFrameUsingName("viewer") { window.center() }
        window.setFrameAutosaveName("viewer")
        shouldCascadeWindows = false

        pageView.onChange = { [weak self] in self?.viewChanged() }
        window.layoutIfNeeded()
        if let saved = SavedPositions.load(file.url) {
            pageView.restore(position: saved.position, scale: saved.scale)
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
        scrollView.documentView = pageView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)

        findField.placeholderString = "찾기"
        findField.delegate = self
        findField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        findCount.textColor = .secondaryLabelColor
        let previous = NSButton(title: "‹", target: self, action: #selector(findPrevious(_:)))
        let next = NSButton(title: "›", target: self, action: #selector(findNext(_:)))
        let done = NSButton(title: "닫기", target: self, action: #selector(closeFind(_:)))
        for view in [findField, previous, next, findCount, NSView(), done] { findBar.addArrangedSubview(view) }
        findBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        findBar.isHidden = true

        let main = NSStackView(views: [findBar, scrollView])
        main.orientation = .vertical
        main.spacing = 0
        for view in [findBar, scrollView] { view.widthAnchor.constraint(equalTo: main.widthAnchor).isActive = true }

        let column = NSTableColumn(identifier: .init("title"))
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.action = #selector(outlineClicked)
        outlineScroll.documentView = outlineView
        outlineScroll.hasVerticalScroller = true
        outlineScroll.isHidden = true
        outlineScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.addArrangedSubview(outlineScroll)
        splitView.addArrangedSubview(main)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        window.contentView = splitView
    }

    // MARK: 상태

    private func viewChanged() {
        window?.subtitle = "\(pageView.currentPage + 1) / \(pageView.pageCount) · \(Int((pageView.scale * 100).rounded()))%"
        saveDelay?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.savePosition() }
        saveDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func savePosition() {
        SavedPositions.save(pageView.file.url, position: pageView.topPosition,
                            scale: pageView.fitsWidth ? nil : pageView.scale)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        suspendDelay?.cancel()
        if window?.occlusionState.contains(.visible) == true { return pageView.resume() }
        let work = DispatchWorkItem { [weak self] in self?.pageView.suspend() }
        suspendDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func windowWillClose(_ notification: Notification) {
        savePosition()
        saveDelay?.cancel()
        suspendDelay?.cancel()
        searchDelay?.cancel()
        watchTimer?.invalidate()
        pageView.file.text.cancelSearch()
        pageView.suspend()
    }

    // MARK: 바뀐 파일 다시 읽기

    private func stamp(of url: URL) -> Stamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return Stamp(modified: .init(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec),
                     size: info.st_size, inode: info.st_ino)
    }

    /// LaTeX가 쓰는 도중에 읽지 않도록, 두 번 이어서 같은 상태일 때만 다시 읽는다.
    func checkFile() {
        guard let url = (document as? NSDocument)?.fileURL, let now = stamp(of: url) else { return }
        if url != pageView.file.url { return reload(from: url, stamp: now) }
        defer { seenStamp = now }
        if now != loadedStamp, now == seenStamp { reload(from: url, stamp: now) }
    }

    private func reload(from url: URL, stamp: Stamp) {
        loadedStamp = stamp
        guard let file = try? PDFFile(url: url, password: pageView.file.password) else { return }
        pageView.replaceFile(with: file)
        if !outlineScroll.isHidden { loadOutline() }
        if !findBar.isHidden { startSearch(jumps: false) }
    }

    // MARK: 찾기

    @objc func showFind(_ sender: Any?) {
        findBar.isHidden = false
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    @objc func closeFind(_ sender: Any?) {
        searchDelay?.cancel()
        pageView.file.text.cancelSearch()
        findBar.isHidden = true
        hits = []
        currentHit = nil
        pageView.setHits([], current: nil)
        window?.makeFirstResponder(pageView)
    }

    private func startSearch(jumps: Bool) {
        searchDelay?.cancel()
        hits = []
        currentHit = nil
        let startPage = pageView.currentPage
        let query = findField.stringValue
        pageView.setHits([], current: nil)
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            pageView.file.text.cancelSearch()
            findCount.stringValue = ""
            return
        }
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
        findCount.stringValue = hits.isEmpty && !searching ? "결과 없음" : "\(place)\(hits.count)\(searching ? "…" : "")"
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

    @objc func toggleOutline(_ sender: Any?) {
        outlineScroll.isHidden.toggle()
        if outlineScroll.isHidden {
            outline = []
            outlineView.reloadData()
        } else {
            splitView.setPosition(240, ofDividerAt: 0)
            loadOutline()
        }
    }

    private func loadOutline() {
        pageView.file.text.outline { [weak self] nodes in
            guard let self = self, !self.outlineScroll.isHidden else { return }
            self.outline = nodes.isEmpty ? [OutlineNode(title: "목차가 없는 파일입니다", target: nil, children: [])] : nodes
            self.outlineView.reloadData()
            if nodes.count == 1 { self.outlineView.expandItem(nodes[0]) }
        }
    }

    @objc private func outlineClicked() {
        guard let node = outlineView.item(atRow: outlineView.clickedRow) as? OutlineNode, let target = node.target else { return }
        pageView.follow(target)
    }

    @objc func toggleInverted(_ sender: Any?) { pageView.inverted.toggle() }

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

extension ViewerWindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(findNext(_:)), #selector(findPrevious(_:)): return !hits.isEmpty
        case #selector(toggleOutline(_:)): item.state = outlineScroll.isHidden ? .off : .on; return true
        case #selector(toggleInverted(_:)): item.state = pageView.inverted ? .on : .off; return true
        default: return true
        }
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

extension ViewerWindowController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    private func children(of item: Any?) -> [OutlineNode] { (item as? OutlineNode)?.children ?? (item == nil ? outline : []) }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }
    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }
    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(of: item).isEmpty }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let label = view.makeView(withIdentifier: identifier, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        label.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = (item as? OutlineNode)?.title ?? ""
        label.toolTip = label.stringValue
        return label
    }
}
