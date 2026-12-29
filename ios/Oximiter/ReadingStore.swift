import Foundation
import PDFKit

struct ReadingError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

func pageNumber(_ location: String?) -> Int? {
    guard let location else { return nil }
    let digits = location.hasPrefix("page:") ? location.dropFirst(5) : location.prefix { $0 != ":" }
    guard let page = Int(digits), page > 0 else { return nil }
    return page
}

struct Bookmark: Codable {
    let location: String
    let label: String
    let record: String
}

struct HighlightRect: Codable {
    let x, y, w, h: CGFloat
}

struct Highlight: Codable, Identifiable {
    let start, end, quote: String
    let note: String?
    let rects: [HighlightRect]?
    let record: String
    var id: String { record }
}

struct ReadingState: Codable {
    let position: String?
    var bookmarks: [Bookmark]
    var highlights: [Highlight]

    func matching(_ query: String) -> ReadingState {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return self }
        let prefix = text.hasPrefix("page:")
        let number = Int(prefix ? String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces) : text)
        func matches(_ location: String, _ value: String, end: String? = nil, note: String? = nil) -> Bool {
            if let number, number > 0 {
                if let first = pageNumber(location), first <= number,
                   number <= max(first, pageNumber(end) ?? first) { return true }
                if prefix { return false }
            }
            return value.lowercased().contains(text) || note?.lowercased().contains(text) == true
        }
        return ReadingState(position: position,
                            bookmarks: bookmarks.filter { matches($0.location, $0.label) },
                            highlights: highlights.filter { matches($0.start, $0.quote, end: $0.end, note: $0.note) })
    }
}

struct ReadingStats: Decodable {
    let today, week: Int
}

struct ReadingReport: Decodable {
    struct Day: Decodable {
        let date: String
        let pages: Int
    }

    let today, week, month, total: Int
    let days, streak, longest: Int
    let finished, finishedMonth, finishedYear: Int
    let daily: [Day]
}

struct Recent: Decodable, Identifiable {
    struct Entry: Decodable, Identifiable, Sendable {
        let path, id: String
        let pages: Int
        var url: URL { URL(fileURLWithPath: path) }
    }
    let book: Entry
    let page: Int
    var done: Bool
    var id: String { book.id }
    var url: URL { URL(fileURLWithPath: book.path) }
}

// A queued request must keep both grants alive even if the reader closes.
final class FileAccess: Sendable {
    let url: URL
    let shared: Bool
    private let scoped: Bool
    private static let folderKey = "databaseFolder"

    init(_ url: URL, shared: Bool = false) {
        self.shared = shared
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    static func chooseFolder(_ folder: FileAccess?) throws {
        let url = folder?.url
        guard let url else {
            UserDefaults.standard.removeObject(forKey: folderKey)
            return
        }
        let bookmark = try url.bookmarkData(options: .minimalBookmark)
        UserDefaults.standard.set(bookmark, forKey: folderKey)
        UserDefaults.standard.set(folder?.shared == true, forKey: "sharedBooks")
    }

    static func restoreFolder() throws -> FileAccess? {
        guard let data = UserDefaults.standard.data(forKey: folderKey) else { return nil }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
        let folder = FileAccess(url, shared: UserDefaults.standard.bool(forKey: "sharedBooks"))
        if stale { try chooseFolder(folder) }
        return folder
    }

    func containsBook(_ file: URL) -> Bool {
        shared && file.resolvingSymlinksInPath().path.hasPrefix(url.resolvingSymlinksInPath().path + "/")
    }

    func read<T>(_ operation: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { source in
            result = Result { try operation(source) }
        }
        guard let result else { throw error ?? CocoaError(.fileReadUnknown) as NSError }
        return try result.get()
    }

    // Security-scoped bookmarks are device-specific. Never put one in the
    // synced shelf or require a separate grant for each PDF under books/.
    func rememberAccess(id: String, folder: FileAccess?) throws {
        if folder?.containsBook(url) == true { return }
        let data = try url.bookmarkData(options: .minimalBookmark)
        UserDefaults.standard.set(data, forKey: "pdf.\(id)")
    }

    static func resolve(_ item: Recent.Entry, folder: FileAccess?) throws -> URL {
        if folder?.containsBook(item.url) == true {
            return item.url
        }
        guard let data = UserDefaults.standard.data(forKey: "pdf.\(item.id)") else { return item.url }
        var stale = false
        return try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
    }
}

struct ReadingStore: Sendable {
    let file: FileAccess
    let folder: FileAccess?

