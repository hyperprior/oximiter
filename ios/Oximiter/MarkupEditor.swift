import PDFKit
import SwiftUI
import UIKit

private enum MarkupTool: String, CaseIterable, Sendable {
    case redact = "Redact", pen = "Pen", line = "Line", box = "Box"
}

// Unit positions in the displayed crop, after rotation, with y increasing down.
private struct Mark: Sendable {
    let page: Int
    let tool: MarkupTool
    let start: CGPoint
    var end: CGPoint
    var trail: [CGPoint] = []

    mutating func extend(to point: CGPoint) {
        guard point != end else { return }
        end = point
        if tool == .pen { trail.append(point) }
    }

    var complete: Bool {
        switch tool {
        case .pen: true
        case .line: start != end
        case .box, .redact: start.x != end.x && start.y != end.y
        }
    }

    func pixelRect(_ pixels: CGSize) -> CGRect {
        CGRect(x: start.x * pixels.width, y: start.y * pixels.height,
               width: (end.x - start.x) * pixels.width, height: (end.y - start.y) * pixels.height).standardized
    }

    // Use the same pixel grid for review and output. A new stroke can never
    // cross over an existing blackout, regardless of the order of gestures.
    static func paint(_ marks: [Mark], draft: Mark? = nil, in context: CGContext, pixels: CGSize) {
        func point(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * pixels.width, y: p.y * pixels.height) }
        let width = 0.004 * pixels.width
        func draw(_ mark: Mark) {
            let a = point(mark.start), b = point(mark.end)
            switch mark.tool {
            case .pen where mark.trail.isEmpty:
                context.fillEllipse(in: CGRect(x: a.x - width / 2, y: a.y - width / 2, width: width, height: width))
            case .pen, .line:
                context.move(to: a)
                if mark.tool == .line { context.addLine(to: b) }
                else { for p in mark.trail { context.addLine(to: point(p)) } }
                context.strokePath()
            case .box, .redact:
                let rect = mark.pixelRect(pixels)
                if mark.tool == .box { context.stroke(rect) }
                else if mark.complete { context.fill(rect.integral) }
            }
        }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(width)
        context.setStrokeColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        for mark in marks where mark.tool != .redact { draw(mark) }
        if let draft, draft.tool != .redact { draw(draft) }
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        for mark in marks where mark.tool == .redact { draw(mark) }
        if let draft, draft.tool == .redact { draw(draft) }
    }
}

private enum CopyText: String, CaseIterable, Sendable {
    case ocr = "OCR", original = "Original text", imageOnly = "Image only"

    var notice: String {
        switch self {
        case .ocr: "On-device OCR may misread visible text."
        case .original: "Trusted PDFs only. Words touching blackouts are omitted, but hidden or misplaced text can survive. Scans need OCR."
        case .imageOnly: "The copy contains images only."
        }
    }
}

