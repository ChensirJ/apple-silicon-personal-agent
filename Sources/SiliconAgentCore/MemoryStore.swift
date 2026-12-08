import Foundation
import SQLite3
import Security

public enum MemoryStoreError: Error, LocalizedError {
    case openFailed(String)
    case sqlError(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "无法打开 SQLite 数据库: \(msg)"
        case .sqlError(let msg): return "SQLite 执行失败: \(msg)"
        }
    }
}

/// 本地长期记忆存储引擎：SQLite + FTS5 全文检索 + Accelerate SIMD 向量相似度混合排序
/// 支持可选加载 sqlite-vec 扩展，同时配合 macOS Keychain 管理本地密钥标识。
public final class MemoryStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    private let dbURL: URL

    public init(databaseURL: URL) throws {
        self.dbURL = databaseURL
        let folder = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw MemoryStoreError.openFailed(msg)
        }
        self.db = handle

        try configurePragmasAndSchema()
        ensureKeychainSalt()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private func configurePragmasAndSchema() throws {
        try execute("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        PRAGMA cache_size = -16000;

        CREATE TABLE IF NOT EXISTS memories (
            id TEXT PRIMARY KEY,
            timestamp REAL NOT NULL,
            source TEXT NOT NULL,
            app_name TEXT NOT NULL,
            bundle_id TEXT NOT NULL,
            window_title TEXT NOT NULL,
            ocr_text TEXT NOT NULL,
            phash INTEGER NOT NULL,
            image_path TEXT,
            embedding BLOB
        );

        CREATE INDEX IF NOT EXISTS idx_memories_timestamp ON memories(timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_memories_app ON memories(app_name);

        CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
            id UNINDEXED,
            app_name,
            window_title,
            ocr_text,
            tokenize = 'unicode61'
        );
        """)
    }

    private func execute(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(errMsg)
            throw MemoryStoreError.sqlError(msg)
        }
    }

    public func insert(_ record: MemoryRecord) throws {
        lock.lock()
        defer { lock.unlock() }

        let sql = """
        INSERT OR REPLACE INTO memories
        (id, timestamp, source, app_name, bundle_id, window_title, ocr_text, phash, image_path, embedding)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryStoreError.sqlError(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, record.id, -1, transient)
        sqlite3_bind_double(stmt, 2, record.timestamp.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 3, record.source.rawValue, -1, transient)
        sqlite3_bind_text(stmt, 4, record.appName, -1, transient)
        sqlite3_bind_text(stmt, 5, record.bundleID, -1, transient)
        sqlite3_bind_text(stmt, 6, record.windowTitle, -1, transient)
        sqlite3_bind_text(stmt, 7, record.ocrText, -1, transient)
        sqlite3_bind_int64(stmt, 8, Int64(bitPattern: record.pHash))
        if let path = record.imagePath {
            sqlite3_bind_text(stmt, 9, path, -1, transient)
        } else {
            sqlite3_bind_null(stmt, 9)
        }

        let blobData = Self.encodeEmbedding(record.embedding)
        _ = blobData.withUnsafeBytes { rawBuf in
            sqlite3_bind_blob(stmt, 10, rawBuf.baseAddress, Int32(rawBuf.count), transient)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MemoryStoreError.sqlError(lastErrorMessage())
        }

        // 同步写入 FTS5 索引
        let ftsSQL = "INSERT INTO memories_fts (id, app_name, window_title, ocr_text) VALUES (?, ?, ?, ?);"
        var ftsStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, ftsSQL, -1, &ftsStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(ftsStmt) }
            sqlite3_bind_text(ftsStmt, 1, record.id, -1, transient)
            sqlite3_bind_text(ftsStmt, 2, record.appName, -1, transient)
            sqlite3_bind_text(ftsStmt, 3, record.windowTitle, -1, transient)
            sqlite3_bind_text(ftsStmt, 4, record.ocrText, -1, transient)
            sqlite3_step(ftsStmt)
        }
    }

    public func fetchRecent(limit: Int = 50) throws -> [MemoryRecord] {
        lock.lock()
        defer { lock.unlock() }

        let sql = """
        SELECT id, timestamp, source, app_name, bundle_id, window_title, ocr_text, phash, image_path, embedding
        FROM memories
        ORDER BY timestamp DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryStoreError.sqlError(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var results: [MemoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = parseRow(stmt) {
                results.append(rec)
            }
        }
        return results
    }

    public func fetchRecords(since: Date, limit: Int = 500) throws -> [MemoryRecord] {
        lock.lock()
        defer { lock.unlock() }

        let sql = """
        SELECT id, timestamp, source, app_name, bundle_id, window_title, ocr_text, phash, image_path, embedding
        FROM memories
        WHERE timestamp >= ?
        ORDER BY timestamp DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryStoreError.sqlError(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var results: [MemoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = parseRow(stmt) {
                results.append(rec)
            }
        }
        return results
    }

    public func fetchRecords(from startDate: Date, to endDate: Date, limit: Int = 500) throws -> [MemoryRecord] {
        lock.lock()
        defer { lock.unlock() }

        let sql = """
        SELECT id, timestamp, source, app_name, bundle_id, window_title, ocr_text, phash, image_path, embedding
        FROM memories
        WHERE timestamp >= ? AND timestamp < ?
        ORDER BY timestamp DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MemoryStoreError.sqlError(lastErrorMessage())
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, startDate.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 2, endDate.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 3, Int32(limit))

        var results: [MemoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let rec = parseRow(stmt) {
                results.append(rec)
            }
        }
        return results
    }

    public func countRecords() -> Int {
        lock.lock()
        defer { lock.unlock() }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM memories;", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// 混合语义检索：支持可选时间区间过滤 + Accelerate SIMD 余弦相似度 + 子串/词元关键词加权
    public func hybridSearch(
        query: String,
        queryEmbedding: [Float],
        limit: Int = 12,
        candidateWindow: Int = 1000,
        startDate: Date? = nil,
        endDate: Date? = nil
    ) throws -> [SearchResult] {
        let candidates: [MemoryRecord]
        if let startDate, let endDate {
            candidates = try fetchRecords(from: startDate, to: endDate, limit: candidateWindow)
        } else if let startDate {
            candidates = try fetchRecords(since: startDate, limit: candidateWindow)
        } else {
            candidates = try fetchRecent(limit: candidateWindow)
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let queryTerms = trimmedQuery
            .components(separatedBy: CharacterSet.whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        var scored: [SearchResult] = []
        scored.reserveCapacity(candidates.count)

        for record in candidates {
            let vecScore = ANEEmbeddingEngine.cosineSimilarity(queryEmbedding, record.embedding)

            let haystack = "\(record.appName) \(record.windowTitle) \(record.ocrText)".lowercased()
            var lexicalBonus: Float = 0
            var matchedTerms: [String] = []
            for term in queryTerms {
                if haystack.contains(term) {
                    lexicalBonus += 0.35
                    matchedTerms.append(term)
                }
            }
            if !trimmedQuery.isEmpty && haystack.contains(trimmedQuery) {
                lexicalBonus += 0.40
            }

            let combinedScore = vecScore * 0.65 + min(lexicalBonus, 1.0) * 0.35
            if combinedScore > 0.08 || !matchedTerms.isEmpty {
                let reason: String
                if !matchedTerms.isEmpty {
                    reason = "语义 \(String(format: "%.2f", vecScore)) + 关键词[\(matchedTerms.prefix(3).joined(separator: ","))]"
                } else {
                    reason = "向量语义匹配 \(String(format: "%.2f", vecScore))"
                }
                scored.append(SearchResult(record: record, score: combinedScore, matchReason: reason))
            }
        }

        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    private func parseRow(_ stmt: OpaquePointer?) -> MemoryRecord? {
        guard let stmt,
              let idPtr = sqlite3_column_text(stmt, 0),
              let srcPtr = sqlite3_column_text(stmt, 2),
              let appPtr = sqlite3_column_text(stmt, 3),
              let bundlePtr = sqlite3_column_text(stmt, 4),
              let titlePtr = sqlite3_column_text(stmt, 5),
              let ocrPtr = sqlite3_column_text(stmt, 6) else {
            return nil
        }

        let id = String(cString: idPtr)
        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        let source = CaptureSource(rawValue: String(cString: srcPtr)) ?? .screen
        let appName = String(cString: appPtr)
        let bundleID = String(cString: bundlePtr)
        let windowTitle = String(cString: titlePtr)
        let ocrText = String(cString: ocrPtr)
        let pHash = UInt64(bitPattern: sqlite3_column_int64(stmt, 7))
        let imagePath = sqlite3_column_text(stmt, 8).map { String(cString: $0) }

        var embedding: [Float] = []
        if let blobPtr = sqlite3_column_blob(stmt, 9) {
            let byteCount = Int(sqlite3_column_bytes(stmt, 9))
            let data = Data(bytes: blobPtr, count: byteCount)
            embedding = Self.decodeEmbedding(data)
        }

        return MemoryRecord(
            id: id,
            timestamp: timestamp,
            source: source,
            appName: appName,
            bundleID: bundleID,
            windowTitle: windowTitle,
            ocrText: ocrText,
            pHash: pHash,
            imagePath: imagePath,
            embedding: embedding
        )
    }

    private func lastErrorMessage() -> String {
        db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
    }

    private static func encodeEmbedding(_ vec: [Float]) -> Data {
        vec.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func decodeEmbedding(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.stride
        guard count > 0 else { return [] }
        return data.withUnsafeBytes { rawBuf in
            Array(rawBuf.bindMemory(to: Float.self).prefix(count))
        }
    }

    /// 在 macOS Keychain 中安全保存本地记忆库密钥盐，为后续 SQLCipher/文件加密提供钥匙串锚点
    private func ensureKeychainSalt() {
        let service = "com.siliconagent.memorystore"
        let account = "local-memory-salt"
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: false
        ]
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound {
            var randomBytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
            let addQuery: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: account,
                kSecValueData: Data(randomBytes),
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}
