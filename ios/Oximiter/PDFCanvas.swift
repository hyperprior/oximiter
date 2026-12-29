import Combine
import PDFKit
import SwiftUI

private extension HighlightRect {
    func frame(in crop: CGRect) -> CGRect {
        CGRect(x: crop.minX + x * crop.width, y: crop.minY + y * crop.height,
               width: w * crop.width, height: h * crop.height)
    }
}

// Non-interactive PDFKit overlays keep native selection, links and the source
// PDF untouched. Convert through PDFView so even a rotated overlay's local axes
// need not match the displayed, top-left-origin axes used by the database.
private final class HighlightOverlay: UIView {
    override class var layerClass: AnyClass { CAShapeLayer.self }
    weak var canvas: PDFCanvas?
    var page: PDFPage?
    var highlights: [Highlight] = [] { didSet { setNeedsLayout() } }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let canvas, let page, let layer = layer as? CAShapeLayer else { return }
        if highlights.isEmpty {
            layer.path = nil
            return
        }
        let crop = canvas.crop(of: page)
        let path = CGMutablePath()
        for mark in highlights {
            for line in mark.rects ?? [] {
                path.addRect(convert(line.frame(in: crop), from: canvas))
            }
        }
        layer.fillColor = UIColor.systemYellow.withAlphaComponent(0.4).cgColor
        layer.path = path
    }
}

private extension PDFAnnotation {
    var internalDestination: PDFDestination? {
        if let action { return (action as? PDFActionGoTo)?.destination }
        return destination
    }
}

// Both recognizers use the same initial hit, even if the finger drifts a bit
// while holding a tiny endnote. Scan the page's annotations only once per touch.
private final class LinkGestures: NSObject, UIGestureRecognizerDelegate {
    private weak var lastTouch: UITouch?
    var nearby: PDFAnnotation?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let canvas = gestureRecognizer.view as? PDFCanvas, canvas.currentSelection == nil,
              !(touch.view is UIControl) else { return false }
        if lastTouch !== touch {
            lastTouch = touch
            nearby = link(near: touch.location(in: canvas), in: canvas)
        }
        if gestureRecognizer is UILongPressGestureRecognizer {
            return nearby?.internalDestination != nil
        }
        return true
    }

    private func link(near point: CGPoint, in canvas: PDFCanvas) -> PDFAnnotation? {
        guard let page = canvas.page(for: point, nearest: false) else { return nil }
        if let hit = page.annotation(at: canvas.convert(point, to: page)) {
            return hit.type == "Link" && hit.shouldDisplay ? hit : nil
        }

        // Compare distances in screen points, not PDF units. Within a cluster
        // of verse numbers, prefer the nearest rectangle, not the first link.
        var nearest: PDFAnnotation?
        var best: CGFloat = 14 * 14
        for link in page.annotations where link.type == "Link" && link.shouldDisplay {
            let rect = canvas.convert(link.bounds, from: page)
            let dx = max(rect.minX - point.x, point.x - rect.maxX, 0)
            let dy = max(rect.minY - point.y, point.y - rect.maxY, 0)
            let distance = dx * dx + dy * dy
            if distance < best {
                best = distance
                nearest = link
            }
        }
        return nearest
    }

    // Only claim a tap after PDFKit has ruled out a double tap. Keep the
    // native selection gesture available for long presses on ordinary text.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let canvas = gestureRecognizer.view, other.view?.isDescendant(of: canvas) == true else { return false }
        if let tap = other as? UITapGestureRecognizer {
            return tap.numberOfTapsRequired == 1 && tap.delegate !== self
        }
        return gestureRecognizer is UILongPressGestureRecognizer && other is UILongPressGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UITapGestureRecognizer && ((other as? UITapGestureRecognizer)?.numberOfTapsRequired ?? 0) > 1
    }
}

// One cropped bitmap, not a second PDFView: previewing can't navigate the
// reader, change its zoom or send any page/history notifications.
private final class LinkPreview: UIViewController, UIScrollViewDelegate {
    private let scroll = UIScrollView()
    private let image = UIImageView()
    private var initialFocus: CGPoint?

