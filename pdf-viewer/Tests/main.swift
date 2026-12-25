import AppKit
import PDFKit

// 실행: ./test.sh            전체 확인
//       ./test.sh bench 이름  한 방식만 돌려 메모리를 잰다 (slim, keep, pdfview)

setvbuf(stdout, nil, _IONBF, 0)
var failures = 0
func check(_ condition: Bool, _ name: String) {
    print(condition ? "ok   \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("slimpdf-tests-\(getpid())")
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

@discardableResult
func spin(_ seconds: Double = 20, until done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !done() {
        if Date() > end { return false }
        autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }
    return true
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

func text(_ string: String, at point: CGPoint, size: CGFloat = 12) {
    (string as NSString).draw(at: point, withAttributes: [.font: NSFont(name: "Helvetica", size: size)!])
}

func makePDF(_ name: String, box: CGRect = CGRect(x: 0, y: 0, width: 612, height: 792), pages: Int,
             draw: (Int, CGContext) -> Void) -> URL {
    let url = folder.appendingPathComponent(name)
    var box = box
    let context = CGContext(url as CFURL, mediaBox: &box, nil)!
    for index in 0..<pages {
        autoreleasepool {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            draw(index, context)
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
    }
    context.closePDF()
    return url
}

func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    let data = image.dataProvider!.data!, bytes = CFDataGetBytePtr(data)!
    let offset = y * image.bytesPerRow + x * 4
    return (Int(bytes[offset + 2]), Int(bytes[offset + 1]), Int(bytes[offset]))
}
func isRed(_ p: (Int, Int, Int)) -> Bool { p.0 > 180 && p.1 < 90 && p.2 < 90 }
func isWhite(_ p: (Int, Int, Int)) -> Bool { p.0 > 240 && p.1 > 240 && p.2 > 240 }

func render(_ file: PDFFile, page: Int, scale: CGFloat, pixels: CGRect, inverted: Bool = false) -> CGImage? {
    var image: CGImage?, done = false
    file.renderer.render(page: page, scale: scale, pixels: pixels, inverted: inverted) { image = $0; done = true }
    spin { done }
    return image
}

/// 쪽마다 1500x2000 그림 한 장과 글을 넣어, 스캔한 책과 비슷하게 만든다.
func makeHeavyPDF(pages: Int) -> URL {
    let space = CGColorSpaceCreateDeviceRGB()
    return makePDF("heavy.pdf", pages: pages) { index, context in
        let bitmap = CGContext(data: nil, width: 1500, height: 2000, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for band in 0..<40 {
            bitmap.setFillColor(CGColor(red: CGFloat((band * 7 + index) % 40) / 40, green: CGFloat(band) / 40, blue: 0.7, alpha: 1))
            bitmap.fill(CGRect(x: 0, y: band * 50, width: 1500, height: 50))
        }
        context.draw(bitmap.makeImage()!, in: CGRect(x: 56, y: 56, width: 500, height: 600))
        text("page \(index + 1) needle", at: CGPoint(x: 72, y: 720))
    }
}

NSApplication.shared.setActivationPolicy(.accessory)

func makeWindow(_ content: NSView) -> (NSWindow, NSScrollView) {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled, .resizable],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 900, height: 900))
    scroll.hasVerticalScroller = true
    scroll.documentView = content
    window.contentView = scroll
    window.orderFrontRegardless()
    return (window, scroll)
}

// MARK: 메모리 재기

if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "bench" {
    let mode = CommandLine.arguments[2], count = 200
    let url = makeHeavyPDF(pages: count)
    let start = footprintMB()
    var peak = start
    if mode == "pdfview" {
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 900, height: 900))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        let document = PDFDocument(url: url)!
        view.autoScales = true
        view.document = document
        for index in 0..<count {
            view.go(to: document.page(at: index)!)
            spin(0.1) { false }
            peak = max(peak, footprintMB())
        }
        print(String(format: "bench %@: start %.0f MB, peak %.0f MB, end %.0f MB", mode, start, peak, footprintMB()))
    } else if mode == "keep" {
        let file = try! PDFFile(url: url)
        let renderer = PageRenderer(url: url, password: nil, pages: file.pages, recycleLimit: .max)
        for index in 0..<count {
            var done = false
            renderer.render(page: index, scale: 2.8, pixels: CGRect(x: 0, y: 0, width: 1714, height: 2218), inverted: false) { _ in done = true }
            spin { done }
            peak = max(peak, footprintMB())
        }
        print(String(format: "bench %@: start %.0f MB, peak %.0f MB, end %.0f MB", mode, start, peak, footprintMB()))
    } else {
        let view = PageView(file: try! PDFFile(url: url))
        let (window, _) = makeWindow(view)
        var tiles = 0
        for index in 0..<count {
            view.goToPage(index)
            spin(0.1) { false }
            spin { view.isIdle }
            peak = max(peak, footprintMB())
            tiles = max(tiles, view.tileBytes)
        }
        print(String(format: "bench %@: start %.0f MB, peak %.0f MB, end %.0f MB, tiles at most %.0f MB, backing %.0fx",
                     mode, start, peak, footprintMB(), Double(tiles) / 1_048_576, window.backingScaleFactor))
    }
    try? FileManager.default.removeItem(at: folder)
    exit(0)
}

