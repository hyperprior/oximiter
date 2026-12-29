// Disposable local search data, never part of the synchronized reading state.
#include "index.h"
#include <fcntl.h>
#include <pthread.h>
#include <sqlite3.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// One connection per open reader. SQLite serializes calls; the worker holds no
// database locks during PDF extraction. Its descriptor outlives the reader.
typedef struct {
    sqlite3 *db;
    sqlite3_stmt *lookup;
    int fd;
    uint64_t length;
    uint32_t pages;
    uint32_t start;
    atomic_uint demand;
    atomic_bool running, cancelled;
    atomic_uint refs;
} Index;

static void release(Index *ix) {
    if (atomic_fetch_sub(&ix->refs, 1) != 1) return;
    sqlite3_finalize(ix->lookup);
    sqlite3_close(ix->db);
    if (ix->fd >= 0) close(ix->fd);
    free(ix);
}

void ox_pdf_index_close(uint64_t handle) {
    Index *ix = (Index *)(uintptr_t)handle;
    if (!ix) return;
    atomic_store(&ix->cancelled, true);
    release(ix);
}

static int fold_ascii(char *bytes, size_t n) {
    for (size_t i = 0; i < n; i++) if ((unsigned char)bytes[i] >= 128) return 0;
    for (size_t i = 0; i < n; i++) {
        if (bytes[i] >= 'A' && bytes[i] <= 'Z') bytes[i] += 'a' - 'A';
    }
    return 1;
}

static int store(Index *ix, sqlite3_stmt *insert, uint32_t first, PageText *text, unsigned count) {
    for (unsigned i = 0; i < count; i++) if (!text[i].bytes) return 0;
    if (sqlite3_exec(ix->db, "BEGIN IMMEDIATE", NULL, NULL, NULL) != SQLITE_OK) return 0;
    int ok = 1;
    for (unsigned i = 0; ok && i < count; i++) {
        int ascii = fold_ascii(text[i].bytes, text[i].length);
        ok = sqlite3_bind_int64(insert, 1, first + i) == SQLITE_OK &&
             sqlite3_bind_blob64(insert, 2, text[i].bytes, text[i].length, SQLITE_STATIC) == SQLITE_OK &&
             sqlite3_bind_int(insert, 3, ascii) == SQLITE_OK && sqlite3_step(insert) == SQLITE_DONE;
        sqlite3_reset(insert);
        sqlite3_clear_bindings(insert);
    }
    if (ok && sqlite3_exec(ix->db, "COMMIT", NULL, NULL, NULL) == SQLITE_OK) return 1;
    sqlite3_exec(ix->db, "ROLLBACK", NULL, NULL, NULL);
    return 0;
}

static void *build(void *arg) {
    Index *ix = arg;
    sqlite3_stmt *has = NULL, *insert = NULL;
    if (sqlite3_prepare_v2(ix->db, "SELECT 1 FROM pages WHERE n=?", -1, &has, NULL) != SQLITE_OK ||
        sqlite3_prepare_v2(ix->db, "INSERT OR IGNORE INTO pages VALUES (?,?,?)", -1, &insert, NULL) != SQLITE_OK) goto done;
    // Follow the reader's scan order from the current page, wrapping once.
    // A new query can demand an earlier batch without skipping a hole.
    uint64_t batches = ((uint64_t)ix->pages + INDEX_BATCH - 1) / INDEX_BATCH;
    for (uint64_t i = 0; i < batches && !atomic_load(&ix->cancelled);) {
        uint32_t next = 1 + ((ix->start + i) % batches) * INDEX_BATCH;
        uint32_t wanted = atomic_exchange(&ix->demand, 0);
        uint32_t first = wanted ? 1 + (wanted - 1) / INDEX_BATCH * INDEX_BATCH : next;
        if (first == next) i++;
        sqlite3_bind_int64(has, 1, first);
        int rc = sqlite3_step(has);
        sqlite3_reset(has);
        if (rc == SQLITE_ROW) continue;
        if (rc != SQLITE_DONE) break;
        unsigned count = ix->pages - first + 1;
        if (count > INDEX_BATCH) count = INDEX_BATCH;
        PageText text[INDEX_BATCH] = {0};
        ox_extract_batch(ix->fd, ix->length, first, count, text, &ix->cancelled);
        int ok = !atomic_load(&ix->cancelled) && store(ix, insert, first, text, count);
        for (unsigned i = 0; i < count; i++) free(text[i].bytes);
        if (!ok) break;
    }
done:
    sqlite3_finalize(has);
    sqlite3_finalize(insert);
    atomic_store(&ix->running, false);
    release(ix);
    return NULL;
}