    convenience init?(page: PDFPage, number: Int, point: CGPoint, open: @escaping () -> Void) {
        guard let ref = page.pageRef else { return nil }
        let crop = page.bounds(for: .cropBox)
        guard !crop.isEmpty, crop.width.isFinite, crop.height.isFinite else { return nil }
        let size = page.rotation % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
        let transform = ref.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                rotate: 0, preserveAspectRatio: true)
        // Use the drawing transform for the link point too. Unspecified axes
        // default to the displayed top left, including on rotated pages.
        let corner = CGPoint(x: 0, y: size.height).applying(transform.inverted())
        let target = CGPoint(x: point.x == kPDFDestinationUnspecifiedValue ? corner.x : point.x,
                             y: point.y == kPDFDestinationUnspecifiedValue ? corner.y : point.y).applying(transform)
        let focus = CGPoint(x: min(max(0, target.x), size.width),
                            y: min(max(0, size.height - target.y), size.height))
        // Keep a few lines above the target. Cap the allocation at 2160 × 1260
        // pixels, regardless of page dimensions, zoom or screen scale.
        let extent = CGSize(width: min(720, size.width), height: min(420, size.height))
        let left = min(max(0, focus.x - 120), size.width - extent.width)
        let top = min(max(0, focus.y - 56), size.height - extent.height)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 3
        let bitmap = UIGraphicsImageRenderer(size: extent, format: format).image { output in
            UIColor.white.setFill()
            output.fill(CGRect(origin: .zero, size: extent))
            let context = output.cgContext
            context.translateBy(x: -left, y: size.height - top)
            context.scaleBy(x: 1, y: -1)
            context.concatenate(transform)
            context.drawPDFPage(ref)
        }

        self.init()
        title = "Page \(number)"
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Open", primaryAction: UIAction { [weak self] _ in
            self?.navigationItem.rightBarButtonItem?.isEnabled = false
            self?.dismiss(animated: true, completion: open)
        })
        initialFocus = CGPoint(x: focus.x - left, y: focus.y - top)
        image.image = bitmap
        image.frame = CGRect(origin: .zero, size: extent)
        scroll.contentSize = extent
        scroll.maximumZoomScale = 4
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = self
        scroll.addSubview(image)
        view.backgroundColor = .systemBackground
        view.addSubview(scroll)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scroll.frame = view.safeAreaLayoutGuide.layoutFrame
        let size = scroll.bounds.size
        guard !scroll.bounds.isEmpty else { return }
        scroll.minimumZoomScale = min(1, size.width / image.bounds.width, size.height / image.bounds.height)
        guard let focus = initialFocus else {
            centerImage()
            return
        }
        initialFocus = nil
        // Fit the whole line by default: an endnote can span the entire page.
        // Pinch to inspect a column on dense or multi-column pages.
        scroll.zoomScale = min(1.5, size.width / image.bounds.width)
        let x = focus.x * scroll.zoomScale - size.width * 0.15
        let y = focus.y * scroll.zoomScale - size.height * 0.15
        scroll.contentOffset = CGPoint(x: max(0, min(x, scroll.contentSize.width - size.width)),
                                       y: max(0, min(y, scroll.contentSize.height - size.height)))
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { image }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    private func centerImage() {
        image.center = CGPoint(x: max(scroll.contentSize.width, scroll.bounds.width) / 2,
                               y: scroll.contentSize.height / 2)
    }
}

final class PDFCanvas: PDFView, @MainActor PDFPageOverlayViewProvider, @MainActor PDFViewDelegate {
    private let links = LinkGestures()
    private weak var preview: UINavigationController?
    private var highlightsByPage: [Int: [Highlight]] = [:]
    // A plain tap toggles the reader controls; an ink hit opens that mark.
    let pageTap = PassthroughSubject<Highlight?, Never>()
    private var visible: [Int: HighlightOverlay] = [:]
    private var resumePage: PDFPage?
    private(set) var ready = false
    @Published private(set) var hasReturnPoint = false
    private var history: [PDFDestination] = []

    // PDFKit's continuous-mode history can point at a neighboring page after a
    // long jump. Anchor each deliberate navigation at the visible top left.
    private func rememberPosition() {
        guard ready, let page = currentPage else { return }
        let origin = PDFDestination(page: page, at: convert(bounds.origin, to: page))
        origin.zoom = scaleFactor
        if history.count == 64 { history.removeFirst() }
        history.append(origin)
        hasReturnPoint = true
    }

