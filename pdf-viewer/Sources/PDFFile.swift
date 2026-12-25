import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import PDFKit

/// 화면 좌표 = 왼쪽 위가 원점이고 /Rotate를 적용한, 배율 1의 쪽 좌표.
struct PageGeometry {
    let size: CGSize
    /// PDF 쪽 좌표 -> 화면 좌표
    let toDisplay: CGAffineTransform

    init(box: CGRect, rotation: Int) {
        switch ((rotation % 360) + 360) % 360 {
        case 90:
            size = CGSize(width: box.height, height: box.width)
            toDisplay = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: -box.minY, ty: -box.minX)
        case 180:
            size = box.size
            toDisplay = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: box.maxX, ty: -box.minY)
        case 270:
            size = CGSize(width: box.height, height: box.width)
            toDisplay = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: box.maxY, ty: box.maxX)
        default:
            size = box.size
            toDisplay = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -box.minX, ty: box.maxY)
        }
    }

    var toPDF: CGAffineTransform { toDisplay.inverted() }
}

/// PDFKit과 CoreGraphics는 한 번 연 쪽의 글꼴, 그림, 글자 배치를 문서가 살아 있는 동안 쥐고 있다.
/// 서로 다른 쪽을 `limit`개 읽을 때마다 문서를 새로 열어 그 캐시를 통째로 버린다.
/// 한 직렬 큐에서만 쓴다.
final class RecyclingDocument {
    private let url: URL
    private let password: String?
    private let limit: Int
    private var document: PDFDocument?
    private var touched = Set<Int>()
    /// 새로 연 문서마다 한 번 부른다.
    var prepare: ((PDFDocument) -> Void)?

    init(url: URL, password: String?, limit: Int) {
        self.url = url
        self.password = password
        self.limit = limit
    }

    func document(touching pages: [Int]) -> PDFDocument? {
        if document == nil || (touched.count >= limit && !touched.isSuperset(of: pages)) { recycle() }
        touched.formUnion(pages)
        return document
    }

    /// 파일이 지워졌거나 아직 쓰는 중이면 새로 열 수 없으므로 전에 연 문서를 계속 쓴다.
    func recycle() {
        touched.removeAll()
        guard let fresh = PDFDocument(url: url) else { return }
        if fresh.isLocked { _ = fresh.unlock(withPassword: password ?? "") }
        guard !fresh.isLocked, fresh.pageCount > 0 else { return }
        if let old = document, old.pageCount != fresh.pageCount { return }
        prepare?(fresh)
        document = fresh
    }

    var hasUnusedCaches: Bool { !touched.isEmpty }
}

/// 열린 PDF 하나. 그리는 큐와 글자를 읽는 큐가 서로 다른 문서 객체를 쓴다.
final class PDFFile {
    enum OpenError: Error { case unreadable, needsPassword }

    let url: URL
    let password: String?
    let pages: [PageGeometry]
    /// PDFKit이 다시 쓰면 암호가 풀릴 수 있으므로, 암호를 건 파일에는 형광펜을 칠하지 않는다.
    let canAnnotate: Bool
    let canPrint: Bool
    let renderer: PageRenderer
    let text: TextEngine

    init(url: URL, password: String? = nil) throws {
        guard let document = CGPDFDocument(url as CFURL) else { throw OpenError.unreadable }
        if !document.isUnlocked {
            guard let password = password, document.unlockWithPassword(password) else { throw OpenError.needsPassword }
        }
        guard document.numberOfPages > 0 else { throw OpenError.unreadable }
        pages = (1...document.numberOfPages).map { number in
            autoreleasepool {
                guard let page = document.page(at: number) else {
                    return PageGeometry(box: CGRect(x: 0, y: 0, width: 612, height: 792), rotation: 0)
                }
                var box = page.getBoxRect(.cropBox)
                if box.isEmpty { box = page.getBoxRect(.mediaBox) }
                if box.isEmpty { box = CGRect(x: 0, y: 0, width: 612, height: 792) }
                return PageGeometry(box: box, rotation: Int(page.rotationAngle))
            }
        }
        canAnnotate = !document.isEncrypted
        canPrint = document.allowsPrinting
        self.url = url
        self.password = password
        renderer = PageRenderer(url: url, password: password, pages: pages)
        text = TextEngine(url: url, password: password, pages: pages)
    }