private actor MarkupPDF {
    let store: ReadingStore
    let count: Int

    init(store: ReadingStore, count: Int) {
        self.store = store
        self.count = count
    }

    private func open(_ url: URL) throws -> CGPDFDocument {
        guard let pdf = CGPDFDocument(url as CFURL), pdf.isUnlocked, pdf.numberOfPages == count else {
            throw ReadingError("The PDF changed or is unavailable. Reopen it before editing.")
        }
        guard pdf.allowsCopying else { throw ReadingError("This PDF doesn’t allow copying its contents.") }
        return pdf
    }

    private func raster(_ pdf: CGPDFDocument, page number: Int, marks: [Mark]) throws -> (CGImage, CGRect, CGContext) {
        let failure = ReadingError("Couldn’t render page \(number).")
        guard let page = pdf.page(at: number) else { throw failure }
        let crop = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        guard !crop.isEmpty, crop.width.isFinite, crop.height.isFinite, page.rotationAngle % 90 == 0 else {
            throw failure
        }
        let size = page.rotationAngle % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        // Bound peak memory even for posters; keep the displayed page size in the PDF.
        let scale = min(3, 3072 / max(size.width, size.height))
        let pixels = CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
        guard let bitmap = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw failure }
        let frame = CGRect(origin: .zero, size: pixels)
        bitmap.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        bitmap.fill(frame)
        bitmap.saveGState()
        bitmap.concatenate(page.getDrawingTransform(.cropBox, rect: frame, rotate: 0, preserveAspectRatio: false))
        bitmap.drawPDFPage(page)
        bitmap.restoreGState()
        if !marks.isEmpty {
            bitmap.translateBy(x: 0, y: pixels.height)
            bitmap.scaleBy(x: 1, y: -1)
            Mark.paint(marks, in: bitmap, pixels: pixels)
        }
        guard let image = bitmap.makeImage() else { throw failure }
        return (image, CGRect(origin: .zero, size: size), bitmap)
    }

    func preview(_ page: Int) throws -> CGImage {
        try Task.checkCancellation()
        return try store.file.read { url in
            try raster(open(url), page: page, marks: []).0
        }
    }

    private func write(_ marks: [Mark], textLayer: CopyText, to url: URL) throws {
        let edits = Dictionary(grouping: marks, by: \.page)
        try store.file.read { source in
            guard try ReadingStore.identify(source) == store.id else {
                throw ReadingError("The original PDF changed. Reopen it before editing.")
            }
            let pdf = try open(source)
            let original = textLayer == .original ? PDFDocument(url: source) : nil
            if textLayer == .original && original?.pageCount != count {
                throw ReadingError("Couldn’t open the original text layer. Try OCR or image only.")
            }
            guard let output = CGContext(url as CFURL, mediaBox: nil, nil) else {
                throw ReadingError("Couldn’t create the PDF copy.")
            }
            defer { output.closePDF() }
            for number in 1...count {
                try autoreleasepool {
                    let pageMarks = edits[number] ?? []
                    let (image, bounds, bitmap) = try raster(pdf, page: number, marks: pageMarks)
                    var box = bounds
                    let data = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                    output.beginPDFPage([kCGPDFContextMediaBox as String: data] as CFDictionary)
                    defer { output.endPDFPage() }
                    output.draw(image, in: bounds)
                    if textLayer != .imageOnly {
                        let pixels = CGSize(width: image.width, height: image.height)
                        let masks = pageMarks.compactMap { $0.tool == .redact ? $0.pixelRect(pixels).integral : nil }
                        let written = masks.withUnsafeBufferPointer { buffer in
                            if let original {
                                return ox_write_original_text(output, bitmap, bounds, buffer.baseAddress, buffer.count,
                                                              original, UInt32(number))
                            }
                            return ox_write_recognized_text(output, image, bounds, buffer.baseAddress, buffer.count)
                        }
                        guard written else {
                            throw ReadingError("Couldn’t add text on page \(number). Try a different text mode.")
                        }
                    }
                }
            }
        }
    }

    func save(_ marks: [Mark], textLayer: CopyText) throws -> URL {
        let manager = FileManager.default
        let original = store.file.url
        let parent = store.folder?.containsBook(original) == true ? original.deletingLastPathComponent() : URL.documentsDirectory
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: parent, create: true)
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appending(path: "copy.pdf")
        try write(marks, textLayer: textLayer, to: temporary)
        guard let check = CGPDFDocument(temporary as CFURL), check.isUnlocked, check.numberOfPages == count,
              (1...count).allSatisfy({ check.page(at: $0) != nil }),
              try ReadingStore.identify(temporary) != store.id else {
            throw ReadingError("Couldn’t verify the new PDF.")
        }

        let stem = original.deletingPathExtension().lastPathComponent
        let label = marks.contains { $0.tool == .redact } ? "redacted" : "annotated"
        var destination = parent.appending(component: "\(stem) (\(label)).pdf")
        var number = 2
        while manager.fileExists(atPath: destination.path) {
            destination = parent.appending(component: "\(stem) (\(label) \(number)).pdf")
            number += 1
        }
        var error: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: [], error: &error) { output in
            result = Result {
                try manager.moveItem(at: temporary, to: output)
                return output
            }
        }
        guard let result else { throw error ?? CocoaError(.fileWriteUnknown) as NSError }
        return try result.get()
    }
}

