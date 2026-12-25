import AppKit
import PDFKit

@objc(PDFFileDocument)
final class PDFFileDocument: NSDocument {
    private(set) var file: PDFFile!
    private(set) var edits = Edits()

    override class var autosavesInPlace: Bool { false }
    private var controller: ViewerWindowController? { windowControllers.first as? ViewerWindowController }

    // MARK: 읽기

    override func read(from url: URL, ofType typeName: String) throws {
        do {
            file = try PDFFile(url: url)
        } catch PDFFile.OpenError.needsPassword {
            file = try askPassword(for: url)
        } catch {
            throw Self.error("‘\(url.lastPathComponent)’ 파일을 PDF로 읽을 수 없습니다.", code: NSFileReadCorruptFileError)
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

    override func makeWindowControllers() {
        let controller = ViewerWindowController(file: file)
        controller.pageView.onEdit = { [weak self] in self?.setEdits($0, action: $1) }
        addWindowController(controller)
    }

    /// 디스크의 파일을 다시 읽는다. 저장하지 않은 형광펜은 버린다.
    func reload(from url: URL) {
        guard let newFile = try? PDFFile(url: url, password: file.password) else { return }
        file = newFile
        edits = Edits()
        undoManager?.removeAllActions()
        updateChangeCount(.changeCleared)
        fileModificationDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        controller?.replaceFile(with: newFile)
    }

    // MARK: 형광펜

    func setEdits(_ newEdits: Edits, action: String) {
        let old = edits
        undoManager?.registerUndo(withTarget: self) { $0.setEdits(old, action: action) }
        undoManager?.setActionName(action)
        edits = newEdits
        controller?.show(newEdits)
    }

    // MARK: 저장

    /// NSDocument가 임시 파일에 먼저 쓰게 한 뒤 원본과 바꾼다. 여기서 실패하면 원본은 그대로다.
    override func write(to url: URL, ofType typeName: String) throws {
        if edits.isEmpty { return try FileManager.default.copyItem(at: file.url, to: url) }
        guard file.canAnnotate, let document = file.makeDocument(with: edits), document.write(to: url),
              let written = CGPDFDocument(url as CFURL), written.numberOfPages == file.pages.count else {
            throw Self.error("형광펜을 저장하지 못했습니다. 원본은 바뀌지 않았습니다.", code: NSFileWriteUnknownError)
        }
    }

    override func save(to url: URL, ofType typeName: String, for operation: NSDocument.SaveOperationType,
                       completionHandler: @escaping (Error?) -> Void) {
        super.save(to: url, ofType: typeName, for: operation) { [weak self] error in
            if error == nil, operation == .saveOperation || operation == .saveAsOperation { self?.reload(from: url) }
            completionHandler(error)
        }
    }

    // MARK: 인쇄

    override func printOperation(withSettings settings: [NSPrintInfo.AttributeKey: Any]) throws -> NSPrintOperation {
        let info = printInfo.copy() as! NSPrintInfo
        info.dictionary().addEntries(from: Dictionary(uniqueKeysWithValues: settings.map { ($0.key.rawValue, $0.value) }))
        guard file.canPrint, let document = file.makeDocument(with: edits),
              let operation = document.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: true) else {
            throw Self.error("이 파일은 인쇄할 수 없습니다.", code: NSFeatureUnsupportedError)
        }
        operation.jobTitle = displayName
        operation.printPanel.options.formUnion([.showsCopies, .showsPageRange, .showsPaperSize, .showsOrientation,
                                                .showsScaling, .showsPreview])
        return operation
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(printDocument(_:)): return file.canPrint
        case #selector(save(_:)): return isDocumentEdited
        default: return super.validateUserInterfaceItem(item)
        }
    }

    private static func error(_ message: String, code: Int) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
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

/// 파일마다 마지막으로 보던 자리와 보기 방식. 최근 300개만 남긴다.
struct ViewState {
    var position: PageView.Position
    var layout: PageLayout
    var fit: Fit
    var scale: CGFloat

    private static let key = "views"

    static func load(_ url: URL) -> ViewState? {
        guard let entry = (UserDefaults.standard.dictionary(forKey: key)?[url.path]) as? [String: Double],
              let page = entry["page"], let x = entry["x"], let y = entry["y"], let scale = entry["scale"] else { return nil }
        return ViewState(position: .init(page: Int(page), point: CGPoint(x: x, y: y)),
                         layout: PageLayout(twoUp: entry["twoUp"] == 1, cover: entry["cover"] == 1,
                                            continuous: entry["continuous"] != 0),
                         fit: Fit(rawValue: Int(entry["fit"] ?? 1)) ?? .width, scale: CGFloat(scale))
    }

    func save(_ url: URL) {
        var all = (UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [String: Double]]) ?? [:]
        all[url.path] = ["page": Double(position.page), "x": Double(position.point.x), "y": Double(position.point.y),
                         "twoUp": layout.twoUp ? 1 : 0, "cover": layout.cover ? 1 : 0,
                         "continuous": layout.continuous ? 1 : 0, "fit": Double(fit.rawValue), "scale": Double(scale),
                         "time": Date().timeIntervalSince1970]
        if all.count > 300, let oldest = all.min(by: { ($0.value["time"] ?? 0) < ($1.value["time"] ?? 0) }) {
            all[oldest.key] = nil
        }
        UserDefaults.standard.set(all, forKey: Self.key)
    }
}
