// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Darwin
import Foundation
import SQLite3

/// Reads Google Antigravity session transcripts (`transcript.jsonl`) under
/// `~/.gemini/antigravity*/brain/<session>/.system_generated/logs/`. Only step
/// metadata, model identifiers, timestamps and token counts are extracted;
/// prompts, replies, thinking chains and tool outputs are skipped in place.
struct AntigravityReader: AgentHarnessReader {
    var provider: AgentProvider { .antigravity }

    func parse(_ line: Data, state: inout AgentLogState, now: Date) -> [AgentLogEntry] {
        guard let envelope = AgentLogObject(line),
              let type = envelope.string("type", maxBytes: 64) else { return [] }
        let parsedDate = envelope.string("created_at", maxBytes: 64).flatMap(AgentTimestamp.parse)
        let date = parsedDate ?? now

        switch type {
        case "USER_INPUT":
            var entries: [AgentLogEntry] = []
            if state.turnOpen {
                entries.append(.turnEnded(date, completed: false, duration: nil))
            }
            state.turnOpen = true
            entries.append(.turnBegan(date))
            if !state.model.isEmpty || !state.project.isEmpty {
                entries.append(.turnContext(model: state.model, project: state.project))
            }
            return entries

        case "PLANNER_RESPONSE":
            let rawModel = envelope.string("model", maxBytes: 256) ?? ""
            let model = rawModel.hasPrefix("<") ? "" : AgentLogParser.native(rawModel)
            if !model.isEmpty { state.model = model }
            let activeModel = model.isEmpty ? state.model : model
            let tokens = Self.tokens(from: envelope)
            let usage = Self.usageEntry(tokens: tokens, envelope: envelope, model: activeModel,
                                        date: date, hasEventTimestamp: parsedDate != nil, state: state)
            let status = envelope.string("status", maxBytes: 64) ?? ""
            let keepsWorking = envelope.hasItems("tool_calls") || status == "RUNNING" || status == "PENDING"
            var entries: [AgentLogEntry] = []
            if keepsWorking {
                entries.append(state.turnOpen ? .turnActive(date) : .turnBegan(date))
                state.turnOpen = true
                if !state.model.isEmpty || !state.project.isEmpty {
                    entries.append(.turnContext(model: state.model, project: state.project))
                }
                if let usage { entries.append(usage) }
            } else {
                if let usage { entries.append(usage) }
                if state.turnOpen {
                    let failed = status == "ERROR" || status == "CANCELED" || status == "CANCELLED"
                    entries.append(.turnEnded(date, completed: !failed, duration: nil))
                    state.turnOpen = false
                }
            }
            return entries

        case "CHECKPOINT":
            let rawModel = envelope.string("model", maxBytes: 256) ?? ""
            let model = rawModel.hasPrefix("<") ? "" : AgentLogParser.native(rawModel)
            if !model.isEmpty { state.model = model }
            let activeModel = model.isEmpty ? state.model : model
            let tokens = Self.tokens(from: envelope)
            var entries: [AgentLogEntry] = []
            if state.turnOpen { entries.append(.turnActive(date)) }
            if let usage = Self.usageEntry(tokens: tokens, envelope: envelope, model: activeModel,
                                           date: date, hasEventTimestamp: parsedDate != nil, state: state) {
                entries.append(usage)
            }
            return entries

        case "ERROR_MESSAGE":
            guard state.turnOpen else { return [] }
            state.turnOpen = false
            return [.turnEnded(date, completed: false, duration: nil)]

        case "GENERIC", "SYSTEM_MESSAGE":
            guard state.turnOpen else { return [] }
            return [.turnActive(date)]

        default:
            return []
        }
    }

    private static func tokens(from envelope: AgentLogObject) -> AgentTokens {
        func count(_ field: String) -> Int {
            min(envelope.unsignedInteger(field) ?? 0, 1_000_000_000_000)
        }
        // Antigravity logs uncached input separately from cache_read_tokens,
        // and output_tokens already includes thinking tokens.
        let output = count("output_tokens")
        let thinking = envelope.unsignedInteger("thinking_tokens") ?? envelope.unsignedInteger("reasoning_tokens") ?? 0
        let cacheWrite = envelope.unsignedInteger("cache_creation_tokens") ?? envelope.unsignedInteger("cache_write_tokens") ?? 0
        return AgentTokens(input: count("input_tokens"),
                           cacheWrite: min(cacheWrite, 1_000_000_000_000),
                           cacheRead: count("cache_read_tokens"),
                           output: output,
                           reasoning: min(min(thinking, 1_000_000_000_000), output))
    }

