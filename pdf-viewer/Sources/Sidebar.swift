import AppKit

/// 쪽 미리보기와 목차. 지금 보는 곳을 늘 강조해 둔다.
final class SidebarController: NSViewController {
    enum Mode: Int { case pages, outline }

    private static let modeKey = "sidebarMode"
    private static let thumbnailWidth: CGFloat = 120
    private static let cacheLimit = 40

    var onSelectPage: ((Int) -> Void)?
    var onSelectTarget: ((Target) -> Void)?

    private var file: PDFFile
    private(set) var mode: Mode
    private let picker = NSSegmentedControl(labels: ["쪽", "목차"], trackingMode: .selectOne, target: nil, action: nil)
    private let pagesScroll = NSScrollView()
    private let pagesTable = NSTableView()
    private let outlineScroll = NSScrollView()
    private let outlineView = NSOutlineView()
    private let emptyLabel = NSTextField(labelWithString: "이 문서에는 목차가 없습니다")

    private var outline: [OutlineNode] = []
    private var outlineLoaded = false
    private var visiblePages = 0...0
    private var isSyncing = false

    private var thumbnails: [Int: CGImage] = [:]
    private var thumbnailOrder: [Int] = []
    private var wanted: [Int] = []
    private var isRendering = false
    private var isSuspended = false
    private var epoch = 0

    init(file: PDFFile) {
        self.file = file
        mode = Mode(rawValue: UserDefaults.standard.integer(forKey: Self.modeKey)) ?? .pages
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 600))
        picker.target = self
        picker.action = #selector(pickerChanged)
        picker.segmentDistribution = .fillEqually

        for (table, scroll) in [(pagesTable, pagesScroll), (outlineView as NSTableView, outlineScroll)] {
            let column = NSTableColumn(identifier: .init("main"))
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.headerView = nil
            table.style = .sourceList
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
        }
        pagesTable.allowsMultipleSelection = true  // 두 쪽 보기에서 두 쪽을 함께 강조한다
        pagesTable.dataSource = self
        pagesTable.delegate = self
        outlineView.outlineTableColumn = outlineView.tableColumns[0]
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.action = #selector(outlineClicked)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.lineBreakMode = .byWordWrapping
        emptyLabel.maximumNumberOfLines = 0
        emptyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let safe = root.safeAreaLayoutGuide
        for view in [picker, pagesScroll, outlineScroll, emptyLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            picker.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            picker.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            picker.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            emptyLabel.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 24),
            emptyLabel.leadingAnchor.constraint(equalTo: picker.leadingAnchor),
            emptyLabel.trailingAnchor.constraint(equalTo: picker.trailingAnchor),
        ])
        for scroll in [pagesScroll, outlineScroll] {
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 8),
                scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        view = root
        show(mode)
    }

    @objc private func pickerChanged() { show(Mode(rawValue: picker.selectedSegment) ?? .pages) }

    func show(_ newMode: Mode) {
        _ = view
        mode = newMode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
        picker.selectedSegment = mode.rawValue
        pagesScroll.isHidden = mode != .pages
        outlineScroll.isHidden = mode != .outline
        emptyLabel.isHidden = true
        if mode == .outline { loadOutline() }
        highlightCurrent(scrolls: true)
    }

    // MARK: 문서와 맞추기

    func follow(_ pages: ClosedRange<Int>) {
        guard pages != visiblePages, isViewLoaded else { return }
        visiblePages = pages
        highlightCurrent(scrolls: true)
    }

    private func highlightCurrent(scrolls: Bool) {
        isSyncing = true
        defer { isSyncing = false }
        switch mode {
        case .pages:
            guard visiblePages.upperBound < pagesTable.numberOfRows else { return }
            pagesTable.selectRowIndexes(IndexSet(integersIn: visiblePages), byExtendingSelection: false)
            if scrolls {
                pagesTable.scrollRowToVisible(visiblePages.upperBound)
                pagesTable.scrollRowToVisible(visiblePages.lowerBound)
            }
        case .outline:
            var current: Int?
            for row in 0..<outlineView.numberOfRows {
                if case .page(let page, _)? = (outlineView.item(atRow: row) as? OutlineNode)?.target?.kind,
                   page <= visiblePages.lowerBound { current = row }
            }
            guard let row = current else { return outlineView.deselectAll(nil) }
            // 한 쪽에 절이 여럿이면, 방금 누른 절의 강조를 뺏지 않는다.
            if case .page(let page, _)? = (outlineView.item(atRow: outlineView.selectedRow) as? OutlineNode)?.target?.kind,
               visiblePages.contains(page) { return }
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            if scrolls { outlineView.scrollRowToVisible(row) }
        }
    }

    func replaceFile(with newFile: PDFFile) {
        file = newFile
        epoch += 1
        outlineLoaded = false
        visiblePages = 0...0
        forgetThumbnails()
        guard isViewLoaded else { return }
        isSyncing = true
        pagesTable.reloadData()
        isSyncing = false
        if mode == .outline { loadOutline() }
    }

    func redraw(_ pages: Set<Int>) {
        epoch += 1
        for page in pages { thumbnails[page] = nil }
        thumbnailOrder.removeAll { pages.contains($0) }
        // 새로 그릴 때까지는 전에 그린 것을 보여 준다. 안 보이는 줄은 보일 때 그린다.
        if isViewLoaded { pages.forEach(requestThumbnail) }
    }

    func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        forgetThumbnails()
        reloadImages()
    }

    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        reloadImages()
    }

    private func reloadImages() {
        guard isViewLoaded else { return }
        pagesTable.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? ThumbnailCell else { return }
            cell.picture.image = nil
            if !self.isSuspended { self.requestThumbnail(row) }
        }
    }

    // MARK: 쪽 미리보기

    private func forgetThumbnails() {
        thumbnails.removeAll()
        thumbnailOrder.removeAll()
        wanted.removeAll()
    }

    /// 한 번에 하나만 그려서 본문을 그리는 일을 막지 않는다. 지나간 줄은 건너뛴다.
    private func requestThumbnail(_ page: Int) {
        guard !isSuspended, thumbnails[page] == nil else { return }
        wanted.removeAll { $0 == page }
        wanted.append(page)
        renderNextThumbnail()
    }

    private func renderNextThumbnail() {
        guard !isRendering, let page = wanted.popLast() else { return }
        guard page < file.pages.count, pagesTable.rowView(atRow: page, makeIfNecessary: false) != nil else {
            return renderNextThumbnail()
        }
        isRendering = true
        let size = file.pages[page].size, requestEpoch = epoch
        let scale = Self.thumbnailWidth * (view.window?.backingScaleFactor ?? 2) / size.width
        let pixels = CGRect(x: 0, y: 0, width: (size.width * scale).rounded(), height: max(1, (size.height * scale).rounded()))
        file.renderer.render(page: page, scale: scale, pixels: pixels, inverted: false) { [weak self] image in
            guard let self = self else { return }
            self.isRendering = false
            if requestEpoch != self.epoch {
                self.requestThumbnail(page)
            } else if !self.isSuspended, let image = image {
                self.thumbnails[page] = image
                self.thumbnailOrder.append(page)
                if self.thumbnailOrder.count > Self.cacheLimit { self.thumbnails[self.thumbnailOrder.removeFirst()] = nil }
                self.cell(for: page)?.show(image)
            }
            self.renderNextThumbnail()
        }
    }

    private func cell(for page: Int) -> ThumbnailCell? {
        guard page < pagesTable.numberOfRows else { return nil }
        return pagesTable.view(atColumn: 0, row: page, makeIfNecessary: false) as? ThumbnailCell
    }

    var thumbnailCount: Int { thumbnails.count }

    // MARK: 목차

    private func loadOutline() {
        guard !outlineLoaded else { emptyLabel.isHidden = !outline.isEmpty; return }
        outlineLoaded = true
        let requestEpoch = epoch
        file.text.outline { [weak self] nodes in
            guard let self = self, self.epoch == requestEpoch else { self?.outlineLoaded = false; return }
            self.outline = nodes
            self.outlineView.reloadData()
            if nodes.count == 1 { self.outlineView.expandItem(nodes[0]) }
            self.emptyLabel.isHidden = !nodes.isEmpty || self.mode != .outline
            self.highlightCurrent(scrolls: true)
        }
    }

    @objc private func outlineClicked() {
        guard let node = outlineView.item(atRow: outlineView.clickedRow) as? OutlineNode, let target = node.target else { return }
        onSelectTarget?(target)
    }
}

