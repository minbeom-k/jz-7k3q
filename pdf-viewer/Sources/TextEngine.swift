import Foundation
import PDFKit

struct Target {
    enum Kind { case page(Int, CGPoint), url(URL) }
    let kind: Kind
}

struct Link { let rect: CGRect; let target: Target }
struct SearchHit { let page: Int; let rects: [CGRect] }
struct TextSelection { let rects: [Int: [CGRect]]; let string: String }
struct TextPosition { let page: Int; let point: CGPoint }

final class OutlineNode {
    let title: String
    let target: Target?
    let children: [OutlineNode]
    init(title: String, target: Target?, children: [OutlineNode]) {
        self.title = title
        self.target = target
        self.children = children
    }
}

/// 검색, 글자 선택, 링크, 목차. 모든 좌표는 화면 좌표(PageGeometry 참고)로 주고받는다.
final class TextEngine {
    enum Granularity { case character, word, line }

    private let queue = DispatchQueue(label: "text", qos: .userInitiated)
    private let source: RecyclingDocument
    private let pages: [PageGeometry]
    private var searchID = 0  // 메인 스레드에서만 바꾼다

    init(url: URL, password: String?, pages: [PageGeometry]) {
        source = RecyclingDocument(url: url, password: password, limit: 40)
        self.pages = pages
    }

    func dropCaches() {
        queue.async { autoreleasepool { if self.source.hasUnusedCaches { self.source.recycle() } } }
    }

    // MARK: 검색