private struct MarkupCanvas: UIViewRepresentable {
    let image: CGImage
    let page: Int
    let marks: [Mark]
    let tool: MarkupTool?
    let commit: (Mark) -> Void

    final class Surface: UIView {
        var editor: MarkupCanvas? {
            didSet {
                if editor?.tool != oldValue?.tool { draft = nil }
                setNeedsDisplay()
            }
        }
        private var draft: Mark?

        override func draw(_ rect: CGRect) {
            guard let editor, let context = UIGraphicsGetCurrentContext() else { return }
            let pixels = CGSize(width: editor.image.width, height: editor.image.height)
            context.scaleBy(x: bounds.width / pixels.width, y: bounds.height / pixels.height)
            Mark.paint(editor.marks, draft: draft, in: context, pixels: pixels)
        }

        private func point(_ touch: UITouch) -> CGPoint {
            let p = touch.location(in: self)
            return CGPoint(x: min(1, max(0, p.x / bounds.width)), y: min(1, max(0, p.y / bounds.height)))
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let editor, let tool = editor.tool, let touch = touches.first else { return }
            let start = point(touch)
            draft = Mark(page: editor.page, tool: tool, start: start, end: start)
            setNeedsDisplay()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first else { return }
            draft?.extend(to: point(touch))
            setNeedsDisplay()
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let touch = touches.first { draft?.extend(to: point(touch)) }
            if let draft, draft.complete { editor?.commit(draft) }
            draft = nil
            setNeedsDisplay()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            draft = nil
            setNeedsDisplay()
        }
    }

    final class ZoomPage: UIScrollView, UIScrollViewDelegate {
        let artwork = UIImageView()
        let surface = Surface()
        private var viewport = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !bounds.isEmpty, !artwork.bounds.isEmpty else { return }
            if viewport != bounds.size {
                viewport = bounds.size
                let fit = min(viewport.width / artwork.bounds.width, viewport.height / artwork.bounds.height)
                maximumZoomScale = fit * 8
                minimumZoomScale = fit
                zoomScale = fit
            }
            artwork.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                     y: max(bounds.height, contentSize.height) / 2)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { artwork }
    }

    func makeUIView(context: Context) -> ZoomPage {
        let scroll = ZoomPage()
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delaysContentTouches = false
        scroll.delegate = scroll
        scroll.artwork.image = UIImage(cgImage: image, scale: context.environment.displayScale, orientation: .up)
        scroll.artwork.sizeToFit()
        scroll.artwork.isUserInteractionEnabled = true
        scroll.surface.frame = scroll.artwork.bounds
        scroll.surface.backgroundColor = .clear
        scroll.artwork.addSubview(scroll.surface)
        scroll.addSubview(scroll.artwork)
        scroll.contentSize = scroll.artwork.bounds.size
        return scroll
    }

    func updateUIView(_ scroll: ZoomPage, context: Context) {
        scroll.panGestureRecognizer.minimumNumberOfTouches = tool == nil ? 1 : 2
        scroll.surface.editor = self
    }
}

struct MarkupEditor: View {
    private let pdf: MarkupPDF
    private let count: Int
    private let saved: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var page: Int
    @State private var preview: (number: Int, image: CGImage)?
    @State private var marks: [Mark] = []
    @State private var tool = MarkupTool.redact
    @State private var jumping = false
    @State private var destination = ""
    @State private var reviewing = false
    @State private var textLayer = CopyText.ocr
    @State private var discarding = false
    @State private var saving = false
    @State private var loadError: String?
    @State private var saveError: String?

    init(book: Book, saved: @escaping (URL) -> Void) {
        count = book.document.pageCount
        pdf = MarkupPDF(store: book.store, count: count)
        _page = State(initialValue: book.page)
        self.saved = saved
    }