private final class ThumbnailCell: NSTableCellView {
    let picture = NSImageView()
    let number = NSTextField(labelWithString: "")
    private var ratio: NSLayoutConstraint?

    init() {
        super.init(frame: .zero)
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.backgroundColor = .white
        picture.layer?.borderColor = NSColor.black.withAlphaComponent(0.15).cgColor
        picture.layer?.borderWidth = 0.5
        number.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        number.alignment = .center
        textField = number
        for view in [picture, number] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            picture.centerXAnchor.constraint(equalTo: centerXAnchor),
            number.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 4),
            number.centerXAnchor.constraint(equalTo: centerXAnchor),
            number.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        picture.setContentHuggingPriority(.defaultLow, for: .vertical)
        picture.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        picture.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    func prepare(page: Int, size: CGSize) {
        number.stringValue = "\(page + 1)"
        picture.image = nil
        ratio?.isActive = false
        ratio = picture.widthAnchor.constraint(equalTo: picture.heightAnchor, multiplier: size.width / size.height)
        ratio?.isActive = true
        setAccessibilityLabel("\(page + 1)쪽")
    }

    func show(_ image: CGImage) { picture.image = NSImage(cgImage: image, size: .zero) }
}

extension SidebarController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { file.pages.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let size = file.pages[row].size
        return min(max(Self.thumbnailWidth * size.height / size.width, 30), 220).rounded() + 34
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("page")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? ThumbnailCell ?? ThumbnailCell()
        cell.identifier = identifier
        cell.prepare(page: row, size: file.pages[row].size)
        if let image = thumbnails[row] { cell.show(image) }
        return cell
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) { requestThumbnail(row) }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing, notification.object as? NSTableView === pagesTable, pagesTable.selectedRow >= 0 else { return }
        onSelectPage?(pagesTable.selectedRow)
    }
}

extension SidebarController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    private func children(of item: Any?) -> [OutlineNode] { (item as? OutlineNode)?.children ?? (item == nil ? outline : []) }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }
    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }
    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(of: item).isEmpty }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("title")
        let cell: NSTableCellView
        if let reused = view.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }
        cell.textField?.stringValue = (item as? OutlineNode)?.title ?? ""
        cell.toolTip = cell.textField?.stringValue
        return cell
    }
}