// MARK: 그리기

// 자르기 상자가 (50, 100)에서 시작하고 회전한 쪽에서도 빨간 사각형이 계산한 자리에 있어야 한다.
let mark = CGRect(x: 70, y: 420, width: 30, height: 20)
for rotation in [0, 90, 180, 270] {
    let plain = makePDF("plain.pdf", pages: 1) { _, context in
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(mark)
    }
    let document = PDFDocument(url: plain)!
    document.page(at: 0)!.setBounds(CGRect(x: 50, y: 100, width: 300, height: 400), for: .cropBox)
    document.page(at: 0)!.rotation = rotation
    let url = folder.appendingPathComponent("rotated\(rotation).pdf")
    document.write(to: url)

    let file = try! PDFFile(url: url), page = file.pages[0]
    let expected = rotation % 180 == 0 ? CGSize(width: 300, height: 400) : CGSize(width: 400, height: 300)
    check(page.size == expected, "rotation \(rotation): size \(page.size)")
    let where_ = mark.applying(page.toDisplay)
    let whole = render(file, page: 0, scale: 2, pixels: CGRect(x: 0, y: 0, width: page.size.width * 2, height: page.size.height * 2))!
    let x = Int(where_.midX * 2), y = Int(where_.midY * 2)
    check(isRed(pixel(whole, x, y)), "rotation \(rotation): mark at \(x),\(y)")
    check(isWhite(pixel(whole, x, y + Int(where_.height) + 6)), "rotation \(rotation): white below the mark")
    let tile = render(file, page: 0, scale: 2, pixels: CGRect(x: x - 5, y: y - 7, width: 40, height: 60))!
    check(isRed(pixel(tile, 5, 7)), "rotation \(rotation): tile offset")
}

// 색 뒤집기
do {
    let file = try! PDFFile(url: folder.appendingPathComponent("rotated0.pdf"))
    let image = render(file, page: 0, scale: 1, pixels: CGRect(x: 0, y: 0, width: 300, height: 400), inverted: true)!
    check(pixel(image, 150, 200) == (0, 0, 0), "inverted paper is black")
}

// MARK: 글자, 링크, 목차, 형광펜