    /// 저장과 인쇄에 쓰는 문서. 저장하지 않은 형광펜까지 넣는다.
    func makeDocument(with edits: Edits) -> PDFDocument? {
        guard let document = PDFDocument(url: url) else { return nil }
        if document.isLocked { _ = document.unlock(withPassword: password ?? "") }
        guard !document.isLocked, document.pageCount > 0 else { return nil }
        edits.apply(to: document, pages: pages)
        return document
    }
}

final class PageRenderer {
    private let queue = DispatchQueue(label: "render", qos: .userInitiated)
    private let source: RecyclingDocument
    private let pages: [PageGeometry]
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    init(url: URL, password: String?, pages: [PageGeometry], recycleLimit: Int = 24) {
        source = RecyclingDocument(url: url, password: password, limit: recycleLimit)
        self.pages = pages
    }

    /// `pixels`는 쪽 전체를 `scale`배로 그렸을 때의 픽셀 영역이고 왼쪽 위가 원점이다.
    func render(page: Int, scale: CGFloat, pixels: CGRect, inverted: Bool,
                completion: @escaping (CGImage?) -> Void) {
        queue.async {
            let image: CGImage? = autoreleasepool {
                guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                              bitsPerComponent: 8, bytesPerRow: 0, space: Self.colorSpace,
                                              bitmapInfo: Self.bitmapInfo),
                      self.draw(page: page, scale: scale, pixels: pixels, inverted: inverted, in: context) else { return nil }
                return context.makeImage()
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    /// 화면 조각용. CGImage를 레이어에 넣으면 Core Animation이 사본을 따로 쥐고 있으므로,
    /// 화면이 그대로 쓰는 메모리에 바로 그린다.
    func renderSurface(page: Int, scale: CGFloat, pixels: CGRect, inverted: Bool,
                       completion: @escaping (IOSurface?) -> Void) {
        queue.async {
            let surface: IOSurface? = autoreleasepool {
                guard let surface = IOSurface(properties: [.width: Int(pixels.width), .height: Int(pixels.height),
                                                           .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA])
                else { return nil }
                if let space = Self.colorSpace.copyPropertyList() {
                    IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space)
                }
                surface.lock(options: [], seed: nil)
                defer { surface.unlock(options: [], seed: nil) }
                let context = CGContext(data: surface.baseAddress, width: surface.width, height: surface.height,
                                        bitsPerComponent: 8, bytesPerRow: surface.bytesPerRow, space: Self.colorSpace,
                                        bitmapInfo: Self.bitmapInfo)
                guard let context = context,
                      self.draw(page: page, scale: scale, pixels: pixels, inverted: inverted, in: context) else { return nil }
                return surface
            }
            DispatchQueue.main.async { completion(surface) }
        }
    }

    func setEdits(_ edits: Edits) {
        queue.async {
            autoreleasepool {
                self.source.prepare = { [pages = self.pages] in edits.apply(to: $0, pages: pages) }
                self.source.recycle()
            }
        }
    }

    func dropCaches() {
        queue.async { autoreleasepool { if self.source.hasUnusedCaches { self.source.recycle() } } }
    }

    private func draw(page index: Int, scale: CGFloat, pixels: CGRect, inverted: Bool,
                      in context: CGContext) -> Bool {
        guard let page = source.document(touching: [index])?.page(at: index) else { return false }
        let whole = CGRect(origin: .zero, size: pixels.size)
        let size = pages[index].size
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(whole)
        context.interpolationQuality = .high

        context.saveGState()
        // PDFPage.draw는 회전과 자르기를 적용하고 왼쪽 아래를 원점으로 그린다.
        context.translateBy(x: -pixels.minX, y: pixels.maxY - size.height * scale)
        context.scaleBy(x: scale, y: scale)
        context.clip(to: CGRect(origin: .zero, size: size))
        page.draw(with: .cropBox, to: context)
        context.restoreGState()

        if inverted {
            context.setBlendMode(.difference)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(whole)
        }
        return true
    }
}
