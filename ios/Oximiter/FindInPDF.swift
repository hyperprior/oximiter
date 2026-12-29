import PDFKit
import SwiftUI

// PDFKit ranges are UTF-16 offsets. Count without keeping PDFSelections (and
// their pages) alive; resolve only the active hit in the displayed document.
private func matches(in string: String, term: String, visit: (NSRange) -> Void) {
    let text = string as NSString
    var remaining = NSRange(location: 0, length: text.length)
    while remaining.length > 0 && !Task.isCancelled {
        let hit = text.range(of: term, options: .caseInsensitive, range: remaining)
        guard hit.length > 0 else { return }
        visit(hit)
        let end = NSMaxRange(hit)
        remaining = NSRange(location: end, length: text.length - end)
    }
}

private struct MatchPage: Sendable {
    let index: Int
    let count: Int
    let before: Int
}

// PDFKit retains extracted glyphs for the lifetime of the document. Use a
// short-lived worker document per block; only text goes into the local cache.
private actor PDFScan {
    private let blockSize = 16

    private nonisolated func text(_ range: Range<Int>, file: URL, cache: URL) throws -> [String] {
        try Task.checkCancellation()
        let path = cache.appending(path: String(range.lowerBound))
        if let data = try? Data(contentsOf: path),
           let pages = try? JSONDecoder().decode([String].self, from: data),
           pages.count == range.count { return pages }

        guard let pdf = PDFDocument(url: file), !pdf.isLocked, range.upperBound <= pdf.pageCount else {
            throw ReadingError("Can’t search this PDF.")
        }
        let pages = try range.map { index in
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let page = pdf.page(at: index) else { throw ReadingError("Can’t read PDF page.") }
                return page.string ?? ""
            }
        }
        // The cache may have been purged, locked or run out of space.
        try? JSONEncoder().encode(pages).write(to: path, options: [.atomic, .completeFileProtection])
        return pages
    }

    func run(store: ReadingStore, term: String, start: Int, pageCount: Int,
             publish: @MainActor @Sendable ([MatchPage], Bool) -> Void) async throws {
        let cache = URL.cachesDirectory.appending(path: "Find-v1/\(store.id)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        var scanned = 0
        var total = 0
        var batch: [MatchPage] = []
        var lastUpdate = ContinuousClock.now
        while scanned < pageCount {
            try Task.checkCancellation()
            let next = (start + scanned) % pageCount
            let first = next - next % blockSize
            // At most two independent PDFKit documents, never a queue of
            // unbounded page jobs. Consume both blocks in document order.
            let middle = min(first + blockSize, pageCount)
            let end = min(middle + blockSize, pageCount)
            let limit = min(end, next + pageCount - scanned)
            async let following = middle < limit ? autoreleasepool {
                try text(middle..<end, file: store.file.url, cache: cache)
            } : []
            let left = try autoreleasepool { try text(first..<middle, file: store.file.url, cache: cache) }
            let right = try await following
            try Task.checkCancellation()
            autoreleasepool {
                for index in next..<limit {
                    var count = 0
                    let string = index < middle ? left[index - first] : right[index - middle]
                    matches(in: string, term: term) { _ in count += 1 }
                    if count > 0 {
                        batch.append(MatchPage(index: index, count: count, before: total))
                        total += count
                    }
                }
            }
            scanned += limit - next
            let finished = scanned == pageCount
            if finished || (!batch.isEmpty && (batch[0].before == 0 || lastUpdate.duration(to: .now) >= .milliseconds(100))) {
                await publish(batch, finished)
                batch.removeAll(keepingCapacity: true)
                lastUpdate = .now
            }
        }
    }
}

struct FindInPDF: View {
    let book: Book
    let close: () -> Void
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var pages: [MatchPage] = []
    @State private var earlier = 0
    @State private var group = 0
    @State private var hit = 0
    @State private var ranges: [NSRange] = []
    @State private var finished = false
    @State private var failed = false
    @State private var savedOrigin = false

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var total: Int { pages.last.map { $0.before + $0.count } ?? 0 }
    private var status: String {
        if failed { return "Can’t search this PDF" }
        if total == 0 { return finished ? "No matches" : "Searching…" }
        let page = pages[group]
        let ordinal = (earlier + page.before + hit) % total + 1
        return "\(ordinal) of \(total) · Page \(page.index + 1)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find in PDF", text: $query)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { focused = false }
                if !query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { query = ""; focused = true }
                        .labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                Button("Done", action: close).frame(minHeight: 44)
            }
            if !term.isEmpty {
                Divider()
                HStack {
                    if !finished { ProgressView().controlSize(.small) }
                    Text(status).font(.subheadline).monospacedDigit()
                    Spacer()
                    Button { step(backward: true) } label: {
                        Image(systemName: "chevron.up").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                        .accessibilityLabel("Previous match")
                        .disabled(total < 2 || (!finished && group == 0 && hit == 0))
                    Button { step(backward: false) } label: {
                        Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                        .accessibilityLabel("Next match")
                        .disabled(total < 2 || (!finished && pages[group].before + hit + 1 == total))
                }
            }
        }
        .padding(.horizontal, 14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        .padding(.horizontal, 10)
        .onAppear { focused = true; book.canvas.clearSelection() }
        .onReceive(book.canvas.pageTap) { _ in focused = false }
        .onDisappear { book.canvas.highlightedSelections = nil }
        .task(id: term) { await search(term) }
    }

    private func search(_ term: String) async {
        ranges.removeAll(keepingCapacity: true)
        pages.removeAll(keepingCapacity: true)
        earlier = 0
        group = 0
        hit = 0
        finished = false
        failed = false
        book.canvas.highlightedSelections = nil
        guard !term.isEmpty else { return }
        let start = book.page - 1
        do {
            try await Task.sleep(for: .milliseconds(140))
            try await PDFScan().run(store: book.store, term: term, start: start, pageCount: book.document.pageCount) { batch, done in
                guard !Task.isCancelled else { return }
                let first = pages.isEmpty && !batch.isEmpty
                pages.append(contentsOf: batch)
                for page in batch where page.index < start { earlier += page.count }
                finished = done
                if first { reveal() }
            }
        } catch is CancellationError { return }
        catch { failed = true; finished = true }
    }

    private func step(backward: Bool) {
        focused = false
        let previous = group
        hit += backward ? -1 : 1
        if hit < 0 {
            group = group == 0 ? pages.count - 1 : group - 1
            hit = pages[group].count - 1
        } else if hit == pages[group].count {
            group = (group + 1) % pages.count
            hit = 0
        }
        if previous != group { ranges.removeAll(keepingCapacity: true) }
        reveal()
    }

    private func reveal() {
        guard let page = book.document.page(at: pages[group].index) else { return }
        if ranges.isEmpty, let text = page.string {
            var found = [NSRange]()
            found.reserveCapacity(pages[group].count)
            matches(in: text, term: term) { found.append($0) }
            ranges = found
        }
        guard ranges.indices.contains(hit), let selection = page.selection(for: ranges[hit]) else { return }
        book.canvas.showMatch(selection, on: page, saveOrigin: !savedOrigin)
        savedOrigin = true
    }
}