    /// 쪽마다 `progress`를 부른다. 한 쪽씩 큐에 넣으므로 검색 중에도 글자 선택과 링크가 끼어들 수 있다.
    func search(_ query: String, progress: @escaping (_ hits: [SearchHit], _ finished: Bool) -> Void) {
        searchID += 1
        let words = query.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return progress([], true) }
        // 줄이 바뀐 곳에서도 여러 낱말을 찾는다.
        let pattern = words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return progress([], true)
        }
        searchPage(0, regex: regex, id: searchID, progress: progress)
    }

    func cancelSearch() { searchID += 1 }

    private func searchPage(_ index: Int, regex: NSRegularExpression, id: Int,
                            progress: @escaping ([SearchHit], Bool) -> Void) {
        queue.async {
            let hits = autoreleasepool { self.hits(on: index, regex: regex) }
            DispatchQueue.main.async {
                guard id == self.searchID else { return }
                let finished = index + 1 >= self.pages.count
                progress(hits, finished)
                if !finished { self.searchPage(index + 1, regex: regex, id: id, progress: progress) }
            }
        }
    }

    private func hits(on index: Int, regex: NSRegularExpression) -> [SearchHit] {
        guard let page = source.document(touching: [index])?.page(at: index), let string = page.string else { return [] }
        let all = NSRange(location: 0, length: (string as NSString).length)
        return regex.matches(in: string, range: all).compactMap { match in
            guard let selection = page.selection(for: match.range) else { return nil }
            let rects = lineRects(of: selection, on: page, index: index)
            return rects.isEmpty ? nil : SearchHit(page: index, rects: rects)
        }
    }

    // MARK: 선택

    func select(from start: TextPosition, to end: TextPosition, by granularity: Granularity,
                completion: @escaping (TextSelection?) -> Void) {
        queue.async {
            let result = autoreleasepool { self.selection(from: start, to: end, by: granularity) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func selection(from start: TextPosition, to end: TextPosition,
                           by granularity: Granularity) -> TextSelection? {
        let (first, last) = start.page <= end.page ? (start, end) : (end, start)
        guard let document = source.document(touching: [first.page, last.page]),
              let firstPage = document.page(at: first.page), let lastPage = document.page(at: last.page) else { return nil }
        let a = first.point.applying(pages[first.page].toPDF)
        let b = last.point.applying(pages[last.page].toPDF)
        let selection: PDFSelection?
        switch granularity {
        case .word: selection = firstPage.selectionForWord(at: a)
        case .line: selection = firstPage.selectionForLine(at: a)
        case .character:
            selection = first.page == last.page
                ? firstPage.selection(from: a, to: b)
                : document.selection(from: firstPage, at: a, to: lastPage, at: b)
        }
        guard let found = selection, let string = found.string, !string.isEmpty else { return nil }
        var rects: [Int: [CGRect]] = [:]
        for page in found.pages {
            let index = document.index(for: page)
            guard pages.indices.contains(index) else { continue }
            rects[index] = lineRects(of: found, on: page, index: index)
        }
        return TextSelection(rects: rects, string: string)
    }

    private func lineRects(of selection: PDFSelection, on page: PDFPage, index: Int) -> [CGRect] {
        selection.selectionsByLine().compactMap { line in
            guard line.pages.contains(page) else { return nil }
            let rect = line.bounds(for: page)
            return rect.isEmpty ? nil : rect.applying(pages[index].toDisplay)
        }
    }

    // MARK: 링크와 목차

    /// 한 쪽의 링크와, 파일에 저장된 형광펜
    func items(on index: Int, completion: @escaping ([Link], [SavedHighlight]) -> Void) {
        queue.async {
            let (links, highlights): ([Link], [SavedHighlight]) = autoreleasepool {
                guard let document = self.source.document(touching: [index]),
                      let page = document.page(at: index) else { return ([], []) }
                let annotations = page.annotations
                let toDisplay = self.pages[index].toDisplay
                let highlights = annotations.enumerated().filter { $0.element.type == "Highlight" }.map { order, annotation in
                    SavedHighlight(id: .init(page: index, index: order),
                                   rects: Self.boxes(of: annotation).map { $0.applying(toDisplay) })
                }
                let links: [Link] = annotations.compactMap { annotation in
                    guard annotation.type == "Link",
                          let target = self.target(destination: annotation.destination, action: annotation.action,
                                                   url: annotation.url, in: document) else { return nil }
                    return Link(rect: annotation.bounds.applying(toDisplay), target: target)
                }
                return (links, highlights)
            }
            DispatchQueue.main.async { completion(links, highlights) }
        }
    }

    private static func boxes(of annotation: PDFAnnotation) -> [CGRect] {
        let points = (annotation.quadrilateralPoints ?? []).map(\.pointValue)
        guard points.count >= 4 else { return [annotation.bounds] }
        return stride(from: 0, to: points.count - 3, by: 4).map { start in
            let corners = points[start..<start + 4]
            let x = corners.map(\.x), y = corners.map(\.y)
            return CGRect(x: x.min()! + annotation.bounds.minX, y: y.min()! + annotation.bounds.minY,
                          width: x.max()! - x.min()!, height: y.max()! - y.min()!)
        }
    }

    func outline(completion: @escaping ([OutlineNode]) -> Void) {
        queue.async {
            let nodes: [OutlineNode] = autoreleasepool {
                guard let document = self.source.document(touching: []), let root = document.outlineRoot else { return [] }
                return self.children(of: root, in: document, depth: 0)
            }
            DispatchQueue.main.async { completion(nodes) }
        }
    }

    private func children(of item: PDFOutline, in document: PDFDocument, depth: Int) -> [OutlineNode] {
        guard depth < 32 else { return [] }  // 잘못 만든 파일의 순환 목차를 막는다
        return (0..<item.numberOfChildren).compactMap { item.child(at: $0) }.map { child in
            OutlineNode(title: child.label ?? "",
                        target: target(destination: child.destination, action: child.action, url: nil, in: document),
                        children: children(of: child, in: document, depth: depth + 1))
        }
    }

    private func target(destination: PDFDestination?, action: PDFAction?, url: URL?,
                        in document: PDFDocument) -> Target? {
        if let destination = destination ?? (action as? PDFActionGoTo)?.destination, let page = destination.page {
            let index = document.index(for: page)
            guard pages.indices.contains(index) else { return nil }
            let unspecified = CGFloat(kPDFDestinationUnspecifiedValue)
            let topLeft = CGPoint.zero.applying(pages[index].toPDF)
            let x = destination.point.x >= unspecified ? topLeft.x : destination.point.x
            let y = destination.point.y >= unspecified ? topLeft.y : destination.point.y
            return Target(kind: .page(index, CGPoint(x: x, y: y).applying(pages[index].toDisplay)))
        }
        if let url = url ?? (action as? PDFActionURL)?.url,
           ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
            return Target(kind: .url(url))
        }
        return nil
    }
}