    private static func usageEntry(tokens: AgentTokens, envelope: AgentLogObject, model: String,
                                   date: Date, hasEventTimestamp: Bool, state: AgentLogState) -> AgentLogEntry? {
        guard tokens.total > 0 else { return nil }
        var billable = AgentBillable(tokens: tokens)
        billable.hasEventTimestamp = hasEventTimestamp
        let priced = AgentPricing.cost(billable, model: model, at: hasEventTimestamp ? date : nil)
        let key: String
        if let step = envelope.unsignedInteger("step_index") {
            key = "antigravity:\(state.session):\(step)"
        } else {
            key = "antigravity:\(state.session):\(date.timeIntervalSince1970)"
        }
        let record = AgentUsageRecord(provider: .antigravity, date: date, model: model, project: state.project,
                                      session: state.session, tokens: tokens, cost: priced.cost, savings: priced.savings)
        return .usage(key: key, record: record, billable: billable)
    }

    /// Extracts the session ID from `<root>/<session>/.system_generated/logs/transcript.jsonl`,
    /// resolves the workspace project name from the sibling `conversation_summaries.db`,
    /// and returns the parent session's transcript path when this session is a subagent.
    @discardableResult
    static func adopt(path: String, into state: inout AgentLogState) -> String? {
        guard let location = transcriptLocation(for: path) else { return nil }
        if state.session.isEmpty { state.session = AgentLogParser.native(location.session) }
        guard let meta = AntigravitySessionMetadata.lookup(appDataDirectory: location.appDataDirectory,
                                                           session: location.session) else { return nil }
        if state.project.isEmpty, !meta.project.isEmpty { state.project = meta.project }
        guard !meta.parentSession.isEmpty, meta.parentSession != location.session else { return nil }
        return location.brainRoot
            .appending(path: meta.parentSession, directoryHint: .isDirectory)
            .appending(path: ".system_generated/logs/transcript.jsonl", directoryHint: .notDirectory)
            .path
    }

    /// Returns the parent session's transcript path when `path` belongs to a subagent.
    static func parent(of path: String) -> String? {
        guard let location = transcriptLocation(for: path),
              let meta = AntigravitySessionMetadata.lookup(appDataDirectory: location.appDataDirectory,
                                                           session: location.session),
              !meta.parentSession.isEmpty, meta.parentSession != location.session else { return nil }
        return location.brainRoot
            .appending(path: meta.parentSession, directoryHint: .isDirectory)
            .appending(path: ".system_generated/logs/transcript.jsonl", directoryHint: .notDirectory)
            .path
    }

    private struct TranscriptLocation {
        let session: String
        let brainRoot: URL
        let appDataDirectory: URL
    }

    private static func transcriptLocation(for path: String) -> TranscriptLocation? {
        let file = URL(fileURLWithPath: path, isDirectory: false)
        guard file.lastPathComponent == "transcript.jsonl" else { return nil }
        let logs = file.deletingLastPathComponent()
        guard logs.lastPathComponent == "logs" else { return nil }
        let generated = logs.deletingLastPathComponent()
        guard generated.lastPathComponent == ".system_generated" else { return nil }
        let sessionDirectory = generated.deletingLastPathComponent()
        let session = sessionDirectory.lastPathComponent
        guard !session.isEmpty, !session.hasPrefix(".") else { return nil }
        let brainRoot = sessionDirectory.deletingLastPathComponent()
        let appDataDirectory = brainRoot.deletingLastPathComponent()
        return TranscriptLocation(session: session, brainRoot: brainRoot, appDataDirectory: appDataDirectory)
    }
}

/// Read-only lookup of workspace folder names and parent conversation links from
/// Antigravity's `conversation_summaries.db`. Only `conversation_id`,
/// `workspace_uris` and `parent_conversation_id` are read; titles, previews and
/// search indexes are never queried.
enum AntigravitySessionMetadata {
    struct Entry: Equatable {
        let project: String
        let parentSession: String
    }

