import AppKit
import PDFKit

enum HighlightColor: String, CaseIterable {
    case yellow, green, blue, pink, purple

    var title: String {
        switch self {
        case .yellow: return "노랑"
        case .green: return "초록"
        case .blue: return "파랑"
        case .pink: return "분홍"
        case .purple: return "보라"
        }
    }

    var color: NSColor {
        switch self {
        case .yellow: return NSColor(srgbRed: 1, green: 0.88, blue: 0.30, alpha: 1)
        case .green: return NSColor(srgbRed: 0.65, green: 0.91, blue: 0.48, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.58, green: 0.82, blue: 1, alpha: 1)
        case .pink: return NSColor(srgbRed: 1, green: 0.66, blue: 0.76, alpha: 1)
        case .purple: return NSColor(srgbRed: 0.82, green: 0.72, blue: 1, alpha: 1)
        }
    }
}

/// 새로 칠해서 아직 저장하지 않은 형광펜. 좌표는 화면 좌표(PageGeometry 참고).
struct NewHighlight: Equatable {
    let id = UUID()
    let page: Int
    let rects: [CGRect]
    let color: HighlightColor

    func annotation(on geometry: PageGeometry) -> PDFAnnotation {
        let boxes = rects.map { $0.applying(geometry.toPDF) }
        let bounds = boxes.dropFirst().reduce(boxes[0]) { $0.union($1) }
        let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
        annotation.color = color.color
        annotation.quadrilateralPoints = boxes.flatMap { box in
            [CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.maxY),
             CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY)]
                .map { NSValue(point: CGPoint(x: $0.x - bounds.minX, y: $0.y - bounds.minY)) }
        }
        return annotation
    }
}

/// 파일에 이미 들어 있는 형광펜. `index`는 그 쪽 주석 목록에서의 순서다.
struct SavedHighlight: Hashable {
    struct ID: Hashable { let page: Int, index: Int }
    let id: ID
    let rects: [CGRect]

    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum HighlightID: Equatable { case saved(SavedHighlight.ID), new(UUID) }

/// 저장하지 않은 변경 전부. 값이므로 되돌리기는 예전 값으로 바꾸기만 하면 된다.
struct Edits: Equatable {
    var added: [NewHighlight] = []
    var removed: Set<SavedHighlight.ID> = []

    var isEmpty: Bool { added.isEmpty && removed.isEmpty }

    mutating func remove(_ id: HighlightID) {
        switch id {
        case .saved(let saved): removed.insert(saved)
        case .new(let new): added.removeAll { $0.id == new }
        }
    }

    func pagesChanged(from old: Edits) -> Set<Int> {
        var pages = Set(removed.symmetricDifference(old.removed).map(\.page))
        for highlight in added where !old.added.contains(highlight) { pages.insert(highlight.page) }
        for highlight in old.added where !added.contains(highlight) { pages.insert(highlight.page) }
        return pages
    }

    /// 디스크에서 막 연 문서에만 쓴다. `removed`의 순서가 디스크의 주석 순서이기 때문이다.
    func apply(to document: PDFDocument, pages: [PageGeometry]) {
        for (index, ids) in Dictionary(grouping: removed, by: \.page) {
            guard let page = document.page(at: index) else { continue }
            let annotations = page.annotations
            for id in ids where annotations.indices.contains(id.index) && annotations[id.index].type == "Highlight" {
                if let popup = annotations[id.index].popup { page.removeAnnotation(popup) }
                page.removeAnnotation(annotations[id.index])
            }
        }
        for highlight in added where pages.indices.contains(highlight.page) {
            document.page(at: highlight.page)?.addAnnotation(highlight.annotation(on: pages[highlight.page]))
        }
    }
}
