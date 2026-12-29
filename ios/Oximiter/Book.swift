import PDFKit
import Observation

@MainActor @Observable
final class Book {
    let store: ReadingStore
    let document: PDFDocument
    let canvas = PDFCanvas()
    private(set) var page: Int
    private(set) var state: ReadingState
    private(set) var saving = false
    private let report: (Error) -> Void
    private var pendingPage: Int?
    private var debounce: Task<Void, Never>?

    init(store: ReadingStore, state: ReadingState, destination: Int? = nil, report: @escaping (Error) -> Void) throws {
        guard let pdf = PDFDocument(url: store.file.url), !pdf.isLocked, pdf.pageCount > 0 else {
            throw ReadingError("This PDF is locked, empty or unreadable.")
        }
        self.store = store
        self.state = state
        self.report = report
        document = pdf
        let resume = min(pageNumber(state.position) ?? 1, pdf.pageCount)
        page = min(destination ?? resume, pdf.pageCount)
        canvas.open(pdf, at: page, highlights: state.highlights)
        if page != resume { pendingPage = page }
    }

    func jump(_ number: Int, line: HighlightRect? = nil) {
        guard (1...document.pageCount).contains(number), let target = document.page(at: number - 1) else { return }
        canvas.jump(to: target, line: line)
    }

    func pageChanged() {
        guard canvas.ready, let current = canvas.currentPage else { return }
        let index = document.index(for: current)
        guard (0..<document.pageCount).contains(index) else { return }
        let number = index + 1
        guard number != page else { return }
        page = number
        pendingPage = number
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            self?.flush()
        }
    }

    func recordIfSettled(_ number: Int) async {
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        guard !Task.isCancelled, page == number, canvas.ready,
              canvas.window?.windowScene?.activationState == .foregroundActive,
              let current = canvas.currentPage, document.index(for: current) == number - 1 else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "Record page read")
        store.recordRead(page: number) { result in
            if case .failure(let error) = result {
                NSLog("Couldn’t record page read: %@", error.localizedDescription)
            }
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    func flush() {
        debounce?.cancel()
        guard let number = pendingPage else { return }
        pendingPage = nil
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save reading position")
        store.save(page: number) { [self] result in
            if case .failure(let error) = result {
                if page == number { pendingPage = number }
                report(error)
            }
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    func saveCopy(deleting pages: ClosedRange<Int>, completion: @escaping ReadingStore.OpenCompletion) {
        flush()
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save edited PDF")
        store.saveCopy(deleting: pages, pageCount: document.pageCount, currentPage: page) { result in
            completion(result)
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    func bookmark(_ label: String) {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        update([["bookmark", "page:\(page)", name.isEmpty ? "Page \(page)" : name]])
    }

    func highlight() {
        do {
            let commands = try canvas.highlightCommands()
            guard !commands.isEmpty else { throw ReadingError("Select some text in the PDF first.") }
            canvas.clearSelection()
            update(commands)
        } catch { report(error) }
    }

    func update(_ edits: [[String]] = [], completion: (@MainActor (Result<Void, Error>) -> Void)? = nil) {
        guard !saving else {
            completion?(.failure(ReadingError("A reading update is in progress. Try again in a moment.")))
            return
        }
        saving = true
        let originalPage = page
        let followPosition = edits.isEmpty && pendingPage == nil
        let task = UIApplication.shared.beginBackgroundTask(withName: "Update reading notes")
        store.load(after: edits) { [self] result in
            saving = false
            switch result {
            case .success(let value):
                state = value
                canvas.setHighlights(value.highlights)
                // A remote resume must not trigger a new save, or override a
                // gesture that happened while the file provider was reading.
                if followPosition, pendingPage == nil, page == originalPage,
                   let remote = pageNumber(value.position), remote != page, remote <= document.pageCount {
                    page = remote
                    jump(remote)
                }
            case .failure(let error):
                if completion == nil { report(error) }
            }
            completion?(result.map { _ in () })
            UIApplication.shared.endBackgroundTask(task)
        }
    }
}
