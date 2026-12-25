import AppKit

/// 쪽을 세로로 이어 보여 준다. 보이는 곳 근처의 조각(tile)만 메모리에 두고, 멀어진 조각은 바로 버린다.
final class PageView: NSView {
    struct Position { var page: Int; var point: CGPoint }

    private struct TileKey: Hashable { let page: Int, column: Int, row: Int, generation: Int }
    private enum Job { case tile(TileKey), preview(Int) }

    private final class PageLayer: CALayer {
        let preview = CALayer()
        let marks = CALayer()
        var tiles: [TileKey: TileLayer] = [:]
        override init() {
            super.init()
            marks.zPosition = 1
            addSublayer(preview)
            addSublayer(marks)
        }
        override init(layer: Any) { super.init(layer: layer) }
        required init?(coder: NSCoder) { fatalError() }
    }

    private final class TileLayer: CALayer {
        var unitRect = CGRect.zero  // 배율 1의 쪽 좌표
        var bytes = 0
    }

    private static let tilePixels = CGSize(width: 2048, height: 1024)
    private static let gap: CGFloat = 10
    private static let scaleRange: ClosedRange<CGFloat> = 0.1...10
    private static let previewPixels: CGFloat = 500
    private static let previewLimit = 24

    private(set) var file: PDFFile
    private(set) var scale: CGFloat = 1
    private(set) var fitsWidth = true
    var inverted = false { didSet { if inverted != oldValue { redrawEverything() } } }
    var onChange: (() -> Void)?

    private var heightsBefore: [CGFloat] = []
    private var widest: CGFloat = 0
    private var typicalWidth: CGFloat = 0

    private var pageLayers: [Int: PageLayer] = [:]
    private var previews: [Int: CGImage] = [:]
    private var previewOrder: [Int] = []
    private var links: [Int: [Link]] = [:]
    private var jobs: [Job] = []
    private var rendering = false
    private var generation = 0
    private var epoch = 0  // 파일을 다시 읽거나 색을 뒤집으면 올라간다
    private var zoomSettles: DispatchWorkItem?
    private var idleCleanup: DispatchWorkItem?
    private var lastClipSize = CGSize.zero
    private var suspended = false

    private(set) var selection: TextSelection?
    private var selectionStart: TextPosition?
    private var selectionBusy = false
    private var nextSelection: TextPosition?
    private var selectionID = 0
    private var pressedLink: Link?
    private var hits: [Int: [(number: Int, rects: [CGRect])]] = [:]
    private var currentHit: Int?

    private var backStack: [Position] = []
    private var forwardStack: [Position] = []