    let id: String

    private static let local = URL.applicationSupportDirectory.appending(path: "Oximiter", directoryHint: .isDirectory)
    private static let history = URL.applicationSupportDirectory.appending(path: "recent.json").path
    private static let io = DispatchQueue(label: "Oximiter.store", qos: .userInitiated)

    typealias OpenCompletion = @MainActor @Sendable (Result<(ReadingStore, ReadingState), Error>) -> Void

    // identify reads only the supplied PDF, not the reading database.
    static func identify(_ url: URL) throws -> String {
        let data = try Connection(local, shared: false).request(["identify", url.path(percentEncoded: false)])
        return String(decoding: data, as: UTF8.self)
    }

    static func open(file: FileAccess, folder: FileAccess?, completion: @escaping OpenCompletion) {
        enqueue(operation: {
            let id = try file.read(identify)
            let store = ReadingStore(file: file, folder: folder, id: id)
            return (store, try access(folder, writing: false) { try $0.state(id) })
        }, completion: completion)
    }

    var savedCopyMessage: String {
        let parent = file.url.deletingLastPathComponent()
        let location = parent.resolvingSymlinksInPath().path == URL.documentsDirectory.resolvingSymlinksInPath().path
            ? "in Files → On My iPhone → Oximiter"
            : "next to the original in “\(parent.lastPathComponent)”"
        return "Saved “\(file.url.lastPathComponent)” \(location)."
    }

    func saveCopy(deleting pages: ClosedRange<Int>, pageCount: Int, currentPage: Int,
                  completion: @escaping OpenCompletion) {
        // Don't hold the database's folder coordination while PDFKit rewrites
        // the file or while coordinating a sibling in that same folder.
        Self.enqueue(operation: {
            let copy = try makeCopy(deleting: pages, pageCount: pageCount)
            do {
                return try Self.access(folder, writing: true) { db in
                    try db.request(["remap", id, copy.id, String(pageCount), String(pages.lowerBound),
                                    String(pages.upperBound), String(currentPage)])
                    return (copy, try db.state(copy.id))
                }
            } catch {
                throw ReadingError("\(copy.savedCopyMessage) Couldn’t load the reading data. \(error.localizedDescription)")
            }
        }, completion: completion)
    }

    private func makeCopy(deleting pages: ClosedRange<Int>, pageCount: Int) throws -> ReadingStore {
        guard pages.lowerBound >= 1, pages.upperBound <= pageCount, pages.count < pageCount else {
            throw ReadingError("Choose a valid range and leave at least one page.")
        }
        let manager = FileManager.default
        let parent = folder?.containsBook(file.url) == true ? file.url.deletingLastPathComponent() : URL.documentsDirectory
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: parent, create: true)
        defer { try? manager.removeItem(at: staging) }
        let temporary = staging.appending(path: "edited.pdf")
        try file.read { source in
            guard try Self.identify(source) == id, let pdf = PDFDocument(url: source),
                  !pdf.isLocked, pdf.pageCount == pageCount else {
                throw ReadingError("The original PDF changed or is unavailable. Reopen it before editing.")
            }
            guard pdf.allowsDocumentAssembly else { throw ReadingError("This PDF doesn’t allow deleting pages.") }
            for page in pages.reversed() { pdf.removePage(at: page - 1) }
            guard pdf.write(to: temporary) else { throw ReadingError("Couldn’t write the edited PDF.") }
        }
        guard let check = PDFDocument(url: temporary), !check.isLocked, check.pageCount == pageCount - pages.count,
              check.page(at: 0) != nil, check.page(at: check.pageCount - 1) != nil else {
            throw ReadingError("Couldn’t verify the edited PDF.")
        }
        let editedID = try Self.identify(temporary)
        guard editedID != id else { throw ReadingError("The edited PDF is identical to the original.") }