    private var readingScrollView: UIScrollView? {
        var container = documentView?.superview
        while let parent = container, parent !== self, !(parent is UIScrollView) {
            container = parent.superview
        }
        return container as? UIScrollView
    }

    func returnToReadingPosition() {
        guard let origin = history.popLast() else { return }
        hasReturnPoint = !history.isEmpty
        clearSelection()
        // PDFKit aligns destinations with its own inset. Restore the source
        // point in view coordinates so even a tiny verse link stays in place.
        guard let scroll = readingScrollView, let page = origin.page else {
            super.go(to: origin)
            return
        }
        if scaleFactor != origin.zoom { scaleFactor = origin.zoom }
        layoutIfNeeded()
        center(origin.point, on: page, at: bounds.origin, in: scroll)
    }

    func showMatch(_ selection: PDFSelection, on page: PDFPage, saveOrigin: Bool) {
        if saveOrigin { rememberPosition() }
        selection.color = UIColor.systemOrange.withAlphaComponent(0.55)
        highlightedSelections = [selection]
        guard let scroll = readingScrollView else {
            go(to: selection)
            return
        }
        let rect = selection.bounds(for: page)
        let target = CGPoint(x: bounds.midX, y: bounds.midY + 45)
        center(CGPoint(x: rect.midX, y: rect.midY), on: page, at: target, in: scroll)
    }

    private func center(_ point: CGPoint, on page: PDFPage, at target: CGPoint, in scroll: UIScrollView) {
        let point = convert(point, from: page)
        let inset = scroll.adjustedContentInset
        let x = scroll.contentOffset.x + point.x - target.x
        let y = scroll.contentOffset.y + point.y - target.y
        scroll.setContentOffset(CGPoint(
            x: max(-inset.left, min(x, scroll.contentSize.width - scroll.bounds.width + inset.right)),
            y: max(-inset.top, min(y, scroll.contentSize.height - scroll.bounds.height + inset.bottom))
        ), animated: false)
    }

