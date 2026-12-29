import PDFKit
import SwiftUI
import UniformTypeIdentifiers

extension Color {
    static let scarlet = Color(red: 1, green: 84 / 255, blue: 97 / 255)
    static let crimson = Color(red: 197 / 255, green: 16 / 255, blue: 42 / 255)
}

@main
struct OximiterApp: App {
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .preferredColorScheme(.dark)
                .tint(.scarlet)
        }
    }
}

private struct LibraryView: View {
    private enum ShelfFilter: String, CaseIterable {
        case reading = "Reading"
        case all = "All"
        case done = "Done"
    }

    @Environment(\.scenePhase) private var phase
    @State private var recent: [Recent] = []
    @State private var query = ""
    @State private var result: LibraryMatch?
    @State private var stats: ReadingStats?
    @State private var filter = ShelfFilter.reading
    @State private var changing = Set<String>()
    @State private var showingStats = false
    @State private var connecting = false
    @State private var book: Book?
    @State private var folder: FileAccess?
    @State private var folderUnavailable = false
    @State private var pickerType = UTType.pdf
    @State private var picking = false
    @State private var opening = false
    @State private var savingCopy = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            if let book {
                ReaderView(book: book, covered: opening || problem != nil, saveCopy: saveCopy,
                           openCopy: open, initialFind: result?.pdfTerm ?? "") {
                    book.flush()
                    self.book = nil
                    result = nil
                    refresh()
                }
                .id(ObjectIdentifier(book))
            } else {
                library
            }
        }
        .disabled(opening)
        .overlay {
            if opening {
                ProgressView(savingCopy ? "Saving edited copy…" : connecting ? "Connecting…" : "Opening PDF…")
                    .padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
            }
        }
        .onAppear {
            do {
                folder = try FileAccess.restoreFolder()
                refresh()
            }
            catch {
                folderUnavailable = true
                problem = "The saved database folder is unavailable. Choose it again or switch to local storage."
            }
        }
        .onChange(of: phase) { _, value in
            if value == .active && book == nil && !opening && !showingStats { refresh() }
        }
        .onChange(of: showingStats) { _, showing in
            if !showing && book == nil && !opening { refresh() }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [pickerType]) { result in
            do {
                let url = try result.get()
                if pickerType == .folder {
                    let access = FileAccess(url, shared: connecting)
                    if connecting { connect(access) } else { chooseFolder(access) }
                } else { open(url) }
            } catch { problem = error.localizedDescription }
        }
        .onOpenURL(perform: open)
        .alert("Oximiter", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") { problem = nil }
        } message: { Text(problem ?? "") }
    }

    private var library: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !term.isEmpty && !folderUnavailable {
                    LibraryResults(folder: folder, term: term) { hit in
                        do {
                            let url = try FileAccess.resolve(hit.book, folder: folder)
                            openBook(url, hit: hit)
                        } catch { problem = "Use Open PDF to locate this book again." }
                    }
                    .id(folder.map(ObjectIdentifier.init))
                } else { recentBooks }
            }
            .disabled(folderUnavailable)
            .frame(maxWidth: 720, alignment: .leading).padding()
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable { @MainActor in
            await withCheckedContinuation { continuation in
                refresh { continuation.resume() }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "All books, marks and PDF text")
        .autocorrectionDisabled()
        .navigationTitle("Oximiter")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showingStats) {
            StatsView(folder: folder) {
                filter = .done
                showingStats = false
            }
            .id(folder.map(ObjectIdentifier.init))
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Stats") { showingStats = true }.disabled(folderUnavailable)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Open PDF") { pick(.pdf) }.disabled(folderUnavailable)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if folder?.shared != true {
                    Button("Connect Books Folder…") { pick(.folder, books: true) }.buttonStyle(.borderedProminent).tint(.crimson)
                    Text("Choose the folder containing your PDFs. Oximiter merges local reading data into its Oximiter subfolder.")
                        .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }
                Menu {
                    Button("Refresh Library", systemImage: "arrow.clockwise") { refresh() }
                    Button("Connect Books Folder…", systemImage: "books.vertical") { pick(.folder, books: true) }
                    Button("Choose Database Folder…", systemImage: "folder") { pick(.folder) }
                    if folder != nil || folderUnavailable {
                        Button("Use Local Storage", systemImage: "internaldrive") { chooseFolder(nil) }
                    }
                } label: {
                    Label(folderUnavailable ? "Choose Storage" : folder?.url.lastPathComponent ?? "Local Storage",
                          systemImage: folder == nil ? "internaldrive" : "folder")
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .padding().frame(maxWidth: .infinity).background(.bar)
        }
    }

    @ViewBuilder private var recentBooks: some View {
        let next = filter == .done ? nil : recent.first { !$0.done }?.id
        if let stats {
            HStack {
                pageCount("Today", stats.today)
                Divider()
                pageCount("This week", stats.week)
            }
            .padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
        }
        Text("Recent books").font(.title2.bold())
        Picker("Show books", selection: $filter) {
            ForEach(ShelfFilter.allCases, id: \.self) { Text($0.rawValue) }
        }
        .pickerStyle(.segmented)
        if folderUnavailable {
            ContentUnavailableView("Storage unavailable", systemImage: "folder.badge.questionmark",
                                   description: Text("Choose storage below to load your books."))
        } else if filter == .done && !recent.contains(where: \.done) {
            ContentUnavailableView("No books marked done", systemImage: "checkmark.circle",
                                   description: Text("Use Mark Done next to a book in Reading to see it here."))
        } else if recent.isEmpty {
            ContentUnavailableView {
                Label("Open a PDF to start reading", systemImage: "book.pages")
            } description: {
                Text("Your books and last-read pages will appear here.")
            } actions: {
                Button("Browse PDFs") { pick(.pdf) }.buttonStyle(.borderedProminent).tint(.crimson)
            }
        } else if filter == .reading && next == nil {
            ContentUnavailableView {
                Label("All caught up", systemImage: "checkmark.circle")
            } description: {
                Text("All your recent books are marked done.")
            } actions: {
                Button("View finished books") { filter = .done }
            }
        } else {
            ForEach(recent) { item in
                if filter == .all || item.done == (filter == .done) {
                    bookRow(item, resume: item.id == next)
                }
            }
        }
    }

    private func bookRow(_ item: Recent, resume: Bool) -> some View {
        let url = item.url
        return HStack(spacing: 12) {
            Button {
                do { open(try FileAccess.resolve(item.book, folder: folder)) }
                catch { problem = "Use Open PDF to locate this book again." }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(url.lastPathComponent).font(.headline).lineLimit(2).truncationMode(.middle)
                    Text(url.deletingLastPathComponent().lastPathComponent)
                        .foregroundStyle(.secondary).lineLimit(1)
                    Text(item.page > 0 ? "Page \(item.page) / \(item.book.pages)" : "Page unavailable")
                        .monospacedDigit().foregroundStyle(Color.scarlet)
                    if resume {
                        Label("Continue", systemImage: "arrow.right").bold().foregroundStyle(Color.scarlet)
                    }
                }
                .font(.subheadline)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                toggleDone(item)
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: item.done ? "checkmark.circle.fill" : "circle").font(.title2)
                    Text(item.done ? "Done" : "Mark Done").font(.caption.bold())
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(item.done ? "Mark \(url.lastPathComponent) as reading" : "Mark \(url.lastPathComponent) as done")
            .accessibilityValue(item.done ? "Done" : "Reading")
            .disabled(changing.contains(item.id))
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
    }

    private func toggleDone(_ item: Recent) {
        let id = item.id
        let done = !item.done
        changing.insert(id)
        ReadingStore.setDone(done, id: id, in: folder) { [requestedFolder = folder] result in
            guard requestedFolder === folder, !folderUnavailable else { return }
            changing.remove(id)
            do {
                try result.get()
                if let index = recent.firstIndex(where: { $0.id == id }) {
                    recent[index].done = done
                }
            } catch { problem = "Couldn’t update reading status. \(error.localizedDescription)" }
        }
    }

    private func pageCount(_ period: String, _ count: Int) -> some View {
        VStack(spacing: 4) {
            Text(period).font(.subheadline).foregroundStyle(.secondary)
            Text(count == 1 ? "1 page read" : "\(count.formatted()) pages read")
                .font(.headline.monospacedDigit())
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func refresh(completion: @escaping @MainActor () -> Void = {}) {
        guard !folderUnavailable else { completion(); return }
        ReadingStore.recent(in: folder) { [requestedFolder = folder] result in
            defer { completion() }
            guard requestedFolder === folder, !folderUnavailable else { return }
            do { (recent, stats) = try result.get() }
            catch { problem = error.localizedDescription }
        }
    }

    private func pick(_ type: UTType, books: Bool = false) {
        connecting = books
        pickerType = type
        picking = true
    }

    private func connect(_ access: FileAccess) {
        opening = true
        ReadingStore.connect(access) { result in
            opening = false
            connecting = false
            do {
                try result.get()
                chooseFolder(access)
            } catch { problem = error.localizedDescription }
        }
    }

    private func chooseFolder(_ access: FileAccess?) {
        do {
            try FileAccess.chooseFolder(access)
            folder = access
            folderUnavailable = false
            recent = []
            query = ""
            stats = nil
            changing.removeAll()
            filter = .reading
            refresh()
        } catch { problem = error.localizedDescription }
    }

    private func open(_ url: URL) { openBook(url, hit: nil) }

    private func openBook(_ url: URL, hit: LibraryMatch?) {
        guard !opening, !folderUnavailable else { return }
        result = hit
        connecting = false
        opening = true
        book?.flush()
        ReadingStore.open(file: FileAccess(url), folder: folder, completion: finishOpening)
    }

    private func saveCopy(deleting pages: ClosedRange<Int>) {
        guard !opening, let book else { return }
        opening = true
        savingCopy = true
        result = nil
        book.saveCopy(deleting: pages, completion: finishOpening)
    }

    private func finishOpening(_ result: Result<(ReadingStore, ReadingState), Error>) {
        opening = false
        defer { savingCopy = false }
        var notice: String?
        do {
            let (store, state) = try result.get()
            if savingCopy { notice = store.savedCopyMessage }
            if let hit = self.result, hit.book.id != store.id {
                throw ReadingError("PDF changed. Reopen it with Open PDF to update the library.")
            }
            let reader = try Book(store: store, state: state, destination: self.result?.page) { [error = $problem] in
                error.wrappedValue = $0.localizedDescription
            }
            showingStats = false
            book = reader
            store.remember(pages: reader.document.pageCount) { result in
                do {
                    try result.get()
                    if let notice { problem = notice }
                } catch { problem = (notice.map { $0 + " " } ?? "") + "Couldn’t update Recent books. \(error.localizedDescription)" }
            }
        } catch {
            problem = (notice.map { $0 + " " } ?? "") + error.localizedDescription
        }
    }
}

private struct StatsView: View {
    let folder: FileAccess?
    let showFinished: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var result: Result<ReadingReport, Error>?

    var body: some View {
        List {
            switch result {
            case .success(let report):
                Section {
                    LabeledContent("Today", value: report.today, format: .number)
                    LabeledContent("This week", value: report.week, format: .number)
                    LabeledContent("This month", value: report.month, format: .number)
                    LabeledContent("All time", value: report.total, format: .number)
                } header: {
                    Text("Pages read")
                } footer: {
                    Text("Each page counts once per day, even if you read it again.")
                }
                history(report.daily)
                Section("Reading days") {
                    LabeledContent("Current streak", value: report.streak, format: .number)
                    LabeledContent("Longest streak", value: report.longest, format: .number)
                    LabeledContent("Days read", value: report.days, format: .number)
                }
                Section("Books marked done") {
                    LabeledContent("This month", value: report.finishedMonth, format: .number)
                    LabeledContent("This year", value: report.finishedYear, format: .number)
                    LabeledContent("All time", value: report.finished, format: .number)
                    Button("View finished books", action: showFinished)
                }
            case .failure(let error):
                ContentUnavailableView {
                    Label("Couldn’t load stats", systemImage: "chart.bar")
                } description: {
                    Text(error.localizedDescription)
                } actions: {
                    Button("Try Again") { Task { await refresh() } }
                }
            case nil:
                ProgressView("Loading stats…").frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Stats")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            if phase == .active { await refresh() }
        }
        .refreshable { await refresh() }
    }

    private func history(_ daily: [ReadingReport.Day]) -> some View {
        let peak = daily.reduce(1) { max($0, $1.pages) }
        return Section("Pages in the last 7 days") {
            ForEach(daily, id: \.date) { day in
                HStack {
                    Text(day.date)
                    ProgressView(value: Double(day.pages), total: Double(peak)).tint(.scarlet)
                    Text(day.pages, format: .number)
                }
                .font(.subheadline.monospacedDigit())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(day.date)
                .accessibilityValue(day.pages == 1 ? "1 page" : "\(day.pages.formatted()) pages")
            }
        }
    }

    private func refresh() async {
        await withCheckedContinuation { continuation in
            ReadingStore.report(in: folder) {
                result = $0
                continuation.resume()
            }
        }
    }
}

private struct ReaderView: View {
    let book: Book
    let covered: Bool
    let saveCopy: (ClosedRange<Int>) -> Void
    let openCopy: (URL) -> Void
    @State var initialFind: String
    let close: () -> Void
    @State private var markup = false
    @State private var savedMarkup: URL?
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasSelection = false
    @State private var showingNotes = false
    @State private var tappedHighlight: Highlight?
    @State private var controlsVisible = UIDevice.current.userInterfaceIdiom != .phone
    @State private var searching = false
    @State private var addingBookmark = false
    @State private var label = ""
    @State private var jumping = false
    @State private var destination = ""
    @State private var canGoBack = false
    @State private var deleting = false
    @State private var confirmedPages: ClosedRange<Int>?

    var body: some View {
        let visible = scenePhase == .active && !covered && !book.saving && !showingNotes && !searching
            && tappedHighlight == nil && !addingBookmark && !jumping && !deleting && !markup && confirmedPages == nil
        let readingPage = visible ? book.page : nil
        VStack(spacing: 0) {
            if searching { FindInPDF(book: book, close: { searching = false; initialFind = "" }, query: initialFind) }
            DocumentView(canvas: book.canvas)
                .ignoresSafeArea(.container, edges: !searching && UIDevice.current.userInterfaceIdiom == .phone ? .vertical : [])
        }
            .onAppear { if !initialFind.isEmpty { searching = true } }
            .fullScreenCover(isPresented: $markup, onDismiss: {
                if let url = savedMarkup { savedMarkup = nil; openCopy(url) }
            }) {
                MarkupEditor(book: book) { url in
                    savedMarkup = url
                    markup = false
                }
            }
            .statusBarHidden(!controlsVisible)
            .toolbar(controlsVisible && !searching ? .visible : .hidden, for: .navigationBar, .bottomBar)
            .onReceive(book.canvas.pageTap) { mark in
                if let mark { tappedHighlight = mark }
                else if !searching && UIDevice.current.userInterfaceIdiom == .phone { controlsVisible.toggle() }
            }
            .task(id: readingPage) {
                if let readingPage { await book.recordIfSettled(readingPage) }
            }
            .navigationTitle(book.store.file.url.deletingPathExtension().lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button("Close", systemImage: "xmark", action: close)
                    Button("Back", systemImage: "arrow.uturn.backward", action: book.canvas.returnToReadingPosition)
                        .accessibilityHint("Return to your previous reading position")
                        .disabled(!canGoBack)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Find in PDF", systemImage: "magnifyingglass") { searching = true }
                        .keyboardShortcut("f", modifiers: .command)
                    if book.saving { ProgressView() }
                    else { Button("Bookmarks and Highlights", systemImage: "list.bullet") { showingNotes = true } }
                    Menu("PDF Actions", systemImage: "ellipsis.circle") {
                        Button("Draw & Redact…", systemImage: "pencil.and.outline") { markup = true }
                            .disabled(book.saving)
                        Button("Delete Pages…", systemImage: "trash") { deleting = true }
                            .disabled(book.saving)
                    }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    let bookmarked = book.state.bookmarks.contains { pageNumber($0.location) == book.page }
                    Button("Add Bookmark", systemImage: bookmarked ? "bookmark.fill" : "bookmark") {
                        label = ""
                        addingBookmark = true
                    }.disabled(book.saving)
                    Spacer()
                    Button("Previous Page", systemImage: "chevron.left") { book.jump(book.page - 1) }
                        .disabled(book.page == 1)
                    Button("\(book.page) / \(book.document.pageCount)") {
                        destination = ""
                        jumping = true
                    }.monospacedDigit().accessibilityLabel("Go to page. Page \(book.page) of \(book.document.pageCount)")
                    Button("Next Page", systemImage: "chevron.right") { book.jump(book.page + 1) }
                        .disabled(book.page == book.document.pageCount)
                    Spacer()
                    Button("Highlight Selection", systemImage: "highlighter", action: book.highlight)
                        .disabled(!hasSelection || book.saving).tint(.scarlet)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: book.canvas)) { _ in
                book.pageChanged()
            }
            .onReceive(book.canvas.$hasReturnPoint) { canGoBack = $0 }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewSelectionChanged, object: book.canvas)) { _ in
                hasSelection = book.canvas.currentSelection?.string?.isEmpty == false
                if hasSelection { controlsVisible = true }
            }
            .onChange(of: scenePhase) { before, phase in
                if phase != .active { book.flush() }
                if phase == .active && before != .active && book.store.folder != nil { book.update() }
            }
            .sheet(isPresented: $showingNotes) { NotesView(book: book) }
            .sheet(item: $tappedHighlight) { highlight in
                HighlightSheet(book: book, highlight: highlight)
            }
            .sheet(isPresented: $deleting, onDismiss: {
                if let pages = confirmedPages {
                    confirmedPages = nil
                    saveCopy(pages)
                }
            }) {
                DeletePagesView(first: String(book.page), last: String(book.page), count: book.document.pageCount) {
                    confirmedPages = $0
                }
            }
            .alert("Bookmark Page \(book.page)", isPresented: $addingBookmark) {
                TextField("Label (optional)", text: $label)
                Button("Save") { book.bookmark(label) }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Go to Page", isPresented: $jumping) {
                TextField("1–\(book.document.pageCount)", text: $destination).keyboardType(.numberPad)
                Button("Go") { if let number = Int(destination) { book.jump(number) } }
                    .disabled(!(1...book.document.pageCount).contains(Int(destination) ?? 0))
                Button("Cancel", role: .cancel) {}
            }
    }
}