        let stem = file.url.deletingPathExtension().lastPathComponent
        var destination = parent.appending(component: "\(stem) (edited).pdf")
        var number = 2
        while manager.fileExists(atPath: destination.path) {
            destination = parent.appending(component: "\(stem) (edited \(number)).pdf")
            number += 1
        }
        var error: NSError?
        var result: Result<FileAccess, Error>?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: [], error: &error) { output in
            result = Result {
                // moveItem fails rather than replacing a file created in the meantime.
                try manager.moveItem(at: temporary, to: output)
                return FileAccess(output)
            }
        }
        guard let result else { throw error ?? CocoaError(.fileWriteUnknown) as NSError }
        return ReadingStore(file: try result.get(), folder: folder, id: editedID)
    }

    func remember(pages: Int, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        Self.perform(folder, writing: folder?.shared == true, operation: { db in
            try file.rememberAccess(id: id, folder: folder)
            try db.request(["remember", Self.history, db.mode, file.url.path(percentEncoded: false), id, String(pages)])
        }, completion: completion)
    }

    static func catalog(in folder: FileAccess?) async throws -> [Recent.Entry] {
        try await withCheckedThrowingContinuation { continuation in
            perform(folder, writing: false, operation: { db in
                try JSONDecoder().decode([Recent.Entry].self, from: db.request(["catalog", history, db.mode]))
            }, completion: { continuation.resume(with: $0) })
        }
    }

    static func marks(in folder: FileAccess?, id: String, query: String) async throws -> ReadingState {
        try await withCheckedThrowingContinuation { continuation in
            perform(folder, writing: false, operation: { db in
                try JSONDecoder().decode(ReadingState.self, from: db.request(["document", "show", id, query]))
            }, completion: { continuation.resume(with: $0) })
        }
    }

    static func recent(in folder: FileAccess?,
                       completion: @escaping @MainActor (Result<([Recent], ReadingStats?), Error>) -> Void) {
        perform(folder, writing: false, operation: { db in
            let data = try db.request(["shelf", history, db.mode])
            let decoder = JSONDecoder()
            let recent = try decoder.decode([Recent].self, from: data)
            // An unavailable count shouldn't prevent opening a recent book.
            let stats = try? decoder.decode(ReadingStats.self, from: db.request(["stats"]))
            return (recent, stats)
        }, completion: completion)
    }

    static func setDone(_ done: Bool, id: String, in folder: FileAccess?,
                        completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        perform(folder, writing: true, operation: { db in
            try db.request(["set-done", id, String(done)])
        }, completion: completion)
    }

    static func report(in folder: FileAccess?,
                       completion: @escaping @MainActor (Result<ReadingReport, Error>) -> Void) {
        perform(folder, writing: false, operation: { db in
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(ReadingReport.self, from: db.request(["report"]))
        }, completion: completion)
    }

    static func connect(_ folder: FileAccess, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        perform(folder, writing: true, operation: { db in
            try db.request(["connect", local.path, history])
        }, completion: completion)
    }

    func load(after edits: [[String]] = [], completion: @escaping @MainActor (Result<ReadingState, Error>) -> Void) {
        Self.perform(folder, writing: !edits.isEmpty, operation: { db in
            for edit in edits {
                try db.request(["document", edit[0], id] + Array(edit.dropFirst()))
            }
            return try db.state(id)
        }, completion: completion)
    }

    func markdown(_ marks: ReadingState, completion: @escaping @MainActor (Result<Data, Error>) -> Void) {
        Self.enqueue(operation: {
            let json = try JSONEncoder().encode(marks)
            return try Connection(Self.local, shared: false).request([
                "format-marks", file.url.lastPathComponent, String(decoding: json, as: UTF8.self)
            ])
        }, completion: completion)
    }

    func save(page: Int, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        Self.perform(folder, writing: true, operation: { db in
            try db.request(["document", "position", id, "page:\(page)"])
        }, completion: completion)
    }

    func recordRead(page: Int, completion: @escaping @MainActor (Result<Void, Error>) -> Void) {
        Self.perform(folder, writing: true, operation: { db in
            try db.request(["read-page", id, String(page)])
        }, completion: completion)
    }

    private static func perform<T: Sendable>(_ folder: FileAccess?, writing: Bool,
        operation: @escaping @Sendable (Connection) throws -> T,
        completion: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        enqueue(operation: { try access(folder, writing: writing, operation: operation) }, completion: completion)
    }

    private static func access<T>(_ folder: FileAccess?, writing: Bool,
                                  operation: (Connection) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: URL.applicationSupportDirectory, withIntermediateDirectories: true)
        guard let folder else { return try operation(Connection(local, shared: false)) }
        var error: NSError?
        var coordinated: Result<T, Error>?
        func run(_ url: URL) {
            let root = folder.shared ? url.appending(path: "Oximiter", directoryHint: .isDirectory) : url
            coordinated = Result { try operation(Connection(root, shared: folder.shared)) }
        }
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: folder.url, options: .forMerging, error: &error, byAccessor: run)
        } else {
            coordinator.coordinate(readingItemAt: folder.url, options: .withoutChanges, error: &error, byAccessor: run)
        }
        guard let coordinated else { throw error ?? CocoaError(.fileReadUnknown) as NSError }
        return try coordinated.get()
    }

    private static func enqueue<T: Sendable>(operation: @escaping @Sendable () throws -> T,
        completion: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        io.async {
            let result = Result { try autoreleasepool(invoking: operation) }
            DispatchQueue.main.async { completion(result) }
        }
    }
}