    func open(_ pdf: PDFDocument, at page: Int, highlights: [Highlight]) {
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        displayBox = .cropBox
        autoScales = true
        setHighlights(highlights)
        delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapPage(_:)))
        tap.delegate = links
        addGestureRecognizer(tap)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(previewLink(_:)))
        press.minimumPressDuration = 0.35
        press.delegate = links
        addGestureRecognizer(press)
        tap.require(toFail: press)
        pageOverlayViewProvider = self
        document = pdf
        // The phone toolbars overlay the page. Changing their visibility
        // must not let UIKit adjust the scroll offset under the reader.
        if UIDevice.current.userInterfaceIdiom == .phone {
            readingScrollView?.contentInsetAdjustmentBehavior = .never
        }
        resumePage = pdf.page(at: page - 1)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // PDFView initially has a zero-sized frame in SwiftUI. Navigating before
        // layout can lose the destination and save page one over the last read.
        if let resumePage, !bounds.isEmpty {
            self.resumePage = nil
            go(to: resumePage)
            ready = true
        }
    }

    fileprivate func crop(of page: PDFPage) -> CGRect {
        convert(page.bounds(for: .cropBox), from: page)
    }

    @objc private func previewLink(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, preview == nil, currentSelection == nil,
              let destination = links.nearby?.internalDestination, let target = target(of: destination) else { return }
        links.nearby = nil
        var responder = next
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard let presenter = responder as? UIViewController, presenter.presentedViewController == nil,
              let content = LinkPreview(page: target.page, number: target.number, point: destination.point, open: { [weak self] in
                  self?.preview = nil
                  self?.go(to: destination)
              }) else { return }
        let sheet = UINavigationController(rootViewController: content)
        sheet.modalPresentationStyle = .pageSheet
        sheet.sheetPresentationController?.detents = [.medium(), .large()]
        sheet.sheetPresentationController?.prefersGrabberVisible = true
        sheet.sheetPresentationController?.prefersScrollingExpandsWhenScrolledToEdge = false
        preview = sheet
        presenter.present(sheet, animated: true)
    }

    @objc private func tapPage(_ tap: UITapGestureRecognizer) {
        guard currentSelection == nil, preview == nil else { return }
        let point = tap.location(in: self)
        let page = page(for: point, nearest: false)
        let link = links.nearby
        links.nearby = nil
        if let page, let mark = highlight(at: point, on: page) {
            pageTap.send(mark)
            return
        }
        guard let link, link.page === page else {
            pageTap.send(nil)
            return
        }
        if let destination = link.internalDestination {
            go(to: destination)
        } else if let url = (link.action as? PDFActionURL)?.url ?? link.url {
            pdfViewWillClick(onLink: self, with: url)
        }
    }

    private func target(of destination: PDFDestination) -> (page: PDFPage, number: Int)? {
        // A dangling PDF link can resolve to a page outside the page tree.
        guard let document, let target = destination.page as PDFPage?, target.document === document,
              destination.point.x.isFinite, destination.point.y.isFinite else { return nil }
        let index = document.index(for: target)
        guard (0..<document.pageCount).contains(index) else { return nil }
        return (target, index + 1)
    }

    override func go(to destination: PDFDestination) {
        links.nearby = nil
        guard preview == nil, target(of: destination) != nil else { return }
        rememberPosition()
        super.go(to: destination)
    }

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        links.nearby = nil
        guard preview == nil, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return }
        UIApplication.shared.open(url)
    }

    func jump(to page: PDFPage, line: HighlightRect? = nil) {
        rememberPosition()
        clearSelection()
        go(to: page)
        if let line {
            go(to: convert(line.frame(in: crop(of: page)), to: page), on: page)
        }
    }

    func highlightCommands() throws -> [[String]] {
        guard let document, let selection = currentSelection else { return [] }
        let selectedLines = selection.selectionsByLine()
        var commands = [[String]]()
        for page in selection.pages {
            let crop = crop(of: page)
            let fragments = selectedLines.filter { $0.pages.contains(page) }
            let text = selection.pages.count == 1 ? selection.string : fragments.compactMap(\.string).joined(separator: "\n")
            guard let quote = text?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else { continue }
            let boxes = fragments.compactMap { line -> HighlightRect? in
                let box = convert(line.bounds(for: page), from: page).intersection(crop)
                guard !box.isEmpty else { return nil }
                return HighlightRect(x: (box.minX - crop.minX) / crop.width,
                                     y: (box.minY - crop.minY) / crop.height,
                                     w: box.width / crop.width, h: box.height / crop.height)
            }
            guard !boxes.isEmpty else { throw ReadingError("Can’t locate the selected text on this page.") }
            let location = "page:\(document.index(for: page) + 1)"
            let json = String(decoding: try JSONEncoder().encode(boxes), as: UTF8.self)
            commands.append(["highlight", location, location, quote, json])
        }
        return commands
    }

    private func highlight(at point: CGPoint, on page: PDFPage) -> Highlight? {
        guard let document, let marks = highlightsByPage[document.index(for: page) + 1] else { return nil }
        let crop = crop(of: page)
        var unannotated: Highlight?
        for mark in marks where mark.rects?.contains(where: { $0.frame(in: crop).contains(point) }) == true {
            if mark.note != nil { return mark }
            unannotated = mark
        }
        return unannotated
    }

    func setHighlights(_ highlights: [Highlight]) {
        highlightsByPage.removeAll(keepingCapacity: true)
        for highlight in highlights {
            if let number = pageNumber(highlight.start), highlight.rects?.isEmpty == false {
                highlightsByPage[number, default: []].append(highlight)
            }
        }
        for (number, overlay) in visible { overlay.highlights = highlightsByPage[number] ?? [] }
    }

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        guard let document = page.document else { return nil }
        let number = document.index(for: page) + 1
        let overlay = HighlightOverlay()
        overlay.isUserInteractionEnabled = false
        overlay.isOpaque = false
        overlay.canvas = self
        overlay.page = page
        overlay.highlights = highlightsByPage[number] ?? []
        visible[number] = overlay
        return overlay
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        if let document = page.document { visible.removeValue(forKey: document.index(for: page) + 1) }
    }
}

struct DocumentView: UIViewRepresentable {
    let canvas: PDFCanvas

    func makeUIView(context: Context) -> PDFCanvas { canvas }
    func updateUIView(_ view: PDFCanvas, context: Context) {
        view.backgroundColor = .secondarySystemBackground
    }
}