    init(file: PDFFile) {
        self.file = file
        super.init(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        measure()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    private var clip: NSClipView? { enclosingScrollView?.contentView }
    private var backing: CGFloat { window?.backingScaleFactor ?? 2 }

    // MARK: 배치

    private func measure() {
        heightsBefore = [0]
        heightsBefore.reserveCapacity(file.pages.count + 1)
        for page in file.pages { heightsBefore.append(heightsBefore.last! + page.size.height) }
        let widths = file.pages.map(\.size.width).sorted()
        widest = widths.last ?? 612
        typicalWidth = widths[widths.count / 2]
    }

    private func top(of page: Int) -> CGFloat { Self.gap * CGFloat(page + 1) + heightsBefore[page] * scale }

    private func frame(of page: Int) -> CGRect {
        let size = file.pages[page].size
        let width = size.width * scale
        func snap(_ value: CGFloat) -> CGFloat { (value * backing).rounded() / backing }
        return CGRect(x: snap(max(Self.gap, (bounds.width - width) / 2)), y: snap(top(of: page)),
                      width: width, height: size.height * scale)
    }

    private func page(atY y: CGFloat) -> Int {
        var low = 0, high = file.pages.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if top(of: middle) <= y { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private func position(at point: CGPoint) -> Position {
        let index = page(atY: point.y)
        let origin = frame(of: index).origin
        return Position(page: index, point: CGPoint(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale))
    }

    private func viewPoint(_ position: Position) -> CGPoint {
        let origin = frame(of: position.page).origin
        return CGPoint(x: origin.x + position.point.x * scale, y: origin.y + position.point.y * scale)
    }

    private func layoutPages() {
        guard let clip = clip else { return }
        let count = file.pages.count
        let size = CGSize(width: max(clip.bounds.width, widest * scale + 2 * Self.gap),
                          height: max(clip.bounds.height, heightsBefore[count] * scale + Self.gap * CGFloat(count + 1)))
        if frame.size != size { setFrameSize(size) }
    }

    private var fittingScale: CGFloat {
        guard let clip = clip, clip.bounds.width > 4 * Self.gap else { return scale }
        return clamp((clip.bounds.width - 2 * Self.gap) / typicalWidth)
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard let clip = clip else { return }
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        center.removeObserver(self)
        center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: clip)
        resized()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        generation += 1
        update()
    }

    @objc private func scrolled() { update(); onChange?() }

    @objc private func resized() {
        guard let clip = clip, clip.bounds.size != lastClipSize else { return }
        let anchor = position(at: clip.bounds.origin)
        lastClipSize = clip.bounds.size
        if fitsWidth {
            applyScale(fittingScale, keeping: anchor, at: .zero)
        } else {
            layoutPages()
            update()
        }
    }

    // MARK: 이동

    var pageCount: Int { file.pages.count }
    var currentPage: Int { page(atY: visibleRect.midY) }
    var topPosition: Position { position(at: clip?.bounds.origin ?? .zero) }

    func scroll(to position: Position, offset: CGPoint = .zero) {
        let index = min(max(position.page, 0), pageCount - 1)
        let point = viewPoint(Position(page: index, point: position.point))
        scroll(origin: CGPoint(x: point.x - offset.x, y: point.y - offset.y))
    }

    private func scroll(origin: CGPoint) {
        guard let clip = clip else { return }
        let target = clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin
        clip.scroll(to: target)
        enclosingScrollView?.reflectScrolledClipView(clip)
        update()
    }

    func goToPage(_ index: Int) {
        scroll(origin: CGPoint(x: clip?.bounds.minX ?? 0,
                               y: top(of: min(max(index, 0), pageCount - 1)) - Self.gap))
    }

    /// 돌아올 자리를 남기고 이동한다.
    func jump(to index: Int, point: CGPoint? = nil) {
        backStack.append(topPosition)
        forwardStack.removeAll()
        if let point = point {
            let y = viewPoint(Position(page: index, point: point)).y
            scroll(origin: CGPoint(x: clip?.bounds.minX ?? 0, y: y - 30))
        } else {
            goToPage(index)
        }
    }

    @objc func goBack(_ sender: Any?) {
        guard let position = backStack.popLast() else { return }
        forwardStack.append(topPosition)
        scroll(to: position)
    }

    @objc func goForward(_ sender: Any?) {
        guard let position = forwardStack.popLast() else { return }
        backStack.append(topPosition)
        scroll(to: position)
    }

    func follow(_ target: Target) {
        switch target.kind {
        case .page(let index, let point): jump(to: index, point: point)
        case .url(let url): NSWorkspace.shared.open(url)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let clip = clip else { return }
        let origin = clip.bounds.origin
        let screen = max(clip.bounds.height - 40, 40)
        func move(_ dx: CGFloat, _ dy: CGFloat) { scroll(origin: CGPoint(x: origin.x + dx, y: origin.y + dy)) }
        switch event.keyCode {
        case 49: move(0, event.modifierFlags.contains(.shift) ? -screen : screen)
        case 121: move(0, screen)
        case 116: move(0, -screen)
        case 125: move(0, 60)
        case 126: move(0, -60)
        case 123: goToPage(topPage - 1)
        case 124: goToPage(topPage + 1)
        case 115: goToPage(0)
        case 119: move(0, bounds.height)
        default: super.keyDown(with: event)
        }
    }

    private var topPage: Int { page(atY: (clip?.bounds.minY ?? 0) + Self.gap + 1) }

    // MARK: 확대와 축소

    private func applyScale(_ newScale: CGFloat, keeping anchor: Position, at offset: CGPoint) {
        scale = clamp(newScale)
        layoutPages()
        zoomSettles?.cancel()
        let settle = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.zoomSettles = nil
            self.generation += 1
            self.update()
        }
        zoomSettles = settle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: settle)
        scroll(to: anchor, offset: offset)
        onChange?()
    }

    func zoom(to newScale: CGFloat, around point: CGPoint? = nil) {
        guard let clip = clip else { return }
        fitsWidth = false
        let point = point ?? CGPoint(x: clip.bounds.midX, y: clip.bounds.midY)
        let offset = CGPoint(x: point.x - clip.bounds.minX, y: point.y - clip.bounds.minY)
        applyScale(newScale, keeping: position(at: point), at: offset)
    }

    func restore(position: Position, scale: CGFloat?) {
        if let scale = scale {
            fitsWidth = false
            applyScale(scale, keeping: position, at: .zero)
        } else {
            scroll(to: position)
        }
    }

    @objc func zoomIn(_ sender: Any?) { zoom(to: scale * 1.2) }
    @objc func zoomOut(_ sender: Any?) { zoom(to: scale / 1.2) }
    @objc func zoomToActualSize(_ sender: Any?) { zoom(to: 1) }
    @objc func zoomToFitWidth(_ sender: Any?) {
        fitsWidth = true
        applyScale(fittingScale, keeping: topPosition, at: .zero)
    }

    override func magnify(with event: NSEvent) {
        zoom(to: scale * (1 + event.magnification), around: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return super.scrollWheel(with: event) }
        zoom(to: scale * (1 + event.scrollingDeltaY * 0.01), around: convert(event.locationInWindow, from: nil))
    }

    // MARK: 조각 관리

    /// 화면 위아래로 `screens`배만큼 넓힌 영역
    private func region(_ screens: CGFloat) -> CGRect {
        guard let visible = clip?.bounds else { return .zero }
        return visible.insetBy(dx: -visible.width * screens / 2, dy: -visible.height * screens)
    }

    private func pages(in rect: CGRect) -> ClosedRange<Int> { page(atY: rect.minY)...page(atY: max(rect.minY, rect.maxY)) }

    private func update() {
        guard !suspended, clip != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let keep = region(1), want = region(0.5)
        guard keep.height > 0 else { return }
        let kept = pages(in: keep)

        for (index, pageLayer) in pageLayers where !kept.contains(index) {
            pageLayer.removeFromSuperlayer()
            pageLayers[index] = nil
        }
        links = links.filter { kept.contains($0.key) }

        for index in kept {
            let pageLayer = pageLayers[index] ?? makePageLayer(index)
            let pageFrame = frame(of: index)
            pageLayer.frame = pageFrame
            pageLayer.preview.frame = pageLayer.bounds
            for (key, tile) in pageLayer.tiles {
                tile.frame = tile.unitRect.applying(CGAffineTransform(scaleX: scale, y: scale))
                if !tile.frame.offsetBy(dx: pageFrame.minX, dy: pageFrame.minY).intersects(keep) {
                    tile.removeFromSuperlayer()
                    pageLayer.tiles[key] = nil
                }
            }
            layoutMarks(on: index, in: pageLayer)
        }

        if zoomSettles == nil { plan(want: want, kept: kept) }
    }

    private func makePageLayer(_ index: Int) -> PageLayer {
        let pageLayer = PageLayer()
        pageLayer.backgroundColor = inverted ? .black : .white
        pageLayer.preview.contents = previews[index]
        layer?.addSublayer(pageLayer)
        pageLayers[index] = pageLayer
        let requestEpoch = epoch
        file.text.links(on: index) { [weak self] links in
            guard let self = self, self.epoch == requestEpoch, self.pageLayers[index] != nil else { return }
            self.links[index] = links
        }
        return pageLayer
    }

    private func pixelRect(of key: TileKey) -> CGRect {
        let size = file.pages[key.page].size, tile = Self.tilePixels, pixelScale = scale * backing
        let whole = CGRect(x: 0, y: 0, width: ceil(size.width * pixelScale), height: ceil(size.height * pixelScale))
        return CGRect(x: CGFloat(key.column) * tile.width, y: CGFloat(key.row) * tile.height,
                      width: tile.width, height: tile.height).intersection(whole)
    }

    /// 지금 필요한 일만 남긴다. 스크롤할 때마다 새로 짜므로 지나간 쪽은 그리지 않는다.
    private func plan(want: CGRect, kept: ClosedRange<Int>) {
        let visible = region(0)
        var onScreen: [(distance: CGFloat, key: TileKey)] = [], nearby = onScreen
        for index in pages(in: want) {
            let pageFrame = frame(of: index)
            let area = want.intersection(pageFrame)
            guard !area.isEmpty, let pageLayer = pageLayers[index] else { continue }
            let pixels = area.offsetBy(dx: -pageFrame.minX, dy: -pageFrame.minY)
                .applying(CGAffineTransform(scaleX: backing, y: backing))
            let tile = Self.tilePixels
            for row in Int(pixels.minY / tile.height)...Int(pixels.maxY / tile.height) {
                for column in Int(pixels.minX / tile.width)...Int(pixels.maxX / tile.width) {
                    let key = TileKey(page: index, column: column, row: row, generation: generation)
                    let rect = pixelRect(of: key)
                    guard pageLayer.tiles[key] == nil, rect.width >= 1, rect.height >= 1 else { continue }
                    let inView = rect.applying(CGAffineTransform(scaleX: 1 / backing, y: 1 / backing))
                        .offsetBy(dx: pageFrame.minX, dy: pageFrame.minY)
                    let distance = abs(inView.midY - visible.midY)
                    if inView.intersects(visible) { onScreen.append((distance, key)) } else { nearby.append((distance, key)) }
                }
            }
        }
        if onScreen.isEmpty { removeOldGenerations() }
        jobs = onScreen.sorted { $0.distance < $1.distance }.map { .tile($0.key) }
        jobs += kept.filter { previews[$0] == nil }.map { .preview($0) }
        jobs += nearby.sorted { $0.distance < $1.distance }.map { .tile($0.key) }
        renderNext()
    }

    /// 새 배율의 조각이 화면을 다 채울 때까지 예전 조각을 늘여서 보여 준다.
    private func removeOldGenerations() {
        for pageLayer in pageLayers.values {
            for (key, tile) in pageLayer.tiles where key.generation != generation {
                tile.removeFromSuperlayer()
                pageLayer.tiles[key] = nil
            }
        }
    }

    private func renderNext() {
        guard !rendering else { return }
        guard !jobs.isEmpty else { return scheduleIdleCleanup() }
        idleCleanup?.cancel()
        rendering = true
        let requestEpoch = epoch
        switch jobs.removeFirst() {
        case .tile(let key):
            let pixels = pixelRect(of: key), pixelScale = scale * backing
            file.renderer.render(page: key.page, scale: pixelScale, pixels: pixels, inverted: inverted) { [weak self] image in
                guard let self = self else { return }
                self.rendering = false
                if self.epoch == requestEpoch, key.generation == self.generation {
                    self.install(image, for: key, unitRect: pixels.applying(CGAffineTransform(scaleX: 1 / pixelScale, y: 1 / pixelScale)))
                }
                self.renderNext()
            }
        case .preview(let index):
            let size = file.pages[index].size
            let previewScale = Self.previewPixels / max(size.width, size.height)
            let pixels = CGRect(x: 0, y: 0, width: max(1, (size.width * previewScale).rounded()),
                                height: max(1, (size.height * previewScale).rounded()))
            file.renderer.render(page: index, scale: previewScale, pixels: pixels, inverted: inverted) { [weak self] image in
                guard let self = self else { return }
                self.rendering = false
                if self.epoch == requestEpoch, let image = image { self.storePreview(image, for: index) }
                self.renderNext()
            }
        }
    }

    private func install(_ image: CGImage?, for key: TileKey, unitRect: CGRect) {
        guard let image = image, let pageLayer = pageLayers[key.page], pageLayer.tiles[key] == nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let tile = TileLayer()
        tile.unitRect = unitRect
        tile.bytes = image.bytesPerRow * image.height
        tile.contents = image
        tile.frame = unitRect.applying(CGAffineTransform(scaleX: scale, y: scale))
        pageLayer.addSublayer(tile)
        pageLayer.tiles[key] = tile
        let visible = region(0)
        let waiting = jobs.contains { job in
            guard case .tile(let other) = job, let layer = pageLayers[other.page] else { return false }
            return pixelRect(of: other).applying(CGAffineTransform(scaleX: 1 / backing, y: 1 / backing))
                .offsetBy(dx: layer.frame.minX, dy: layer.frame.minY).intersects(visible)
        }
        if !waiting { removeOldGenerations() }
        CATransaction.commit()
    }

    private func storePreview(_ image: CGImage, for index: Int) {
        previews[index] = image
        previewOrder.append(index)
        if previewOrder.count > Self.previewLimit { previews[previewOrder.removeFirst()] = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pageLayers[index]?.preview.contents = image
        CATransaction.commit()
    }

    private func scheduleIdleCleanup() {
        idleCleanup?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.file.renderer.dropCaches()
            self?.file.text.dropCaches()
        }
        idleCleanup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    /// 가려진 창과 뒤쪽 탭은 큰 조각을 내려놓고 작은 미리보기만 남긴다.
    func suspend() {
        guard !suspended else { return }
        suspended = true
        jobs.removeAll()
        for pageLayer in pageLayers.values {
            pageLayer.tiles.values.forEach { $0.removeFromSuperlayer() }
            pageLayer.tiles.removeAll()
        }
        file.renderer.dropCaches()
        file.text.dropCaches()
    }

    func resume() {
        guard suspended else { return }
        suspended = false
        update()
    }

    private func redrawEverything() {
        epoch += 1
        generation += 1
        previews.removeAll()
        previewOrder.removeAll()
        for pageLayer in pageLayers.values {
            pageLayer.backgroundColor = inverted ? .black : .white
            pageLayer.preview.contents = nil
        }
        update()
    }

    /// 보던 자리를 지키면서 파일을 바꿔 끼운다.
    func replaceFile(with newFile: PDFFile) {
        let position = topPosition
        file.text.cancelSearch()
        file = newFile
        measure()
        jobs.removeAll()
        for index in pageLayers.keys where index >= newFile.pages.count {
            pageLayers[index]?.removeFromSuperlayer()
            pageLayers[index] = nil
        }
        links.removeAll()
        clearSelection()
        setHits([], current: nil)
        epoch += 1
        generation += 1
        previews.removeAll()
        previewOrder.removeAll()
        let currentEpoch = epoch
        for index in pageLayers.keys {
            newFile.text.links(on: index) { [weak self] links in
                guard let self = self, self.epoch == currentEpoch, self.pageLayers[index] != nil else { return }
                self.links[index] = links
            }
        }
        if fitsWidth { scale = fittingScale }
        layoutPages()
        scroll(to: position)
        onChange?()
    }

    var tileBytes: Int { pageLayers.values.reduce(0) { $0 + $1.tiles.values.reduce(0) { $0 + $1.bytes } } }
    var isIdle: Bool { !rendering && jobs.isEmpty && zoomSettles == nil }

    // MARK: 검색 결과와 선택 표시

    func setHits(_ newHits: [SearchHit], current: Int?) {
        hits.removeAll()
        for (number, hit) in newHits.enumerated() { hits[hit.page, default: []].append((number, hit.rects)) }
        currentHit = current
        redrawMarks()
    }

    func reveal(_ hit: SearchHit) {
        guard let rect = hit.rects.first, let clip = clip else { return }
        let point = viewPoint(Position(page: hit.page, point: rect.origin))
        let inView = CGRect(origin: point, size: CGSize(width: rect.width * scale, height: rect.height * scale))
        guard !clip.bounds.insetBy(dx: 0, dy: 20).contains(inView) else { return }
        let x = inView.minX < clip.bounds.minX || inView.maxX > clip.bounds.maxX
            ? inView.midX - clip.bounds.width / 2 : clip.bounds.minX
        scroll(origin: CGPoint(x: x, y: inView.midY - clip.bounds.height / 3))
    }

    private func redrawMarks() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, pageLayer) in pageLayers { layoutMarks(on: index, in: pageLayer) }
        CATransaction.commit()
    }

    private func layoutMarks(on index: Int, in pageLayer: PageLayer) {
        var marks: [(CGRect, CGColor)] = []
        for hit in hits[index] ?? [] {
            let color = (hit.number == currentHit ? NSColor.systemOrange : .systemYellow).withAlphaComponent(0.45).cgColor
            marks += hit.rects.map { ($0, color) }
        }
        let selected = NSColor.systemBlue.withAlphaComponent(0.3).cgColor
        marks += (selection?.rects[index] ?? []).map { ($0, selected) }

        let container = pageLayer.marks
        while (container.sublayers?.count ?? 0) > marks.count { container.sublayers?.last?.removeFromSuperlayer() }
        while (container.sublayers?.count ?? 0) < marks.count { container.addSublayer(CALayer()) }
        for (mark, markLayer) in zip(marks, container.sublayers ?? []) {
            markLayer.frame = mark.0.applying(CGAffineTransform(scaleX: scale, y: scale))
            markLayer.backgroundColor = mark.1
        }
    }

    // MARK: 마우스

    private func link(at position: Position) -> Link? {
        links[position.page]?.first { $0.rect.contains(position.point) }
    }

    private func textPosition(of event: NSEvent) -> TextPosition {
        let position = self.position(at: convert(event.locationInWindow, from: nil))
        return TextPosition(page: position.page, point: position.point)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let start = textPosition(of: event)
        clearSelection()
        pressedLink = link(at: Position(page: start.page, point: start.point))
        selectionStart = start
        if event.clickCount >= 2 {
            pressedLink = nil
            requestSelection(to: start, by: event.clickCount == 2 ? .word : .line)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        pressedLink = nil
        autoscroll(with: event)
        requestSelection(to: textPosition(of: event), by: .character)
    }

    override func mouseUp(with event: NSEvent) {
        if let link = pressedLink { follow(link.target) }
        pressedLink = nil
    }

    private func clearSelection() {
        selectionID += 1
        nextSelection = nil
        selection = nil
        redrawMarks()
    }

    private func requestSelection(to end: TextPosition, by granularity: TextEngine.Granularity) {
        guard let start = selectionStart else { return }
        guard !selectionBusy else { nextSelection = end; return }
        selectionBusy = true
        let id = selectionID
        file.text.select(from: start, to: end, by: granularity) { [weak self] result in
            guard let self = self else { return }
            self.selectionBusy = false
            if id == self.selectionID {
                self.selection = result
                self.redrawMarks()
            }
            if let next = self.nextSelection {
                self.nextSelection = nil
                self.requestSelection(to: next, by: .character)
            }
        }
    }

    @objc func copy(_ sender: Any?) {
        guard let string = selection?.string else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let position = self.position(at: convert(event.locationInWindow, from: nil))
        let onPage = CGRect(origin: .zero, size: file.pages[position.page].size).contains(position.point)
        (link(at: position) != nil ? NSCursor.pointingHand : onPage ? .iBeam : .arrow).set()
    }
}

extension PageView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return selection != nil
        case #selector(goBack(_:)): return !backStack.isEmpty
        case #selector(goForward(_:)): return !forwardStack.isEmpty
        case #selector(zoomToFitWidth(_:)): item.state = fitsWidth ? .on : .off; return true
        default: return true
        }
    }
}