    var body: some View {
        NavigationStack {
            VStack {
                if reviewing {
                    Picker("Copy text", selection: $textLayer) {
                        ForEach(CopyText.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).padding(.horizontal)
                    Text("Check every blackout. The copy removes covered pixels, links and prior annotations. The original stays unchanged. " + textLayer.notice)
                        .font(.footnote).padding(.horizontal)
                } else {
                    Picker("Tool", selection: $tool) {
                        ForEach(MarkupTool.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).padding(.horizontal)
                    Text("Drag to \(tool == .redact ? "black out a rectangle" : "draw"). Pinch to zoom, pan with two fingers.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ZStack {
                    Color(uiColor: .secondarySystemBackground)
                    if let preview, preview.number == page {
                        MarkupCanvas(image: preview.image, page: page, marks: marks.filter { $0.page == page },
                                     tool: reviewing ? nil : tool) { marks.append($0) }.id(page)
                    } else if let loadError {
                        ContentUnavailableView("Couldn’t load page", systemImage: "doc", description: Text(loadError))
                    } else {
                        ProgressView()
                    }
                }
                HStack {
                    Button("Previous Page", systemImage: "chevron.left") { page -= 1 }.disabled(page == 1)
                    Spacer()
                    Button("\(page) / \(count)") { destination = ""; jumping = true }
                        .labelStyle(.titleOnly).monospacedDigit().accessibilityLabel("Go to page. Page \(page) of \(count)")
                    Spacer()
                    Button("Next Page", systemImage: "chevron.right") { page += 1 }.disabled(page == count)
                }.labelStyle(.iconOnly).padding(.horizontal).frame(minHeight: 44)
            }
            .navigationTitle(reviewing ? "Review Copy" : "Markup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(reviewing ? "Edit" : "Cancel") {
                        if reviewing { reviewing = false }
                        else if marks.isEmpty { dismiss() }
                        else { discarding = true }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if reviewing {
                        Menu("Edited Pages", systemImage: "list.bullet") {
                            ForEach(Set(marks.map(\.page)).sorted(), id: \.self) { number in
                                Button("Page \(number)") { page = number }
                            }
                        }
                        Button("Save Copy", action: save).disabled(preview?.number != page)
                    } else {
                        Button("Undo", systemImage: "arrow.uturn.backward") {
                            if let removed = marks.popLast() { page = removed.page }
                        }.keyboardShortcut("z", modifiers: .command).disabled(marks.isEmpty)
                        Button("Review") {
                            if !marks.contains(where: { $0.page == page }), let first = marks.first { page = first.page }
                            reviewing = true
                        }.disabled(marks.isEmpty)
                    }
                }
            }
            .task(id: page) { [page] in
                loadError = nil
                preview = nil
                do {
                    let image = try await pdf.preview(page)
                    if !Task.isCancelled { preview = (page, image) }
                } catch {
                    if !Task.isCancelled { loadError = error.localizedDescription }
                }
            }
            .alert("Go to Page", isPresented: $jumping) {
                TextField("1–\(count)", text: $destination).keyboardType(.numberPad)
                Button("Go") { if let number = Int(destination) { page = number } }
                    .disabled(!(1...count).contains(Int(destination) ?? 0))
                Button("Cancel", role: .cancel) {}
            }
            .alert("Discard all edits?", isPresented: $discarding) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .alert("Couldn’t save copy", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("OK") { saveError = nil }
            } message: { Text(saveError ?? "") }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving || !marks.isEmpty)
        .overlay {
            if saving { ProgressView(textLayer == .ocr ? "Recognizing visible text…" : "Saving copy…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) }
        }
    }

    private func save() {
        saving = true
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save edited PDF")
        Task {
            defer { UIApplication.shared.endBackgroundTask(task) }
            do { saved(try await pdf.save(marks, textLayer: textLayer)) }
            catch { saving = false; saveError = error.localizedDescription }
        }
    }
}