uint64_t ox_pdf_index(int32_t fd, uint64_t length, uint32_t pages, uint32_t start, const char *path, size_t size) {
    if (!size || path[size - 1]) return 0;
    // Extracted text may be private even if the cache parent is world-readable.
    int file = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (file < 0) return 0;
    close(file);
    Index *ix = calloc(1, sizeof(*ix));
    if (!ix) return 0;
    atomic_init(&ix->refs, 1);
    ix->fd = -1;
    int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW;
    if (sqlite3_open_v2(path, &ix->db, flags, NULL) != SQLITE_OK ||
        sqlite3_exec(ix->db, "PRAGMA cache_size=-512; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"
            "CREATE TABLE IF NOT EXISTS pages(n INTEGER PRIMARY KEY, body BLOB NOT NULL, ascii INTEGER NOT NULL)",
            NULL, NULL, NULL) != SQLITE_OK ||
        sqlite3_prepare_v2(ix->db, "SELECT n,body,ascii FROM pages WHERE n>=? AND n<? ORDER BY n", -1, &ix->lookup, NULL) != SQLITE_OK) {
        release(ix);
        return 0;
    }
    ix->fd = dup(fd);
    ix->length = length;
    ix->pages = pages;
    ix->start = (start - 1) / INDEX_BATCH;
    atomic_init(&ix->demand, 0);
    atomic_init(&ix->cancelled, false);
    atomic_init(&ix->running, true);
    pthread_t worker;
    atomic_fetch_add(&ix->refs, 1);
    if (ix->fd < 0 || pthread_create(&worker, NULL, build, ix) != 0) {
        atomic_store(&ix->running, false);
        release(ix);
    } else pthread_detach(worker);
    return (uintptr_t)ix;
}

// Positive: contiguous pages read. Zero: a requested batch is in flight.
// Negative: bypass an unavailable cache and use the native document directly.
int32_t ox_pdf_indexed(uint64_t handle, uint64_t doc, uint32_t first, const char *query,
                       size_t length, uint64_t *hits, size_t pages) {
    Index *ix = (Index *)(uintptr_t)handle;
    if (!ix || length <= 1) return -1;
    char folded[256];
    size_t n = length - 1;
    int ascii = n <= sizeof(folded) && fold_ascii(memcpy(folded, query, n), n);
    sqlite3_stmt *stmt = ix->lookup;
    sqlite3_bind_int64(stmt, 1, first);
    sqlite3_bind_int64(stmt, 2, (sqlite3_int64)first + pages);
    int count = 0, rc;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        if (sqlite3_column_int64(stmt, 0) != first + count) break;
        const char *text = sqlite3_column_blob(stmt, 1);
        int len = sqlite3_column_bytes(stmt, 1);
        uint64_t matches = 0;
        if (len && ascii && sqlite3_column_int(stmt, 2)) {
            const char *end = text + len;
            while ((text = memmem(text, end - text, folded, n))) {
                matches++;
                text += n;
            }
#ifndef __APPLE__
            // Poppler owns word layout and may combine/split glyphs differently.
            if (matches) matches = ox_pdf_find(doc, first + count, (const uint8_t *)query, length, NULL, 0);
#endif
        } else if (len) {
            matches = ox_unicode_hits(doc, first + count, text, len, query, length);
        }
        hits[count++] = matches;
    }
    sqlite3_reset(stmt);
    if (count) return count;
    if ((rc != SQLITE_DONE && rc != SQLITE_ROW) || !atomic_load(&ix->running)) return -1;
    atomic_store(&ix->demand, first);
    return 0;
}