    private struct Stamp: Equatable {
        let dbModified: Date
        let dbSize: Int64
        let walModified: Date?
        let walSize: Int64?
    }

    private struct Cached {
        let stamp: Stamp
        let entries: [String: Entry]
    }

    private static let lock = NSLock()
    private static var cache: [String: Cached] = [:]

    static func lookup(appDataDirectory: URL, session: String) -> Entry? {
        guard !session.isEmpty else { return nil }
        let dbPath = appDataDirectory.appending(path: "conversation_summaries.db", directoryHint: .notDirectory).path
        guard let stamp = stamp(for: dbPath) else { return nil }
        let previous = lock.withLock { cache[dbPath] }
        if let previous, previous.stamp == stamp {
            return previous.entries[session]
        }
        // When no WAL, shared-memory or rollback journal exists beside the database,
        // read it via SQLite's immutable URI mode so a cleanly-closed WAL database
        // neither fails with SQLITE_CANTOPEN nor creates -shm/-wal files on disk.
        let cleanClosed = (stamp.walSize ?? 0) == 0
            && fileStamp(dbPath + "-shm") == nil
            && fileStamp(dbPath + "-journal") == nil
        if cleanClosed,
           let entries = load(from: immutableURI(for: dbPath),
                              flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX) {
            lock.withLock { cache[dbPath] = Cached(stamp: stamp, entries: entries) }
            return entries[session]
        }
        if let entries = load(from: dbPath, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX) {
            lock.withLock { cache[dbPath] = Cached(stamp: stamp, entries: entries) }
            return entries[session]
        }
        if !cleanClosed,
           let entries = load(from: immutableURI(for: dbPath),
                              flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX) {
            if (stamp.walSize ?? 0) == 0 {
                lock.withLock { cache[dbPath] = Cached(stamp: stamp, entries: entries) }
            }
            return entries[session]
        }
        return previous?.entries[session]
    }

    static func clearCache() {
        lock.withLock { cache.removeAll() }
    }

    static func immutableURI(for path: String) -> String {
        var encoded = ""
        encoded.reserveCapacity(path.utf8.count + 16)
        for scalar in path.unicodeScalars {
            switch scalar {
            case "%": encoded.append("%25")
            case "?": encoded.append("%3F")
            case "#": encoded.append("%23")
            default: encoded.unicodeScalars.append(scalar)
            }
        }
        return "file:\(encoded)?immutable=1"
    }

    static func projectName(fromWorkspaceURIs raw: String) -> String {
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let uris = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return "" }
        for uri in uris {
            let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let url = URL(string: trimmed), url.isFileURL {
                let name = AgentLogParser.projectName(url.path)
                if !name.isEmpty { return name }
            } else if trimmed.hasPrefix("/") {
                let name = AgentLogParser.projectName(trimmed)
                if !name.isEmpty { return name }
            }
        }
        return ""
    }

    private static func stamp(for dbPath: String) -> Stamp? {
        guard let db = fileStamp(dbPath) else { return nil }
        let wal = fileStamp(dbPath + "-wal")
        return Stamp(dbModified: db.modified, dbSize: db.size, walModified: wal?.modified, walSize: wal?.size)
    }

    private static func fileStamp(_ path: String) -> (modified: Date, size: Int64)? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (AgentLogCursor.modificationDate(info), Int64(max(0, info.st_size)))
    }

    private static func load(from target: String, flags: Int32) -> [String: Entry]? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(target, &db, flags, nil) == SQLITE_OK, let db else { return nil }
        sqlite3_busy_timeout(db, 1000)

        let sql = """
        SELECT conversation_id, workspace_uris, parent_conversation_id
        FROM conversation_summaries
        WHERE conversation_id IS NOT NULL AND conversation_id != ''
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        var result: [String: Entry] = [:]
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            if let idPtr = sqlite3_column_text(stmt, 0) {
                let id = String(cString: idPtr)
                if !id.isEmpty {
                    let workspaces = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    let parent = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    let project = projectName(fromWorkspaceURIs: workspaces)
                    if !project.isEmpty || !parent.isEmpty {
                        result[id] = Entry(project: project, parentSession: AgentLogParser.native(parent))
                    }
                }
            }
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { return nil }
        return result
    }
}
