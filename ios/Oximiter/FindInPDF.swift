import PDFKit
import SwiftUI

// PDFKit ranges are UTF-16 offsets. Count without keeping PDFSelections (and
// their pages) alive; resolve only the active hit in the displayed document.
private func matches(on page: PDFPage, term: String, visit: (NSRange) -> Bool) {
    guard let text = page.string as NSString? else { return }
    var remaining = NSRange(location: 0, length: text.length)
    while remaining.length > 0 && !Task.isCancelled {
        let hit = text.range(of: term, options: .caseInsensitive, range: remaining)
        guard hit.length > 0, visit(hit) else { return }
        let end = NSMaxRange(hit)
        remaining = NSRange(location: end, length: text.length - end)
    }
}

private struct MatchPage: Sendable {
    let index: Int
    let count: Int
    let before: Int
}

// The scan owns its own PDFKit objects, never the ones UIKit is drawing.
private actor PDFScan {
    func run(url: URL, term: String, start: Int,
             publish: @MainActor @Sendable ([MatchPage], Bool) -> Void) async throws {
        guard let pdf = PDFDocument(url: url), !pdf.isLocked, start < pdf.pageCount else {
            throw ReadingError("Can’t search this PDF.")
        }
        var total = 0
        var batch: [MatchPage] = []
        var lastUpdate = ContinuousClock.now
        for offset in 0..<pdf.pageCount {
            try Task.checkCancellation()
            let index = (start + offset) % pdf.pageCount
            autoreleasepool {
                guard let page = pdf.page(at: index) else { return }
                var count = 0
                matches(on: page, term: term) { _ in count += 1; return true }
                if count > 0 {
                    batch.append(MatchPage(index: index, count: count, before: total))
                    total += count
                }
            }
            let finished = offset + 1 == pdf.pageCount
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
                    Button("Previous match", systemImage: "chevron.up") { step(backward: true) }
                        .disabled(total < 2 || (!finished && group == 0 && hit == 0))
                    Button("Next match", systemImage: "chevron.down") { step(backward: false) }
                        .disabled(total < 2 || (!finished && pages[group].before + hit + 1 == total))
                }
                .labelStyle(.iconOnly).buttonStyle(MatchButton())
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
            try await Task.sleep(for: .milliseconds(250))
            try await PDFScan().run(url: book.store.file.url, term: term, start: start) { batch, done in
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
        hit += backward ? -1 : 1
        if hit < 0 {
            group = group == 0 ? pages.count - 1 : group - 1
            hit = pages[group].count - 1
        } else if hit == pages[group].count {
            group = (group + 1) % pages.count
            hit = 0
        }
        reveal()
    }

    private func reveal() {
        guard let page = book.document.page(at: pages[group].index) else { return }
        var skip = hit
        matches(on: page, term: term) { range in
            if skip > 0 { skip -= 1; return true }
            if let selection = page.selection(for: range) {
                book.canvas.showMatch(selection, on: page, saveOrigin: !savedOrigin)
                savedOrigin = true
            }
            return false
        }
    }

    private struct MatchButton: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.frame(width: 44, height: 44).contentShape(Rectangle())
                .foregroundStyle(.tint).opacity(configuration.isPressed ? 0.5 : 1)
        }
    }
}