private struct DeletePagesView: View {
    @State var first: String
    @State var last: String
    let count: Int
    let confirm: (ClosedRange<Int>) -> Void
    @Environment(\.dismiss) private var dismiss

    private var pages: ClosedRange<Int>? {
        guard let start = Int(first), let end = Int(last), start >= 1, start <= end, end <= count else { return nil }
        return start...end
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("First page") {
                        TextField("First page", text: $first).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Last page") {
                        TextField("Last page", text: $last).multilineTextAlignment(.trailing)
                    }
                } footer: {
                    if let pages {
                        if pages.count == count {
                            Text("Keep at least one page.").foregroundStyle(.red)
                        } else {
                            Text("Both pages are included. Use the same number twice to delete one page.")
                        }
                    } else {
                        Text("Enter pages 1–\(count) in ascending order.").foregroundStyle(.red)
                    }
                }
                .keyboardType(.numberPad)
                Section {
                    Button("Save Edited Copy") {
                        guard let pages, pages.count < count else { return }
                        confirm(pages)
                        dismiss()
                    }.disabled(pages == nil || pages?.count == count)
                } footer: {
                    Text("Oximiter will open a new PDF without these pages. The original PDF and its reading notes stay unchanged.")
                }
            }
            .navigationTitle("Delete Pages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

private struct MarkdownDocument: FileDocument {
    static let type = UTType(filenameExtension: "md") ?? .plainText
    static var readableContentTypes: [UTType] { [type] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct NotesView: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss
    @State private var pendingRemoval: String?
    @State private var editing: Highlight?
    @State private var query = ""
    @State private var preparing = false
    @State private var export: MarkdownDocument?
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        let marks = book.state.matching(query)
        let empty = marks.bookmarks.isEmpty && marks.highlights.isEmpty
        let filtered = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        NavigationStack {
            List {
                if empty && filtered { ContentUnavailableView.search(text: query) }
                Section {
                    if !filtered && marks.bookmarks.isEmpty { Text("Tap the bookmark button to save a page.").foregroundStyle(.secondary) }
                    ForEach(marks.bookmarks, id: \.record) { item in
                        row(item.label, location: item.location, record: item.record)
                    }
                } header: {
                    if !filtered || !marks.bookmarks.isEmpty { Text("Bookmarks") }
                }
                Section {
                    if !filtered && marks.highlights.isEmpty { Text("Select text, then tap the highlighter.").foregroundStyle(.secondary) }
                    ForEach(marks.highlights) { item in
                        VStack(alignment: .leading, spacing: 10) {
                            row(item.quote, location: item.start, record: item.record,
                                line: item.rects?.first, note: item.note)
                            Button(item.note == nil ? "Add Note" : "Edit Note", systemImage: "square.and.pencil") {
                                editing = item
                            }
                            .buttonStyle(.borderless)
                            .font(.subheadline)
                            .disabled(book.saving)
                        }
                    }
                } header: {
                    if !filtered || !marks.highlights.isEmpty { Text("Highlights") }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Text or page:12")
            .navigationTitle("Bookmarks & Highlights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(filtered ? "Export Matches as Markdown" : "Export Markdown", systemImage: "square.and.arrow.up") {
                        preparing = true
                        book.store.markdown(marks) { result in
                            preparing = false
                            switch result {
                            case .success(let data):
                                export = MarkdownDocument(data: data)
                                exporting = true
                            case .failure(let error): exportError = error.localizedDescription
                            }
                        }
                    }
                    .labelStyle(.iconOnly)
                    .disabled(empty || preparing || book.saving)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .fileExporter(isPresented: $exporting, document: export, contentType: MarkdownDocument.type,
                          defaultFilename: book.store.file.url.deletingPathExtension().lastPathComponent + " (marks).md") { result in
                export = nil
                if case .failure(let error) = result { exportError = error.localizedDescription }
            }
            .alert("Export failed", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(exportError ?? "") }
            .refreshable { book.update() }
            .sheet(item: $editing) { highlight in
                NoteEditor(book: book, highlight: highlight, text: highlight.note ?? "")
            }
            .alert("Remove this mark?", isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ), presenting: pendingRemoval) { record in
                Button("Remove", role: .destructive) { book.update([["remove", record]]) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes it from the reading database on all synced devices.")
            }
        }
    }

    private func row(_ text: String, location: String, record: String,
                     line: HighlightRect? = nil, note: String? = nil) -> some View {
        let page = pageNumber(location)
        return HStack {
            Button {
                if let page { book.jump(page, line: line) }
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(text).foregroundStyle(.primary)
                    if let note {
                        Label(note, systemImage: "note.text").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(page.map { "Page \($0)" } ?? location).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(page == nil || (page ?? 0) > book.document.pageCount)
            Button("Remove mark", systemImage: "xmark.circle") { pendingRemoval = record }
                .labelStyle(.iconOnly).foregroundStyle(.secondary).disabled(book.saving)
        }
        .buttonStyle(.borderless)
    }
}

private struct HighlightSheet: View {
    let book: Book
    let highlight: Highlight
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false

    var body: some View {
        if let note = highlight.note, !editing {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(note).textSelection(.enabled)
                        Divider()
                        Text(highlight.quote).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                .navigationTitle("Highlight note")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) { Button("Edit Note") { editing = true } }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        } else {
            NoteEditor(book: book, highlight: highlight, text: highlight.note ?? "")
        }
    }
}

private struct NoteEditor: View {
    let book: Book
    let highlight: Highlight
    @State var text: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var submitting = false
    @State private var removing = false
    @State private var problem: String?

    var body: some View {
        let changed = text != (highlight.note ?? "")
        NavigationStack {
            Form {
                Section {
                    Text(highlight.quote).lineLimit(2).foregroundStyle(.secondary)
                } footer: {
                    Text("Type your note or tap the microphone on the keyboard to dictate.")
                }
                Section {
                    TextEditor(text: $text)
                        .accessibilityLabel("Note")
                        .frame(minHeight: 150)
                        .focused($focused)
                        .disabled(submitting)
                }
                if highlight.note != nil {
                    Button("Remove Note", role: .destructive) { removing = true }
                        .disabled(book.saving)
                }
            }
            .navigationTitle(highlight.note == nil ? "Add Note" : "Edit Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(submitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if submitting { ProgressView() }
                    else { Button("Save") { save(text) }.disabled(!changed || book.saving) }
                }
            }
            .onAppear { focused = true }
            .alert("Remove this note?", isPresented: $removing) {
                Button("Remove Note", role: .destructive) { save("") }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The highlight will stay in the book.")
            }
            .alert("Couldn’t Save Note", isPresented: Binding(
                get: { problem != nil },
                set: { if !$0 { problem = nil } }
            )) {
                Button("OK") { focused = true }
            } message: { Text(problem ?? "") }
        }
        .interactiveDismissDisabled(changed || submitting)
    }

    private func save(_ value: String) {
        submitting = true
        book.update([["note", highlight.record, value]]) { result in
            submitting = false
            switch result {
            case .success: dismiss()
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }
}
