import Foundation
import SQLite3

/// SQLite 增量读取：每张表按 rowid 记录上次位置，只取新增行，避免整库重传
enum TatoTalkDBDelta {
    private static let marksKey = "tt_db_delta_marks"
    private static let lock = NSLock()

    static func readDelta(path: String, tables: [String], limitPerTable: Int = 500) -> (payload: [String: Any], marks: [String: Int])? {
        lock.lock(); defer { lock.unlock() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }
        var marks = (UserDefaults.standard.dictionary(forKey: marksKey) as? [String: Int]) ?? [:]
        var tablesOut: [String: Any] = [:]
        var changed: [String: Int] = [:]
        // 文件指纹（大小）：DB 被恢复/替换后变小 → 游标归零重新全量
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let curSize = Int(((attrs?[.size] as? NSNumber)?.int64Value) ?? 0)
        let sizeKey = path + "|__size"
        let prevSize = marks[sizeKey] ?? 0
        let resetAll = curSize > 0 && prevSize > 0 && curSize < prevSize
        for table in tables {
            let key = path + "|" + table
            let mark = resetAll ? 0 : (marks[key] ?? 0)
            let sql = "SELECT rowid, * FROM \"" + table + "\" WHERE rowid > ? ORDER BY rowid LIMIT \(max(1, limitPerTable))"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                continue
            }
            sqlite3_bind_int64(stmt, 1, Int64(mark))
            var rows: [[String: Any]] = []
            var maxRow: Int64 = Int64(mark)
            let colCount = Int(sqlite3_column_count(stmt))
            var names: [String] = []
            for i in 0..<colCount {
                if let c = sqlite3_column_name(stmt, Int32(i)) { names.append(String(cString: c)) } else { names.append("c\(i)") }
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                var row: [String: Any] = [:]
                for i in 0..<colCount {
                    let n = names[i]
                    switch sqlite3_column_type(stmt, Int32(i)) {
                    case SQLITE_INTEGER:
                        let v = sqlite3_column_int64(stmt, Int32(i))
                        row[n] = NSNumber(value: v)
                        if n == "rowid" && v > maxRow { maxRow = v }
                    case SQLITE_FLOAT:
                        row[n] = NSNumber(value: sqlite3_column_double(stmt, Int32(i)))
                    case SQLITE_TEXT:
                        if let c = sqlite3_column_text(stmt, Int32(i)) { row[n] = String(cString: c) } else { row[n] = "" }
                    case SQLITE_BLOB:
                        if let b = sqlite3_column_blob(stmt, Int32(i)) {
                            let len = Int(sqlite3_column_bytes(stmt, Int32(i)))
                            row[n] = Data(bytes: b, count: len).base64EncodedString()
                        } else { row[n] = "" }
                    default:
                        row[n] = NSNull()
                    }
                }
                rows.append(row)
            }
            sqlite3_finalize(stmt)
            if !rows.isEmpty {
                tablesOut[table] = rows
                marks[key] = Int(maxRow)
                changed[key] = Int(maxRow)
            }
        }
        guard !tablesOut.isEmpty else { return nil }
        if curSize > 0 { changed[sizeKey] = curSize }
        return (["db": (path as NSString).lastPathComponent, "path": path, "tables": tablesOut], changed)
    }

    /// 上传成功后才推进游标
    static func commit(marks: [String: Int]) {
        lock.lock(); defer { lock.unlock() }
        var old = (UserDefaults.standard.dictionary(forKey: marksKey) as? [String: Int]) ?? [:]
        for (k, v) in marks {
            if v > (old[k] ?? 0) { old[k] = v }
        }
        UserDefaults.standard.set(old, forKey: marksKey)
    }
}