let paper: URL = {
    let base = makePDF("paper-base.pdf", pages: 60) { index, _ in
        text("Theorem \(index + 1). The maximal", at: CGPoint(x: 72, y: 700))
        text("operator is bounded.", at: CGPoint(x: 72, y: 684))
        if index == 41 { text("Unique needle", at: CGPoint(x: 72, y: 300)) }
        text("가나다 추정", at: CGPoint(x: 72, y: 500))
    }
    let document = PDFDocument(url: base)!
    let first = document.page(at: 0)!
    let link = PDFAnnotation(bounds: CGRect(x: 72, y: 600, width: 80, height: 14), forType: .link, withProperties: nil)
    link.action = PDFActionGoTo(destination: PDFDestination(page: document.page(at: 41)!, at: CGPoint(x: 72, y: 312)))
    first.addAnnotation(link)
    let web = PDFAnnotation(bounds: CGRect(x: 72, y: 570, width: 80, height: 14), forType: .link, withProperties: nil)
    web.url = URL(string: "https://example.com/")
    first.addAnnotation(web)
    let local = PDFAnnotation(bounds: CGRect(x: 72, y: 540, width: 80, height: 14), forType: .link, withProperties: nil)
    local.url = URL(string: "file:///etc/hosts")
    first.addAnnotation(local)
    let highlight = PDFAnnotation(bounds: CGRect(x: 300, y: 600, width: 100, height: 40), forType: .square, withProperties: nil)
    highlight.color = .red
    highlight.interiorColor = .red
    first.addAnnotation(highlight)
    let root = PDFOutline(), chapter = PDFOutline()
    chapter.label = "1 Introduction"
    chapter.destination = PDFDestination(page: document.page(at: 5)!, at: CGPoint(x: 0, y: 792))
    root.insertChild(chapter, at: 0)
    document.outlineRoot = root
    let url = folder.appendingPathComponent("paper.pdf")
    document.write(to: url)
    return url
}()

do {
    let file = try! PDFFile(url: paper)
    let image = render(file, page: 0, scale: 1, pixels: CGRect(x: 0, y: 0, width: 612, height: 792))!
    check(isRed(pixel(image, 350, 792 - 620)), "annotations are drawn")

    func search(_ query: String) -> [SearchHit] {
        var hits: [SearchHit] = [], done = false
        file.text.search(query) { hits += $0; done = $1 }
        spin { done }
        return hits
    }
    let needle = search("unique NEEDLE")
    check(needle.count == 1 && needle[0].page == 41, "search finds one page (\(needle.map(\.page)))")
    if let rect = needle.first?.rects.first {
        check(abs(rect.minX - 72) < 4 && rect.minY > 792 - 320 && rect.maxY < 792 - 290, "search rect \(rect)")
    }
    let wrapped = search("maximal operator")
    check(wrapped.count == 60 && wrapped.allSatisfy { $0.rects.count == 2 }, "search crosses a line break (\(wrapped.count))")
    check(search("추정").count == 60, "Korean search")
    check(search("absent").isEmpty, "no false hits")

    var links: [Link]?
    file.text.links(on: 0) { links = $0 }
    spin { links != nil }
    let targets = (links ?? []).map(\.target.kind)
    check(targets.contains { if case .page(41, let p) = $0 { return abs(p.y - 480) < 2 }; return false }, "internal link")
    check(targets.contains { if case .url(let u) = $0 { return u.scheme == "https" }; return false }, "web link")
    check(targets.count == 2, "file: link is ignored (\(targets.count))")

    var outline: [OutlineNode]?
    file.text.outline { outline = $0 }
    spin { outline != nil }
    check(outline?.first?.title == "1 Introduction", "outline title")
    if case .page(5, _)? = outline?.first?.target?.kind { check(true, "outline target") } else { check(false, "outline target") }

    func select(_ a: TextPosition, _ b: TextPosition, _ granularity: TextEngine.Granularity) -> TextSelection? {
        var result: TextSelection?, done = false
        file.text.select(from: a, to: b, by: granularity) { result = $0; done = true }
        spin { done }
        return result
    }
    let onWord = TextPosition(page: 2, point: CGPoint(x: 80, y: 792 - 703))
    check(select(onWord, onWord, .word)?.string == "Theorem", "double click selects a word")
    let line = select(TextPosition(page: 2, point: CGPoint(x: 70, y: 792 - 703)),
                      TextPosition(page: 2, point: CGPoint(x: 400, y: 792 - 703)), .character)
    check(line?.string.contains("Theorem 3. The maximal") == true, "drag selects a line")
    let across = select(TextPosition(page: 3, point: CGPoint(x: 400, y: 792 - 688)),
                        TextPosition(page: 2, point: CGPoint(x: 70, y: 792 - 703)), .character)
    check(across?.rects.count == 2, "backward drag across pages (\(across?.rects.count ?? 0))")
}

// MARK: 화면

