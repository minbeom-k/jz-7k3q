import AppKit
import IOSurface

struct PageLayout: Equatable {
    var twoUp = false
    /// 두 쪽 보기에서 첫 쪽을 책 표지처럼 오른쪽에 혼자 둔다.
    var cover = false
    /// 끄면 한 번에 한 줄(한 쪽이나 두 쪽)만 보여 준다.
    var continuous = true
}

enum Fit: Int { case none, width, page }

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
    private static let spine: CGFloat = 2  // 마주 보는 두 쪽 사이
    private static let scaleRange: ClosedRange<CGFloat> = 0.1...10
    private static let previewPixels: CGFloat = 500
    private static let previewLimit = 24

    private(set) var file: PDFFile
    private(set) var scale: CGFloat = 1
    private(set) var fit = Fit.width
    private(set) var pageLayout = PageLayout()
    private var shownRow = 0  // 연속 스크롤을 껐을 때 보이는 줄
    var inverted = false { didSet { if inverted != oldValue { redrawEverything() } } }
    var onChange: (() -> Void)?

    /// 형광펜을 바꾼 값과 되돌리기 메뉴에 쓸 이름을 넘긴다.
    var onEdit: ((Edits, String) -> Void)?
    var highlightColor = HighlightColor.yellow
    /// 켜 두면 글자를 드래그하는 대로 칠한다.
    var highlightMode = false { didSet { onChange?() } }

    private var heightsBefore: [CGFloat] = []
    private var widest: CGFloat = 0
    private var typical = CGSize.zero

    private var pageLayers: [Int: PageLayer] = [:]
    private var previews: [Int: CGImage] = [:]
    private var previewOrder: [Int] = []
    private var links: [Int: [Link]] = [:]
    private var savedHighlights: [Int: [SavedHighlight]] = [:]
    private(set) var edits = Edits()
    private(set) var selectedHighlight: (page: Int, id: HighlightID)?
    private var jobs: [Job] = []
    private var rendering = false
    private var generation = 0
    private var fileEpoch = 0  // 파일을 다시 읽으면 올라간다
    private var drawEpoch = 0  // 전에 그린 미리보기를 못 쓰게 되면 올라간다
    private var zoomSettles: DispatchWorkItem?
    private var idleCleanup: DispatchWorkItem?
    private var lastViewport = CGSize.zero
    private var lastOffset = CGPoint.zero
    private var wheelTravel: CGFloat = 0
    private var wheelTurned = false
    private var lastTurn = TimeInterval(0)
    private var suspended = false

    private(set) var selection: TextSelection?
    private var selectionStart: TextPosition?
    private var selectionBusy = false
    private var nextSelection: TextPosition?
    private var selectionID = 0
    private var pressedLink: Link?
    private var dragged = false
    private var highlightWhenSelected = false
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
    static var forcedBacking: CGFloat?  // Retina가 아닌 기계에서 Retina 메모리를 재는 시험용
    private var backing: CGFloat { Self.forcedBacking ?? window?.backingScaleFactor ?? 2 }

    // MARK: 배치

    private func measure() {
        heightsBefore = [0]
        for row in 0..<rowCount {
            heightsBefore.append(heightsBefore.last! + pages(inRow: row).map { file.pages[$0].size.height }.max()!)
        }
        let widths = file.pages.map(\.size.width).sorted(), heights = file.pages.map(\.size.height).sorted()
        widest = widths.last!
        typical = CGSize(width: widths[widths.count / 2], height: heights[heights.count / 2])
        shownRow = min(shownRow, rowCount - 1)
    }

    private var columns: CGFloat { pageLayout.twoUp ? 2 : 1 }
    private var rowCount: Int { row(of: file.pages.count - 1) + 1 }

    private func row(of page: Int) -> Int {
        guard pageLayout.twoUp else { return page }
        return pageLayout.cover ? (page + 1) / 2 : page / 2
    }

    private func pages(inRow row: Int) -> ClosedRange<Int> {
        guard pageLayout.twoUp else { return row...row }
        let first = pageLayout.cover ? 2 * row - 1 : 2 * row
        return max(first, 0)...min(first + 1, file.pages.count - 1)
    }

    private func isOnRight(_ page: Int) -> Bool { (page % 2 == 1) != pageLayout.cover }

    private var shownRows: ClosedRange<Int> { pageLayout.continuous ? 0...(rowCount - 1) : shownRow...shownRow }

    private var contentHeight: CGFloat {
        let rows = shownRows
        return (heightsBefore[rows.upperBound + 1] - heightsBefore[rows.lowerBound]) * scale
            + Self.gap * CGFloat(rows.count + 1)
    }

    private func top(ofRow row: Int) -> CGFloat {
        let first = shownRows.lowerBound
        return max(0, (bounds.height - contentHeight) / 2) + Self.gap * CGFloat(row - first + 1)
            + (heightsBefore[row] - heightsBefore[first]) * scale
    }

    func frame(of page: Int) -> CGRect {
        let size = CGSize(width: file.pages[page].size.width * scale, height: file.pages[page].size.height * scale)
        func snap(_ value: CGFloat) -> CGFloat { (value * backing).rounded() / backing }
        let x: CGFloat
        if pageLayout.twoUp {
            x = isOnRight(page) ? bounds.width / 2 + Self.spine / 2 : bounds.width / 2 - Self.spine / 2 - size.width
        } else {
            x = max(Self.gap, (bounds.width - size.width) / 2)
        }
        return CGRect(origin: CGPoint(x: snap(x), y: snap(top(ofRow: row(of: page)))), size: size)
    }

    private func row(atY y: CGFloat) -> Int {
        var low = shownRows.lowerBound, high = shownRows.upperBound
        while low < high {
            let middle = (low + high + 1) / 2
            if top(ofRow: middle) <= y { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private func position(at point: CGPoint) -> Position {
        let candidates = pages(inRow: row(atY: point.y))
        let index = candidates.count == 2 && point.x >= bounds.width / 2 ? candidates.upperBound : candidates.lowerBound
        let origin = frame(of: index).origin
        return Position(page: index, point: CGPoint(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale))
    }

    private func viewPoint(_ position: Position) -> CGPoint {
        let origin = frame(of: position.page).origin
        return CGPoint(x: origin.x + position.point.x * scale, y: origin.y + position.point.y * scale)
    }

    /// 도구 막대에 가린 부분을 뺀, 실제로 읽을 수 있는 영역
    var viewport: CGRect {
        guard let clip = clip else { return .zero }
        let insets = clip.contentInsets
        return CGRect(x: clip.bounds.minX + insets.left, y: clip.bounds.minY + insets.top,
                      width: max(0, clip.bounds.width - insets.left - insets.right),
                      height: max(0, clip.bounds.height - insets.top - insets.bottom))
    }

    private var viewportOffset: CGPoint {
        CGPoint(x: clip?.contentInsets.left ?? 0, y: clip?.contentInsets.top ?? 0)
    }

    private func layoutPages() {
        let viewport = self.viewport
        let size = CGSize(width: max(viewport.width, widest * columns * scale + Self.spine * (columns - 1) + 2 * Self.gap),
                          height: max(viewport.height, contentHeight))
        if frame.size != size { setFrameSize(size) }
    }

    private var fittingScale: CGFloat {
        let viewport = self.viewport
        guard viewport.width > 4 * Self.gap, viewport.height > 4 * Self.gap else { return scale }
        let width = (viewport.width - 2 * Self.gap - Self.spine * (columns - 1)) / (typical.width * columns)
        return clamp(fit == .page ? min(width, (viewport.height - 2 * Self.gap) / typical.height) : width)
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
    }

    func setLayout(_ newLayout: PageLayout) {
        guard newLayout != pageLayout else { return }
        let page = currentPage
        pageLayout = newLayout
        measure()
        shownRow = row(of: page)
        if fit == .none { layoutPages() } else { applyScale(fittingScale, keeping: topPosition) }
        goToPage(page)
        onChange?()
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

    @objc private func scrolled() {
        // 찾기 막대가 나타나면 클립 뷰의 크기는 그대로이고 여백만 바뀐다.
        if viewport.size != lastViewport { resized() } else { update() }
        onChange?()
    }

    @objc private func resized() {
        guard let clip = clip, viewport.size != lastViewport else { return }
        // 여백이 바뀌기 전에 맨 위에 보이던 자리를, 바뀐 뒤의 맨 위로 옮긴다.
        let anchor = position(at: CGPoint(x: clip.bounds.minX + lastOffset.x, y: clip.bounds.minY + lastOffset.y))
        lastViewport = viewport.size
        lastOffset = viewportOffset
        if fit == .none {
            layoutPages()
            scroll(to: anchor)
        } else {
            applyScale(fittingScale, keeping: anchor)
        }
    }

    // MARK: 이동

    var pageCount: Int { file.pages.count }
    /// 화면 가운데에 있는 줄의 첫 쪽
    var currentPage: Int { currentPages.lowerBound }
    var currentPages: ClosedRange<Int> { pages(inRow: row(atY: viewport.midY)) }
    var topPosition: Position { position(at: viewport.origin) }

    private func show(rowOf page: Int) {
        guard !pageLayout.continuous, row(of: page) != shownRow else { return }
        shownRow = row(of: page)
        layoutPages()
    }

    /// `offset`은 클립 뷰 왼쪽 위에서 잰 거리다.
    func scroll(to position: Position, offset: CGPoint? = nil) {
        let index = min(max(position.page, 0), pageCount - 1)
        show(rowOf: index)
        let point = viewPoint(Position(page: index, point: position.point)), offset = offset ?? viewportOffset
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
        let index = min(max(index, 0), pageCount - 1)
        show(rowOf: index)
        scroll(origin: CGPoint(x: clip?.bounds.minX ?? 0, y: top(ofRow: row(of: index)) - Self.gap - viewportOffset.y))
        onChange?()
    }

    @objc func goToPreviousPage(_ sender: Any?) { turn(by: -1) }
    @objc func goToNextPage(_ sender: Any?) { turn(by: 1) }

    private func turn(by step: Int, toBottom: Bool = false) {
        let current = row(atY: viewport.minY + Self.gap + 1)
        let next = min(max(current + step, 0), rowCount - 1)
        guard next != current else { return }
        goToPage(pages(inRow: next).lowerBound)
        if toBottom { scroll(origin: CGPoint(x: clip?.bounds.minX ?? 0, y: bounds.height)) }
    }

    /// 돌아올 자리를 남기고 이동한다.
    func jump(to index: Int, point: CGPoint? = nil) {
        backStack.append(topPosition)
        forwardStack.removeAll()
        if let point = point {
            show(rowOf: index)
            let y = viewPoint(Position(page: index, point: point)).y
            scroll(origin: CGPoint(x: clip?.bounds.minX ?? 0, y: y - 30 - viewportOffset.y))
            onChange?()
        } else {
            goToPage(index)
        }
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    @objc func goBack(_ sender: Any?) {
        guard let position = backStack.popLast() else { return }
        forwardStack.append(topPosition)
        scroll(to: position)
        onChange?()
    }

    @objc func goForward(_ sender: Any?) {
        guard let position = forwardStack.popLast() else { return }
        backStack.append(topPosition)
        scroll(to: position)
        onChange?()
    }

    func follow(_ target: Target) {
        switch target.kind {
        case .page(let index, let point): jump(to: index, point: point)
        case .url(let url): NSWorkspace.shared.open(url)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let clip = clip else { return }
        let origin = clip.bounds.origin, viewport = self.viewport
        let screen = max(viewport.height - 40, 40)
        func move(_ dy: CGFloat) {
            let atEdge = dy > 0 ? viewport.maxY >= bounds.height - 1 : viewport.minY <= 1
            if !pageLayout.continuous, atEdge { return turn(by: dy > 0 ? 1 : -1, toBottom: dy < 0) }
            scroll(origin: CGPoint(x: origin.x, y: origin.y + dy))
        }
        switch event.keyCode {
        case 49: move(event.modifierFlags.contains(.shift) ? -screen : screen)
        case 121: move(screen)
        case 116: move(-screen)
        case 125: move(60)
        case 126: move(-60)
        case 123: turn(by: -1)
        case 124: turn(by: 1)
        case 115: goToPage(0)
        case 119: goToPage(pageCount - 1)
        case 51, 117: deleteHighlight(nil)
        case 53 where highlightMode: highlightMode = false
        default: super.keyDown(with: event)
        }
    }

    // MARK: 확대와 축소

    private func applyScale(_ newScale: CGFloat, keeping anchor: Position, at offset: CGPoint? = nil) {
        scale = clamp(newScale)
        show(rowOf: min(anchor.page, pageCount - 1))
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
        fit = .none
        let point = point ?? CGPoint(x: viewport.midX, y: viewport.midY)
        let offset = CGPoint(x: point.x - clip.bounds.minX, y: point.y - clip.bounds.minY)
        applyScale(newScale, keeping: position(at: point), at: offset)
    }

    func restore(position: Position, layout: PageLayout, fit newFit: Fit, scale newScale: CGFloat) {
        pageLayout = layout
        fit = newFit
        measure()
        applyScale(fit == .none ? newScale : fittingScale, keeping: position)
    }

    @objc func zoomIn(_ sender: Any?) { zoom(to: scale * 1.2) }
    @objc func zoomOut(_ sender: Any?) { zoom(to: scale / 1.2) }
    @objc func zoomToActualSize(_ sender: Any?) { zoom(to: 1) }
    @objc func zoomToFitWidth(_ sender: Any?) { setFit(.width) }
    @objc func zoomToFitPage(_ sender: Any?) { setFit(.page) }

    private func setFit(_ newFit: Fit) {
        let page = currentPage, position = topPosition
        fit = newFit
        applyScale(fittingScale, keeping: position)
        if fit == .page { goToPage(page) }
    }

    override func magnify(with event: NSEvent) {
        zoom(to: scale * (1 + event.magnification), around: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            return zoom(to: scale * (1 + event.scrollingDeltaY * 0.01), around: convert(event.locationInWindow, from: nil))
        }
        if event.phase == .began { wheelTravel = 0; wheelTurned = false }
        let delta = event.scrollingDeltaY
        let atEdge = delta < 0 ? viewport.maxY >= bounds.height - 1 : viewport.minY <= 1
        guard !pageLayout.continuous, atEdge, abs(delta) > abs(event.scrollingDeltaX) else {
            return super.scrollWheel(with: event)
        }
        // 한 번 쓸면 한 장만 넘긴다. 관성으로 들어오는 이벤트는 버린다.
        guard event.momentumPhase.isEmpty else { return }
        if event.phase.isEmpty {
            guard event.timestamp - lastTurn > 0.25 else { return }
        } else {
            wheelTravel += delta
            guard !wheelTurned, abs(wheelTravel) > 30 else { return }
            wheelTurned = true
        }
        lastTurn = event.timestamp
        turn(by: delta < 0 ? 1 : -1, toBottom: delta > 0)
    }

    // MARK: 조각 관리

    /// 화면 위아래로 `screens`배만큼 넓힌 영역
    private func region(_ screens: CGFloat) -> CGRect {
        guard let visible = clip?.bounds else { return .zero }
        return visible.insetBy(dx: -visible.width * screens / 2, dy: -visible.height * screens)
    }

    private func pages(in rect: CGRect) -> ClosedRange<Int> {
        pages(inRow: row(atY: rect.minY)).lowerBound...pages(inRow: row(atY: max(rect.minY, rect.maxY))).upperBound
    }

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
        savedHighlights = savedHighlights.filter { kept.contains($0.key) }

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
        loadItems(on: index)
        return pageLayer
    }

    private func loadItems(on index: Int) {
        let requestEpoch = fileEpoch
        file.text.items(on: index) { [weak self] links, highlights in
            guard let self = self, self.fileEpoch == requestEpoch, self.pageLayers[index] != nil else { return }
            self.links[index] = links
            self.savedHighlights[index] = highlights
        }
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
        let requestEpoch = drawEpoch
        switch jobs.removeFirst() {
        case .tile(let key):
            let pixels = pixelRect(of: key), pixelScale = scale * backing
            file.renderer.renderSurface(page: key.page, scale: pixelScale, pixels: pixels, inverted: inverted) { [weak self] surface in
                guard let self = self else { return }
                self.rendering = false
                if self.drawEpoch == requestEpoch, key.generation == self.generation {
                    self.install(surface, for: key, unitRect: pixels.applying(CGAffineTransform(scaleX: 1 / pixelScale, y: 1 / pixelScale)))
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
                if self.drawEpoch == requestEpoch, let image = image { self.storePreview(image, for: index) }
                self.renderNext()
            }
        }
    }

    private func install(_ surface: IOSurface?, for key: TileKey, unitRect: CGRect) {
        guard let surface = surface, let pageLayer = pageLayers[key.page], pageLayer.tiles[key] == nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let tile = TileLayer()
        tile.unitRect = unitRect
        tile.bytes = surface.allocationSize
        tile.contents = surface
        tile.isOpaque = true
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
        drawEpoch += 1
        generation += 1
        previews.removeAll()
        previewOrder.removeAll()
        for pageLayer in pageLayers.values {
            pageLayer.backgroundColor = inverted ? .black : .white
            pageLayer.preview.contents = nil
        }
        update()
    }

    /// 바뀐 쪽만 다시 그린다. 새로 그릴 때까지는 전에 그린 것이 남아 있다.
    func show(_ newEdits: Edits) {
        let changed = newEdits.pagesChanged(from: edits)
        edits = newEdits
        selectedHighlight = nil
        file.renderer.setEdits(newEdits)
        drawEpoch += 1
        generation += 1
        for page in changed { previews[page] = nil }
        previewOrder.removeAll { changed.contains($0) }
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
        savedHighlights.removeAll()
        edits = Edits()
        clearSelection()
        setHits([], current: nil)
        fileEpoch += 1
        drawEpoch += 1
        generation += 1
        previews.removeAll()
        previewOrder.removeAll()
        pageLayers.keys.forEach(loadItems)
        if fit != .none { scale = fittingScale }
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
        guard let rect = hit.rects.first else { return }
        show(rowOf: hit.page)
        let viewport = self.viewport
        let point = viewPoint(Position(page: hit.page, point: rect.origin))
        let inView = CGRect(origin: point, size: CGSize(width: rect.width * scale, height: rect.height * scale))
        guard !viewport.insetBy(dx: 0, dy: 20).contains(inView) else { return }
        let sideways = inView.minX < viewport.minX || inView.maxX > viewport.maxX
        let offset = viewportOffset
        scroll(origin: CGPoint(x: (sideways ? inView.midX - viewport.width / 2 : viewport.minX) - offset.x,
                               y: inView.midY - viewport.height / 3 - offset.y))
        onChange?()
    }

    private func redrawMarks() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, pageLayer) in pageLayers { layoutMarks(on: index, in: pageLayer) }
        CATransaction.commit()
    }

    private func layoutMarks(on index: Int, in pageLayer: PageLayer) {
        var marks: [(rect: CGRect, fill: CGColor, isOutline: Bool)] = []
        for hit in hits[index] ?? [] {
            let color = (hit.number == currentHit ? NSColor.systemOrange : .systemYellow).withAlphaComponent(0.45).cgColor
            marks += hit.rects.map { ($0, color, false) }
        }
        let selected = NSColor.systemBlue.withAlphaComponent(0.3).cgColor
        marks += (selection?.rects[index] ?? []).map { ($0, selected, false) }
        if let chosen = selectedHighlight, chosen.page == index {
            let outline = highlights(on: index).first { $0.id == chosen.id }?.rects ?? []
            marks += outline.map { ($0, NSColor.controlAccentColor.cgColor, true) }
        }

        let container = pageLayer.marks
        while (container.sublayers?.count ?? 0) > marks.count { container.sublayers?.last?.removeFromSuperlayer() }
        while (container.sublayers?.count ?? 0) < marks.count { container.addSublayer(CALayer()) }
        for (mark, markLayer) in zip(marks, container.sublayers ?? []) {
            markLayer.frame = mark.rect.applying(CGAffineTransform(scaleX: scale, y: scale))
            markLayer.backgroundColor = mark.isOutline ? nil : mark.fill
            markLayer.borderColor = mark.isOutline ? mark.fill : nil
            markLayer.borderWidth = mark.isOutline ? 1.5 : 0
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
        dragged = false
        pressedLink = link(at: Position(page: start.page, point: start.point))
        selectionStart = start
        if event.clickCount >= 2 {
            pressedLink = nil
            dragged = true
            requestSelection(to: start, by: event.clickCount == 2 ? .word : .line)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        pressedLink = nil
        dragged = true
        autoscroll(with: event)
        requestSelection(to: textPosition(of: event), by: .character)
    }

    override func mouseUp(with event: NSEvent) {
        if let link = pressedLink {
            follow(link.target)
        } else if !dragged {
            let place = textPosition(of: event)
            selectedHighlight = highlight(at: place).map { (place.page, $0) }
            redrawMarks()
        } else if highlightMode {
            // 마지막 드래그의 선택 결과가 아직 안 왔을 수 있다.
            if selectionBusy { highlightWhenSelected = true } else { highlightSelection() }
        }
        pressedLink = nil
    }

    // MARK: 형광펜

    /// 파일에 있던 것과 새로 칠한 것을 합친, 지금 보이는 형광펜
    func highlights(on page: Int) -> [(id: HighlightID, rects: [CGRect])] {
        (savedHighlights[page] ?? []).filter { !edits.removed.contains($0.id) }.map { (.saved($0.id), $0.rects) }
            + edits.added.filter { $0.page == page }.map { (.new($0.id), $0.rects) }
    }

    private func highlight(at place: TextPosition) -> HighlightID? {
        highlights(on: place.page).last { $0.rects.contains { $0.contains(place.point) } }?.id
    }

    /// 고른 글자가 있으면 칠하고, 없으면 형광펜 모드를 켜거나 끈다.
    @objc func highlight(_ sender: Any?) {
        guard file.canAnnotate else { return NSSound.beep() }
        if selection != nil { highlightSelection() } else { highlightMode.toggle() }
    }

    private func highlightSelection() {
        guard file.canAnnotate, let selection = selection else { return }
        var new = edits
        for (page, rects) in selection.rects.sorted(by: { $0.key < $1.key }) where !rects.isEmpty {
            new.added.append(NewHighlight(page: page, rects: rects, color: highlightColor))
        }
        clearSelection()
        onEdit?(new, "형광펜")
    }

    @objc func deleteHighlight(_ sender: Any?) {
        guard file.canAnnotate, let chosen = selectedHighlight else { return }
        var new = edits
        new.remove(chosen.id)
        onEdit?(new, "형광펜 지우기")
    }

    @objc private func recolorHighlight(_ sender: NSMenuItem) {
        guard file.canAnnotate, let chosen = selectedHighlight, let name = sender.representedObject as? String,
              let color = HighlightColor(rawValue: name),
              let rects = highlights(on: chosen.page).first(where: { $0.id == chosen.id })?.rects else { return }
        var new = edits
        new.remove(chosen.id)
        new.added.append(NewHighlight(page: chosen.page, rects: rects, color: color))
        onEdit?(new, "형광펜 색 바꾸기")
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(), place = textPosition(of: event)
        if let id = highlight(at: place), file.canAnnotate {
            clearSelection()
            selectedHighlight = (place.page, id)
            redrawMarks()
            for color in HighlightColor.allCases {
                let item = menu.addItem(withTitle: color.title, action: #selector(recolorHighlight(_:)), keyEquivalent: "")
                item.representedObject = color.rawValue
                item.image = color.swatch
                item.target = self
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "형광펜 지우기", action: #selector(deleteHighlight(_:)), keyEquivalent: "").target = self
        } else if selection != nil {
            menu.addItem(withTitle: "복사", action: #selector(copy(_:)), keyEquivalent: "").target = self
            menu.addItem(withTitle: "형광펜 칠하기", action: #selector(highlight(_:)), keyEquivalent: "").target = self
        }
        return menu.items.isEmpty ? nil : menu
    }

    private func clearSelection() {
        selectionID += 1
        nextSelection = nil
        selection = nil
        selectedHighlight = nil
        highlightWhenSelected = false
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
            } else if self.highlightWhenSelected {
                self.highlightWhenSelected = false
                self.highlightSelection()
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
        case #selector(goBack(_:)): return canGoBack
        case #selector(goForward(_:)): return canGoForward
        case #selector(zoomToFitWidth(_:)): item.state = fit == .width ? .on : .off; return true
        case #selector(zoomToFitPage(_:)): item.state = fit == .page ? .on : .off; return true
        case #selector(highlight(_:)): item.state = highlightMode ? .on : .off; return file.canAnnotate
        case #selector(deleteHighlight(_:)): return selectedHighlight != nil && file.canAnnotate
        default: return true
        }
    }
}

extension HighlightColor {
    var swatch: NSImage {
        NSImage(size: CGSize(width: 14, height: 14), flipped: false) { rect in
            self.color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}
