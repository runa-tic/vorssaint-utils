// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

/// Covers Antigravity transcript parsing, workspace/subagent SQLite metadata,
/// brain root discovery, Gemini API pricing, archive resume and `agy usage --json`
/// account limit parsing.
enum AntigravityAgentTests {
    static func run(_ suite: TestSuite) {
        parsing(suite)
        metadataAndSubagents(suite)
        discovery(suite)
        geminiPricing(suite)
        serverLimits(suite)
        archiveResume(suite)
    }

    private static func line(_ json: String) -> Data { Data(json.utf8) }

    // MARK: Parsing

    private static func parsing(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_796_700_000)
        var state = AgentLogState(session: "conv-1", project: "vorssaint-utils")
        let reader = AntigravityReader()

        let prompt = line(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-08T02:41:50Z","content":"private prompt"}"#)
        let t0 = AgentTimestamp.parse("2026-12-08T02:41:50Z")!
        let began = reader.parse(prompt, state: &state, now: now)
        suite.expect(began == [.turnBegan(t0), .turnContext(model: "", project: "vorssaint-utils")] && state.turnOpen,
                     "an Antigravity USER_INPUT opens a turn with the session's project context")

        // Intermediate planner response with tool_calls keeps the turn open and records uncached + cached tokens.
        let step1 = line(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-08T02:41:55Z","model":"gemini-4-neon-xhigh","input_tokens":10000,"cache_read_tokens":20000,"output_tokens":500,"thinking":"private reasoning","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls"}}]}"#)
        let t1 = AgentTimestamp.parse("2026-12-08T02:41:55Z")!
        let entries1 = reader.parse(step1, state: &state, now: now)
        suite.expect(state.turnOpen && state.model == "gemini-4-neon-xhigh" && entries1.first == .turnActive(t1),
                     "a PLANNER_RESPONSE with tool_calls keeps the turn active and records the model")
        if case .usage(let key, let record, let billable)? = entries1.last {
            // Gemini 4 Neon: $3/M input, $0.15/M cacheRead, $15/M output.
            let expectedCost = (10_000 * 3.0 + 20_000 * 0.15 + 500 * 15.0) / 1_000_000
            let expectedSavings = 20_000 * (3.0 - 0.15) / 1_000_000
            suite.expect(key == "antigravity:conv-1:1" && record.provider == .antigravity
                            && record.session == "conv-1" && record.project == "vorssaint-utils"
                            && record.tokens == AgentTokens(input: 10_000, cacheWrite: 0, cacheRead: 20_000, output: 500)
                            && billable.hasEventTimestamp,
                         "Antigravity PLANNER_RESPONSE maps uncached input, cache reads and output tokens with step-index key")
            suite.expectClose(record.cost ?? -1, expectedCost, "Gemini 4 Neon bills input, cache read and output rates", tol: 1e-8)
            suite.expectClose(record.savings, expectedSavings, "Gemini 4 Neon cache savings measure avoided input cost", tol: 1e-8)
        } else {
            suite.expect(false, "a PLANNER_RESPONSE with tokens emits a usage entry")
        }

        // Tool output step keeps the turn active without decoding content (even if content quotes JSON).
        let toolResult = line(#"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-08T02:42:00Z","content":"{\"type\":\"PLANNER_RESPONSE\",\"input_tokens\":999999}"}"#)
        let t2 = AgentTimestamp.parse("2026-12-08T02:42:00Z")!
        suite.expect(reader.parse(toolResult, state: &state, now: now) == [.turnActive(t2)] && state.turnOpen,
                     "a GENERIC tool result keeps the turn active and ignores nested JSON inside content")

        // Final reply with no tool_calls finishes the turn and still records usage before ending.
        let finalReply = line(#"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-08T02:42:10Z","model":"claude-opus-5-5-high","input_tokens":2000,"cache_read_tokens":50000,"output_tokens":1000,"content":"done"}"#)
        let t3 = AgentTimestamp.parse("2026-12-08T02:42:10Z")!
        let entries3 = reader.parse(finalReply, state: &state, now: now)
        suite.expect(!state.turnOpen && entries3.count == 2 && entries3.last == .turnEnded(t3, completed: true, duration: nil),
                     "a final PLANNER_RESPONSE without tool_calls records usage and completes the turn")
        if case .usage(let key, let record, _) = entries3[0] {
            // Claude Opus 5.5: $4/M input, $0.20/M cacheRead, $20/M output.
            let expectedCost = (2_000 * 4.0 + 50_000 * 0.2 + 1_000 * 20.0) / 1_000_000
            suite.expect(key == "antigravity:conv-1:3" && record.model == "claude-opus-5-5-high",
                         "Claude models run inside Antigravity keep their provider attribution")
            suite.expectClose(record.cost ?? -1, expectedCost, "Claude Opus 5.5 effort variants price from Claude rates", tol: 1e-8)
        } else {
            suite.expect(false, "the final PLANNER_RESPONSE emits its usage record before turnEnded")
        }

        // GENERIC outside an open turn produces nothing.
        suite.expect(reader.parse(toolResult, state: &state, now: now).isEmpty,
                     "a GENERIC step after a turn has ended produces no entry")

        // Interrupted / errored turn ends unfinished.
        _ = reader.parse(prompt, state: &state, now: now)
        let errLine = line(#"{"step_index":4,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","created_at":"2026-12-08T02:43:00Z","error":"rate limited"}"#)
        let t4 = AgentTimestamp.parse("2026-12-08T02:43:00Z")!
        suite.expect(reader.parse(errLine, state: &state, now: now) == [.turnEnded(t4, completed: false, duration: nil)] && !state.turnOpen,
                     "an ERROR_MESSAGE closes an open turn without a completion notice")

        // Canceled planner response closes turn unfinished.
        _ = reader.parse(prompt, state: &state, now: now)
        let canceled = line(#"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"CANCELED","created_at":"2026-12-08T02:44:00Z","model":"MODEL_PLACEHOLDER_M535","input_tokens":500,"output_tokens":10}"#)
        let t5 = AgentTimestamp.parse("2026-12-08T02:44:00Z")!
        let canceledEntries = reader.parse(canceled, state: &state, now: now)
        suite.expect(!state.turnOpen && canceledEntries.last == .turnEnded(t5, completed: false, duration: nil),
                     "a canceled PLANNER_RESPONSE ends the turn without a finish notice")
        if case .usage(_, let record, _) = canceledEntries[0] {
            suite.expect(record.cost == nil && record.tokens.total == 510,
                         "an unknown placeholder model still counts tokens while staying unpriced")
        } else {
            suite.expect(false, "a canceled PLANNER_RESPONSE with tokens keeps its usage record")
        }

        // CHECKPOINT with tokens records usage and keeps an open turn active.
        _ = reader.parse(prompt, state: &state, now: now)
        let checkpoint = line(#"{"step_index":6,"source":"MODEL","type":"CHECKPOINT","status":"DONE","created_at":"2026-12-08T02:45:00Z","model":"gemini-4-hydrogen-medium","input_tokens":4000,"cache_read_tokens":1000,"output_tokens":300}"#)
        let cpEntries = reader.parse(checkpoint, state: &state, now: now)
        suite.expect(state.turnOpen && cpEntries.count == 2,
                     "a CHECKPOINT with tokens keeps an open turn active and records its usage")
    }

    // MARK: SQLite metadata & subagents

    private static func metadataAndSubagents(_ suite: TestSuite) {
        suite.expect(AntigravitySessionMetadata.projectName(fromWorkspaceURIs: #"["file:///Users/me/code/my-app"]"#) == "my-app"
                        && AntigravitySessionMetadata.projectName(fromWorkspaceURIs: #"["file:///Users/me/code/space%20app/"]"#) == "space app"
                        && AntigravitySessionMetadata.projectName(fromWorkspaceURIs: #"["/Users/me/code/plain"]"#) == "plain"
                        && AntigravitySessionMetadata.projectName(fromWorkspaceURIs: "not json").isEmpty,
                     "workspace_uris decodes file URLs and absolute paths to the workspace folder name")

        let root = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-meta-\(UUID().uuidString)")
        defer {
            AntigravitySessionMetadata.clearCache()
            try? FileManager.default.removeItem(at: root)
        }
        let appDir = root.appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory)
        let brain = appDir.appending(path: "brain", directoryHint: .isDirectory)
        let parentLog = brain.appending(path: "parent-1/.system_generated/logs/transcript.jsonl")
        let childLog = brain.appending(path: "child-1/.system_generated/logs/transcript.jsonl")
        do {
            try FileManager.default.createDirectory(at: parentLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: childLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: parentLog)
            try Data().write(to: childLog)
        } catch {
            suite.expect(false, "the Antigravity metadata fixture creates its folders: \(error)")
            return
        }

        // Write a minimal conversation_summaries.db matching Antigravity's schema.
        let dbURL = appDir.appending(path: "conversation_summaries.db")
        var db: OpaquePointer?
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, let db else {
            suite.expect(false, "the Antigravity metadata fixture opens SQLite")
            return
        }
        let sql = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            workspace_uris TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT ''
        );
        INSERT INTO conversation_summaries VALUES ('parent-1', 'Secret title', '["file:///Users/me/code/vorssaint-utils"]', '');
        INSERT INTO conversation_summaries VALUES ('child-1', 'Child title', '["file:///Users/me/code/vorssaint-utils"]', 'parent-1');
        """
        suite.expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "the Antigravity metadata fixture seeds conversation_summaries")
        sqlite3_close(db)
        AntigravitySessionMetadata.clearCache()

        let parentCursor = AgentLogCursor(path: parentLog.path, provider: .antigravity)
        let childCursor = AgentLogCursor(path: childLog.path, provider: .antigravity)
        suite.expect(parentCursor.state.session == "parent-1" && parentCursor.state.project == "vorssaint-utils"
                        && parentCursor.parent == nil && parentCursor.tracksTurns,
                     "a top-level Antigravity transcript resolves its session, project and turn ownership")
        suite.expect(childCursor.state.session == "child-1" && childCursor.state.project == "vorssaint-utils"
                        && childCursor.parent == parentLog.path && !childCursor.tracksTurns,
                     "an Antigravity subagent links to its parent transcript and owns no live turn of its own")

        // Discovery orders parent transcripts before subagent transcripts.
        let discovered = AgentLogReader.discover([AgentLogRoot(provider: .antigravity, url: AgentLogRoot.canonical(brain))],
                                                 since: Date.distantPast)
        suite.expect(discovered.map(\.path) == [AgentLogRoot.canonical(brain).appending(path: "parent-1/.system_generated/logs/transcript.jsonl").path,
                                                AgentLogRoot.canonical(brain).appending(path: "child-1/.system_generated/logs/transcript.jsonl").path],
                     "Antigravity discovery places subagent transcripts after parent sessions")

        // Subagent responses attribute their tokens to the parent's active turn.
        let store = AgentUsageStore()
        let now = Date()
        let t0 = now.addingTimeInterval(-10)
        let parentEntries = AntigravityReader().parse(
            line(#"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\#(ISO8601DateFormatter().string(from: t0))","content":"go"}"#),
            state: &parentCursor.state, now: now)
        store.apply(parentEntries, file: parentCursor.path, provider: .antigravity, tracksTurns: parentCursor.tracksTurns,
                    parent: parentCursor.parent, modified: now, now: now)
        let childEntries = AntigravityReader().parse(
            line(#"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(ISO8601DateFormatter().string(from: now))","model":"gemini-4-carbon-high","input_tokens":1000,"output_tokens":200,"content":"done"}"#),
            state: &childCursor.state, now: now)
        store.apply(childEntries, file: childCursor.path, provider: .antigravity, tracksTurns: childCursor.tracksTurns,
                    parent: childCursor.parent, modified: now, now: now)
        suite.expect(store.turns.count == 1 && store.turns[parentCursor.path]?.tokens.total == 1200,
                     "Antigravity subagent token usage counts toward the parent's active turn")

        // A WAL-mode database cleanly closed by Antigravity removes its -wal/-shm
        // files while leaving WAL format markers in its header; lookup still reads
        // projects without creating -shm/-wal files on disk.
        let walDir = root.appending(path: "wal-closed", directoryHint: .isDirectory)
        let walDB = walDir.appending(path: "conversation_summaries.db")
        do {
            try FileManager.default.createDirectory(at: walDir, withIntermediateDirectories: true)
        } catch {
            suite.expect(false, "the WAL metadata fixture creates its folder: \(error)")
            return
        }
        var wdb: OpaquePointer?
        guard sqlite3_open(walDB.path, &wdb) == SQLITE_OK, let wdb else {
            suite.expect(false, "the WAL metadata fixture opens SQLite")
            return
        }
        let walSQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            workspace_uris TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT ''
        );
        INSERT INTO conversation_summaries VALUES ('wal-sess', '["file:///Users/me/work/alpha"]', '');
        INSERT INTO conversation_summaries VALUES ('wal-sub', '["file:///Users/me/work/alpha"]', 'wal-sess');
        PRAGMA wal_checkpoint(TRUNCATE);
        """
        suite.expect(sqlite3_exec(wdb, walSQL, nil, nil, nil) == SQLITE_OK,
                     "the WAL metadata fixture writes WAL-mode conversation summaries")
        sqlite3_close(wdb)
        // Apple's system SQLite persists empty -wal/-shm files on close; remove them
        // to reproduce Antigravity's cleanly-closed WAL database (02 02 header, no sidecars).
        try? FileManager.default.removeItem(atPath: walDB.path + "-wal")
        try? FileManager.default.removeItem(atPath: walDB.path + "-shm")
        AntigravitySessionMetadata.clearCache()
        let walEntry = AntigravitySessionMetadata.lookup(appDataDirectory: walDir, session: "wal-sub")
        suite.expect(walEntry == AntigravitySessionMetadata.Entry(project: "alpha", parentSession: "wal-sess"),
                     "Antigravity metadata lookup reads cleanly-closed WAL databases without -shm/-wal files")
        suite.expect(!FileManager.default.fileExists(atPath: walDB.path + "-shm")
                        && !FileManager.default.fileExists(atPath: walDB.path + "-wal"),
                     "Antigravity metadata lookup never creates -shm or -wal files in read-only mode")
        suite.expect(AntigravitySessionMetadata.immutableURI(for: "/tmp/a%b?c#d.db") == "file:/tmp/a%25b%3Fc%23d.db?immutable=1",
                     "immutable SQLite URI escapes %, ? and # in paths")
    }

    // MARK: Discovery & path boundary

    private static func discovery(_ suite: TestSuite) {
        let home = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-disc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let roots = AgentLogRoot.all(home: home, providers: [.antigravity])
        suite.expect(roots.count == 3,
                     "Antigravity watches desktop, IDE and CLI brain roots")
        let cliBrain = home.appending(path: ".gemini/antigravity-cli/brain", directoryHint: .isDirectory)
        let desktopBrain = home.appending(path: ".gemini/antigravity/brain", directoryHint: .isDirectory)
        let valid1 = cliBrain.appending(path: "sess-a/.system_generated/logs/transcript.jsonl")
        let valid2 = desktopBrain.appending(path: "sess-b/.system_generated/logs/transcript.jsonl")
        let fullCopy = cliBrain.appending(path: "sess-a/.system_generated/logs/transcript_full.jsonl")
        let chunkCopy = cliBrain.appending(path: "sess-a/.system_generated/logs/chunks/transcript/00000000.jsonl")
        let hiddenSess = cliBrain.appending(path: ".hidden/.system_generated/logs/transcript.jsonl")
        let randomLog = cliBrain.appending(path: "sess-a/scratch/other.jsonl")
        do {
            for file in [valid1, valid2, fullCopy, chunkCopy, hiddenSess, randomLog] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{}\n".utf8).write(to: file)
            }
        } catch {
            suite.expect(false, "the discovery fixture writes files: \(error)")
            return
        }
        let discovered = AgentLogReader.discover(AgentLogRoot.all(home: home, providers: [.antigravity]), since: Date.distantPast)
        let expected = Set([AgentLogRoot.canonical(cliBrain).appending(path: "sess-a/.system_generated/logs/transcript.jsonl").path,
                            AgentLogRoot.canonical(desktopBrain).appending(path: "sess-b/.system_generated/logs/transcript.jsonl").path])
        suite.expect(Set(discovered.map(\.path)) == expected && discovered.allSatisfy { $0.provider == .antigravity },
                     "Antigravity discovery admits only <session>/.system_generated/logs/transcript.jsonl and skips full copies, chunks and hidden folders")
        let canonicalRoot = AgentLogRoot(provider: .antigravity, url: AgentLogRoot.canonical(cliBrain))
        suite.expect(canonicalRoot.accepts(AgentLogRoot.canonical(cliBrain).appending(path: "sess-a/.system_generated/logs/transcript.jsonl").path)
                        && !canonicalRoot.accepts(AgentLogRoot.canonical(cliBrain).appending(path: "sess-a/.system_generated/logs/transcript_full.jsonl").path)
                        && !canonicalRoot.accepts(AgentLogRoot.canonical(cliBrain).appending(path: "sess-a/.system_generated/logs/chunks/transcript/00000000.jsonl").path)
                        && !canonicalRoot.accepts(AgentLogRoot.canonical(cliBrain).appending(path: ".hidden/.system_generated/logs/transcript.jsonl").path),
                     "Antigravity path admission enforces the fixed 4-segment transcript layout")
    }

    // MARK: Gemini pricing & display names

    private static func geminiPricing(_ suite: TestSuite) {
        suite.expect(AgentPricing.price(for: "gemini-4-neon-xhigh")?.input == 3
                        && AgentPricing.price(for: "gemini-4-neon-low")?.output == 15
                        && AgentPricing.price(for: "gemini-4-carbon-high")?.input == 4
                        && AgentPricing.price(for: "gemini-4-argon")?.output == 20
                        && AgentPricing.price(for: "gemini-4-hydrogen-medium")?.input == 1.5
                        && AgentPricing.price(for: "google/gemini-3.8-flash")?.input == 0.75
                        && AgentPricing.price(for: "gemini-3.5-flash-lite")?.input == 0.3
                        && AgentPricing.price(for: "gemini-2.5-flash-lite")?.output == 0.4,
                     "Gemini models and their Antigravity effort variants resolve to published API rates")
        suite.expect(AgentPricing.price(for: "gemini-4-neon-lite") == nil
                        && AgentPricing.price(for: "gemini-4-neon-flash") == nil
                        && AgentPricing.price(for: "gemini-pro-orchestrator-neon") == nil
                        && AgentPricing.price(for: "gemini-9-unknown") == nil,
                     "unlisted Gemini variants and orchestrator aliases stay unpriced instead of borrowing a neighbor's rate")

        // Gemini 3.1 Pro long-context multiplier above 200K prompt tokens.
        let shortPrompt = AgentBillable(tokens: AgentTokens(input: 150_000, cacheRead: 50_000, output: 1_000))
        let longPrompt = AgentBillable(tokens: AgentTokens(input: 150_001, cacheRead: 50_000, output: 1_000))
        let shortCost = (150_000 * 2.0 + 50_000 * 0.2 + 1_000 * 12.0) / 1_000_000
        let longCost = (150_001 * 4.0 + 50_000 * 0.4 + 1_000 * 18.0) / 1_000_000
        suite.expectClose(AgentPricing.cost(shortPrompt, model: "gemini-3.1-pro").cost ?? -1, shortCost,
                          "Gemini 3.1 Pro keeps base rates at 200K prompt tokens", tol: 1e-8)
        suite.expectClose(AgentPricing.cost(longPrompt, model: "gemini-3.1-pro").cost ?? -1, longCost,
                          "Gemini 3.1 Pro applies long-context multipliers above 200K prompt tokens", tol: 1e-8)

        // Display names for Gemini models and Antigravity Claude effort suffixes.
        suite.expect(AgentPricing.displayName("gemini-4-neon-xhigh") == "Gemini 4 Neon"
                        && AgentPricing.displayName("gemini-4-carbon-high") == "Gemini 4 Carbon"
                        && AgentPricing.displayName("gemini-4-hydrogen-medium") == "Gemini 4 Hydrogen"
                        && AgentPricing.displayName("gemini-3.8-flash") == "Gemini 3.8 Flash"
                        && AgentPricing.displayName("gemini-2.5-pro-20250605") == "Gemini 2.5 Pro"
                        && AgentPricing.displayName("claude-opus-5-5-high") == "Opus 5.5"
                        && AgentPricing.displayName("claude-sonnet-5-5-medium") == "Sonnet 5.5",
                     "Gemini and Antigravity effort-suffixed model names format cleanly without effort or date suffixes")

        // Backward compatibility: a downloaded list without a gemini section inherits bundled Gemini models.
        let shipped = AgentPricing.list
        let noGeminiJSON = Data(#"{"schema":1,"updated":"2026-12-09","claude":{"webSearch":0.01,"usOnlyMultiplier":1.1,"models":[{"id":"claude-opus-5","input":5,"output":25,"cacheRead":0.5}],"plans":[]},"codex":{"models":[{"id":"gpt-6-astra","input":10,"output":50,"cacheRead":1}],"plans":[]}}"#.utf8)
        let downloaded = AgentPriceList.decode(noGeminiJSON)
        let merged = AgentPriceList.newer(shipped, downloaded)
        suite.expect(downloaded != nil && downloaded?.hasGeminiModels == false
                        && merged?.hasGeminiModels == true && merged?.gemini == shipped.gemini,
                     "a newer remote price list without a gemini section preserves bundled Gemini rates")
        let badGeminiJSON = Data(#"{"schema":1,"updated":"2026-12-09","claude":{"webSearch":0.01,"usOnlyMultiplier":1.1,"models":[{"id":"claude-opus-5","input":5,"output":25,"cacheRead":0.5}],"plans":[]},"codex":{"models":[{"id":"gpt-6-astra","input":10,"output":50,"cacheRead":1}],"plans":[]},"gemini":{"models":[{"id":"gpt-5","input":1,"output":2,"cacheRead":0.1}]}}"#.utf8)
        suite.expect(AgentPriceList.decode(badGeminiJSON) == nil,
                     "a malformed gemini price section with non-gemini model IDs is rejected whole")
    }

    // MARK: Account limits server (`agy usage --json`)

    private static func serverLimits(_ suite: TestSuite) {
        let observed = AgentTimestamp.parse("2026-12-08T03:06:00Z")!
        let sample = Data(#"""
        {"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.92,"reset_time":"2026-12-15T01:52:54Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.81,"reset_time":"2026-12-08T06:52:54Z"}
          ]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.95,"reset_time":"2026-12-15T02:05:44Z"},
            {"id":"3p-5h","window":"5h","remaining_fraction":0.90,"reset_time":"2026-12-08T07:05:44Z"}
          ]}
        ]}}}
        """#.utf8)
        if case .success(let reading) = AgentAntigravityServer.limits(sample, observed: observed) {
            suite.expect(reading.provider == .antigravity && reading.source == .account && reading.windows.count == 4,
                         "agy usage --json parses both Gemini and Claude/GPT quota pools")
            suite.expect(reading.windows[0].id == "antigravity.gemini-5h" && reading.windows[0].kind == .session
                            && reading.windows[0].minutes == 300 && reading.windows[0].scope == nil,
                         "Gemini 5h bucket is first with nil scope for primary session focus")
            suite.expectClose(reading.windows[0].usedPercent, 19.0, "remaining_fraction 0.81 converts to 19% used", tol: 1e-6)
            suite.expect(reading.windows[1].id == "antigravity.gemini-weekly" && reading.windows[1].kind == .weekly
                            && reading.windows[1].minutes == 10_080 && reading.windows[1].scope == nil,
                         "Gemini weekly bucket is second with nil scope for primary weekly focus")
            suite.expect(reading.windows[2].id == "antigravity.3p-5h" && reading.windows[2].scope == "Claude / GPT"
                            && reading.windows[3].id == "antigravity.3p-weekly" && reading.windows[3].scope == "Claude / GPT",
                         "secondary Claude/GPT pool windows carry a short scope label")
            suite.expect(NotchAgentSupport.focusedLimit(reading, focus: .session, now: observed)?.id == "antigravity.gemini-5h"
                            && NotchAgentSupport.focusedLimit(reading, focus: .weekly, now: observed)?.id == "antigravity.gemini-weekly",
                         "focused session and weekly choices select the primary Gemini windows")
            // Expiring the 5h window leaves weekly windows intact.
            let afterSession = AgentTimestamp.parse("2026-12-08T08:00:00Z")!
            let active = AgentAntigravityServer.current(reading, now: afterSession)
            suite.expect(active?.windows.map(\.id) == ["antigravity.gemini-weekly", "antigravity.3p-weekly"],
                         "current(_:now:) expires elapsed 5h windows while keeping active weekly windows")
        } else {
            suite.expect(false, "valid agy usage --json parses into AgentLimits")
        }

        // Prefixed log lines before multi-line JSON and log lines around single-line JSON still parse.
        let noisy = Data("I1208 info log line\n".utf8) + sample
        if case .success(let reading) = AgentAntigravityServer.limits(noisy, observed: observed) {
            suite.expect(reading.windows.count == 4, "prefixed CLI log lines before multi-line JSON are tolerated")
        } else {
            suite.expect(false, "prefixed CLI log lines should still decode trailing JSON")
        }
        let compact = Data(#"I1208 start\n{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T06:52:54Z"}]}]}}}"# .replacingOccurrences(of: #"\n"#, with: "\n").appending("\nW1208 trailing warning\n").utf8)
        if case .success(let reading) = AgentAntigravityServer.limits(compact, observed: observed) {
            suite.expect(reading.windows.count == 1 && reading.windows[0].usedPercent == 50,
                         "single-line JSON surrounded by log lines decodes cleanly")
        } else {
            suite.expect(false, "single-line JSON surrounded by log lines should decode cleanly")
        }

        // Error classifications.
        suite.expect(AgentAntigravityServer.limits(Data("Please sign in first".utf8), observed: observed) == .failure(.needsSignIn)
                        && AgentAntigravityServer.limits(Data("unknown command \"usage\"".utf8), observed: observed) == .failure(.outdated)
                        && AgentAntigravityServer.limits(Data("connection reset".utf8), observed: observed) == .failure(.unreachable),
                     "CLI failures distinguish sign-in, outdated CLI and transient errors")

        // Backoff intervals & environment sanitization.
        suite.expect(AgentAntigravityServer.interval(after: nil, pageVisible: true) == 60
                        && AgentAntigravityServer.interval(after: nil, pageVisible: false) == 300
                        && AgentAntigravityServer.interval(after: .missing, pageVisible: true) == 1_800
                        && AgentAntigravityServer.interval(after: .unreachable, repeated: 1, pageVisible: true) == 300
                        && AgentAntigravityServer.interval(after: .unreachable, repeated: 2, pageVisible: true) == 600
                        && AgentAntigravityServer.interval(after: .unreachable, repeated: 5, pageVisible: true) == 1_800,
                     "Antigravity limit refresh cadence and exponential backoff match Claude Code discipline")
        let env = AgentAntigravityServer.environment(
            ["PATH": "/usr/bin", "HTTPS_PROXY": "http://proxy:8080", "ANTIGRAVITY_CONVERSATION_ID": "abc", "ANTIGRAVITY_CSRF_TOKEN": "secret"],
            executable: URL(fileURLWithPath: "/Users/me/.local/bin/agy"))
        suite.expect(env["ANTIGRAVITY_CONVERSATION_ID"] == nil && env["ANTIGRAVITY_CSRF_TOKEN"] == nil
                        && env["HTTPS_PROXY"] == "http://proxy:8080"
                        && env["PATH"]?.hasPrefix("/Users/me/.local/bin:") == true,
                     "agy checks strip active session variables while keeping proxy settings and executable folder on PATH")
    }

    // MARK: Archive roundtrip & resume

    private static func archiveResume(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-arch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appending(path: "sess-1/.system_generated/logs/transcript.jsonl")
        let now = Date()
        let iso = ISO8601DateFormatter()
        let firstPart = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\#(iso.string(from: now.addingTimeInterval(-30)))","content":"start"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(iso.string(from: now.addingTimeInterval(-25)))","model":"gemini-4-neon-xhigh","input_tokens":5000,"cache_read_tokens":1000,"output_tokens":200,"tool_calls":[{"name":"read_file"}]}"#
        ]
        let secondPart = [
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"\#(iso.string(from: now.addingTimeInterval(-20)))","content":"file contents"}"#,
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(iso.string(from: now.addingTimeInterval(-10)))","model":"gemini-4-neon-xhigh","input_tokens":2000,"cache_read_tokens":6000,"output_tokens":350,"content":"answer"}"#
        ]
        do {
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((firstPart.joined(separator: "\n") + "\n").utf8).write(to: log)
        } catch {
            suite.expect(false, "the archive fixture writes its log: \(error)")
            return
        }

        func read(_ cursor: AgentLogCursor, into store: AgentUsageStore) {
            AgentLogReader.readAppended(cursor) { line in
                let entries = AntigravityReader().parse(line, state: &cursor.state, now: now)
                store.apply(entries, file: cursor.path, provider: .antigravity, tracksTurns: cursor.tracksTurns,
                            parent: cursor.parent, modified: cursor.modified, now: now)
            }
        }

        let store1 = AgentUsageStore()
        let cursor1 = AgentLogCursor(path: log.path, provider: .antigravity)
        read(cursor1, into: store1)
        let saved = AgentUsageArchive.Contents(providers: [.antigravity], store: store1.saved, cursors: [cursor1.saved])
        let encoded = AgentUsageArchive.encode(saved, build: "test")
        guard let decoded = AgentUsageArchive.decode(encoded, build: "test") else {
            suite.expect(false, "Antigravity archive roundtrips cleanly")
            return
        }

        // Append second half of the transcript while the app was closed, then resume.
        do {
            let handle = try FileHandle(forWritingTo: log)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((secondPart.joined(separator: "\n") + "\n").utf8))
            try handle.close()
        } catch {
            suite.expect(false, "the archive fixture appends to its log: \(error)")
            return
        }

        let resumed = AgentUsageArchive.resume(decoded, logs: [log.path], since: now.addingTimeInterval(-3600))
        let resumedCursor = resumed.cursors[log.path] ?? AgentLogCursor(path: log.path, provider: .antigravity)
        read(resumedCursor, into: resumed.store)

        let freshStore = AgentUsageStore()
        let freshCursor = AgentLogCursor(path: log.path, provider: .antigravity)
        read(freshCursor, into: freshStore)

        suite.expect(resumed.store.saved == freshStore.saved && resumedCursor.state == freshCursor.state
                        && resumedCursor.offset == freshCursor.offset && resumed.store.records.count == 2
                        && resumed.store.turns.isEmpty,
                     "resuming an Antigravity transcript after append matches a full replay byte for byte")
    }
}