do {
    let view = PageView(file: try! PDFFile(url: paper))
    let (window, scroll) = makeWindow(view)
    check(spin { view.isIdle && view.tileBytes > 0 }, "first tiles arrive")
    check(view.fitsWidth && abs(view.scale - (scroll.contentView.bounds.width - 20) / 612) < 0.001, "fits width")

    // 위아래가 뒤집히지 않았는지 실제 레이어로 확인한다: 빨간 상자는 1쪽 위쪽에 있다.
    window.displayIfNeeded()
    CATransaction.flush()
    let width = Int(view.bounds.width), height = 1000
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    let pageLayers = view.layer!.sublayers!.sorted { $0.frame.minY < $1.frame.minY }
    check(pageLayers[0].frame.minY == 10, "first page starts at the top (\(pageLayers[0].frame))")
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    pageLayers[0].render(in: context)
    let shot = context.makeImage()!
    let x = Int(350 * view.scale), y = Int(CGFloat(792 - 620) * view.scale)
    print("     layer pixel at \(x),\(y): \(pixel(shot, x, y)), geometryFlipped \(view.layer!.isGeometryFlipped)")

    view.zoom(to: 3)
    check(spin { view.isIdle }, "zoom settles")
    let before = view.topPosition
    view.jump(to: 41, point: CGPoint(x: 72, y: 480))
    check(view.currentPage == 41, "jump to a page (\(view.currentPage))")
    view.goBack(nil)
    check(view.topPosition.page == before.page && abs(view.topPosition.point.y - before.point.y) < 1, "back returns")

    view.goToPage(30)
    let shorter = makePDF("shorter.pdf", pages: 10) { index, _ in text("New \(index)", at: CGPoint(x: 72, y: 700)) }
    view.replaceFile(with: try! PDFFile(url: shorter))
    check(spin { view.isIdle } && view.pageCount == 10 && view.currentPage == 9, "reload keeps a valid place (\(view.currentPage))")

    view.suspend()
    check(view.tileBytes == 0, "a hidden window holds no tiles")
    view.resume()
    check(spin { view.isIdle && view.tileBytes > 0 }, "tiles return")
    window.close()
}

// 메모리: 무거운 쪽 200장을 지나가도 조각과 전체 사용량이 늘지 않아야 한다.
do {
    let view = PageView(file: try! PDFFile(url: makeHeavyPDF(pages: 200)))
    let (window, scroll) = makeWindow(view)
    var early = 0.0, late = 0.0, tiles = 0
    for index in 0..<200 {
        view.goToPage(index)
        spin { view.isIdle }
        tiles = max(tiles, view.tileBytes)
        if (30..<60).contains(index) { early = max(early, footprintMB()) }
        if index >= 170 { late = max(late, footprintMB()) }
    }
    let backing = window.backingScaleFactor
    let screen = Double(scroll.contentView.bounds.width * scroll.contentView.bounds.height * backing * backing * 4)
    check(Double(tiles) < screen * 3 + 2 * 2048 * 1024 * 4 * 2, "tiles at most \(tiles / 1_048_576) MB")
    check(late < early * 1.25 + 20, String(format: "footprint stays flat: %.0f MB early, %.0f MB late", early, late))

    weak var weakView: PageView? = view
    window.contentView = nil
    window.close()
    check(weakView != nil, "view alive while used")
}

// 창을 닫으면 창, 화면, 문서가 모두 사라져야 한다.
do {
    weak var controllerReference: ViewerWindowController?
    weak var fileReference: PDFFile?
    autoreleasepool {
        let document = PDFFileDocument()
        try! document.read(from: paper, ofType: "com.adobe.pdf")
        document.fileURL = paper
        document.makeWindowControllers()
        let controller = document.windowControllers[0] as! ViewerWindowController
        controllerReference = controller
        fileReference = controller.pageView.file
        controller.showWindow(nil)
        spin { controller.pageView.isIdle }
        controller.toggleOutline(nil)
        controller.showFind(nil)
        spin(0.5) { false }
        controller.closeFind(nil)
        document.close()
    }
    spin(12) { controllerReference == nil && fileReference == nil }
    check(controllerReference == nil, "closing frees the window controller")
    check(fileReference == nil, "closing frees the file")
}

try? FileManager.default.removeItem(at: folder)
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