private struct Connection {
    let mode: String
    let database: Data

    init(_ url: URL, shared: Bool) {
        mode = shared ? "shared" : "local"
        database = Data(url.resolvingSymlinksInPath().path.utf8)
    }

    func state(_ id: String) throws -> ReadingState {
        let data = try request(["document", "show", id])
        var state = try JSONDecoder().decode(ReadingState.self, from: data)
        state.bookmarks.sort { (pageNumber($0.location) ?? .max) < (pageNumber($1.location) ?? .max) }
        state.highlights.sort { (pageNumber($0.start) ?? .max) < (pageNumber($1.start) ?? .max) }
        return state
    }

    @discardableResult
    func request(_ argv: [String]) throws -> Data {
        let input = try JSONEncoder().encode(argv)
        let reading = argv[0] == "shelf" || argv[0] == "catalog" || argv[0] == "report" || argv[0] == "format-marks"
            || (argv[0] == "document" && argv[1] == "show")
        var output = Data(count: reading ? 4096 : 64)
        while true {
            let size = database.withUnsafeBytes { db in
                input.withUnsafeBytes { args in
                    output.withUnsafeMutableBytes { buffer in
                        oximiter_request(db.bindMemory(to: UInt8.self).baseAddress, db.count,
                                         args.bindMemory(to: UInt8.self).baseAddress, args.count,
                                         buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
                    }
                }
            }
            guard size >= 0 else {
                throw ReadingError(size == -2
                    ? "Can’t access the PDF or database. Check that the files are downloaded and the folder is writable."
                    : "The database contains an invalid record or the request was rejected.")
            }
            if size <= output.count {
                output.count = Int(size)
                return output
            }
            output.count = Int(size)
        }
    }
}
