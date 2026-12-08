// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Reads Antigravity account quota windows through the local `agy usage --json`
/// command. Antigravity handles its own sign-in; Vorssaint never reads
/// credentials, sends no prompt and runs no tool or MCP server.
enum AgentAntigravityServer {
    enum Failure: Error, Equatable {
        case missing, needsSignIn, outdated, unreachable
    }

    static let timeout: TimeInterval = 20
    /// Maximum output bytes accepted from `agy usage --json`.
    static let maximumOutputBytes = 1 << 20
    /// While the AI page is on screen a reading this old is asked again.
    static let freshness: TimeInterval = 60
    /// Background refresh cadence, matching Claude and Codex.
    static let backgroundFreshness: TimeInterval = 5 * 60
    static let retryAfter: TimeInterval = 5 * 60
    /// Only the person can install, update or sign in to Antigravity CLI.
    static let settledRetry: TimeInterval = 30 * 60
    /// A reading older than this dims on the card until refreshed.
    static let staleness: TimeInterval = 10 * 60
    /// The desktop app's bundle identifier.
    static let appIdentifiers = ["com.google.antigravity"]

    static func interval(after failure: Failure?, repeated: Int = 1, pageVisible: Bool) -> TimeInterval {
        switch failure {
        case nil: return pageVisible ? freshness : backgroundFreshness
        case .unreachable?: return min(settledRetry, retryAfter * Double(1 << min(3, max(0, repeated - 1))))
        case .missing?, .needsSignIn?, .outdated?: return settledRetry
        }
    }

    /// Where `agy` can be installed: `~/.local/bin`, Antigravity's own data
    /// folders, Homebrew, `/usr/local/bin`, any app bundle copy and `PATH`.
    static func candidates(apps: [URL] = [], home: URL, searchPath: String? = nil) -> [URL] {
        var urls: [URL] = [
            home.appending(path: ".local/bin/agy", directoryHint: .notDirectory),
            home.appending(path: ".gemini/antigravity-cli/bin/agy", directoryHint: .notDirectory),
            home.appending(path: ".gemini/antigravity/bin/agy", directoryHint: .notDirectory),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy", isDirectory: false),
            URL(fileURLWithPath: "/usr/local/bin/agy", isDirectory: false),
        ]
        urls += apps.flatMap { app in
            ["Contents/Resources/app/bin/agy", "Contents/Resources/bin/agy", "Contents/Resources/agy"].map {
                app.appending(path: $0, directoryHint: .notDirectory)
            }
        }
        let pathFolders = (searchPath ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        urls += pathFolders.map { URL(fileURLWithPath: $0, isDirectory: true).appending(path: "agy", directoryHint: .notDirectory) }
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    static func executable(apps: [URL] = [], home: URL, searchPath: String? = nil) -> URL? {
        candidates(apps: apps, home: home, searchPath: searchPath).first { url in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
                && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }

    /// Strips active-session environment variables so a check started from
    /// inside an Antigravity terminal stays independent of that session.
    static func environment(_ base: [String: String], executable: URL) -> [String: String] {
        var env = base.filter { !$0.key.hasPrefix("ANTIGRAVITY_") }
        let folders = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin",
                       base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]
        env["PATH"] = folders.joined(separator: ":")
        return env
    }

    /// Parses the JSON output of `agy usage --json` into limit windows.
    /// Primary Gemini pools have `scope == nil` and come first; secondary pools
    /// (such as Claude/GPT) carry a short scope label.
    static func limits(_ data: Data, observed: Date) -> Result<AgentLimits, Failure> {
        guard let json = extractJSONObject(from: data) else {
            let text = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
            return .failure(classifyError(text))
        }
        if let status = json["status"] as? String, status.uppercased() != "SUCCESS" {
            let detail = ((json["error"] as? String) ?? (json["response"] as? String) ?? status).lowercased()
            return .failure(classifyError(detail))
        }
        guard let command = json["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else {
            return .failure(.outdated)
        }

        var primary: [AgentLimitWindow] = []
        var secondary: [AgentLimitWindow] = []
        for group in groups {
            let groupName = (group["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            let isPrimaryGroup = isPrimary(groupName: groupName, buckets: buckets)
            let scope: String? = isPrimaryGroup ? nil : shortScope(groupName)
            for bucket in buckets {
                guard let id = bucket["id"] as? String, !id.isEmpty,
                      let remaining = number(bucket["remaining_fraction"]) else { continue }
                let clampedRemaining = min(1, max(0, remaining))
                let usedPercent = min(100, max(0, (1 - clampedRemaining) * 100))
                let resetRaw = bucket["reset_time"].flatMap { $0 is NSNull ? nil : $0 }
                let resetsAt = (resetRaw as? String).flatMap(AgentTimestamp.parse)
                if resetRaw != nil, resetsAt.map({ $0 <= observed }) == true { continue }
                let (kind, minutes) = windowShape(bucket["window"] as? String ?? "")
                let window = AgentLimitWindow(id: "antigravity.\(id)", kind: kind, minutes: minutes,
                                              scope: scope, usedPercent: usedPercent, resetsAt: resetsAt)
                if isPrimaryGroup { primary.append(window) } else { secondary.append(window) }
            }
        }
        let sort: (AgentLimitWindow, AgentLimitWindow) -> Bool = { lhs, rhs in
            if lhs.minutes != rhs.minutes { return (lhs.minutes ?? .max) < (rhs.minutes ?? .max) }
            return lhs.id < rhs.id
        }
        let windows = primary.sorted(by: sort) + secondary.sorted(by: sort)
        guard !windows.isEmpty else { return .failure(.unreachable) }
        return .success(AgentLimits(provider: .antigravity, windows: windows, observedAt: observed, source: .account))
    }

    /// Expires windows whose reset time has passed without inventing zero usage.
    static func current(_ reading: AgentLimits?, now: Date) -> AgentLimits? {
        guard var reading else { return nil }
        let age = now.timeIntervalSince(reading.observedAt)
        reading.windows.removeAll { window in
            if let resets = window.resetsAt { return resets <= now }
            return age >= (window.kind == .session ? TimeInterval(window.minutes ?? 300) * 60 : 86_400)
        }
        return reading.windows.isEmpty ? nil : reading
    }

    private static func isPrimary(groupName: String, buckets: [[String: Any]]) -> Bool {
        let lower = groupName.lowercased()
        if lower == "gemini models" || lower == "gemini" { return true }
        return buckets.contains { ($0["id"] as? String ?? "").lowercased().hasPrefix("gemini-") }
    }

    private static func shortScope(_ groupName: String) -> String? {
        let trimmed = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.contains("claude") && lower.contains("gpt") { return "Claude / GPT" }
        if lower.hasSuffix(" models") { return String(trimmed.dropLast(7)) }
        return trimmed
    }

    private static func windowShape(_ window: String) -> (AgentLimitWindow.Kind, Int?) {
        switch window.lowercased() {
        case "5h", "five_hour", "session": return (.session, 300)
        case "weekly", "7d", "seven_day": return (.weekly, 10_080)
        default:
            let lower = window.lowercased()
            if lower.hasSuffix("h"), let hours = Int(lower.dropLast()), hours > 0 {
                let minutes = hours * 60
                return (AgentLogParser.kind(minutes: minutes), minutes)
            }
            if lower.hasSuffix("d"), let days = Int(lower.dropLast()), days > 0 {
                let minutes = days * 1440
                return (AgentLogParser.kind(minutes: minutes), minutes)
            }
            return (.other, nil)
        }
    }

    private static func number(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let double = num.doubleValue
        return double.isFinite ? double : nil
    }

    private static func classifyError(_ lowerText: String) -> Failure {
        if lowerText.contains("sign in") || lowerText.contains("login") || lowerText.contains("log in")
            || lowerText.contains("unauthenticated") || lowerText.contains("not authenticated") {
            return .needsSignIn
        }
        if lowerText.contains("unknown command") || lowerText.contains("flag provided but not defined")
            || lowerText.contains("unsupported") {
            return .outdated
        }
        return .unreachable
    }

    /// `agy` may print log or spinner lines around the JSON object on stdout/stderr.
    /// Accepts the whole payload, a top-level JSON object preceded by log lines,
    /// or a single-line JSON envelope surrounded by log lines.
    private static func extractJSONObject(from data: Data) -> [String: Any]? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { return object }
        var index = data.startIndex
        while index < data.endIndex {
            if data[index] == 0x7B,
               index == data.startIndex || data[data.index(before: index)] == 0x0A,
               let object = (try? JSONSerialization.jsonObject(with: data[index...])) as? [String: Any] {
                return object
            }
            index = data.index(after: index)
        }
        for line in data.split(separator: 0x0A).reversed() {
            let trimmed = line.drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D })
            guard trimmed.first == 0x7B,
                  let object = (try? JSONSerialization.jsonObject(with: Data(trimmed))) as? [String: Any],
                  object["command"] != nil || object["status"] != nil else { continue }
            return object
        }
        return nil
    }

    /// A cancellable, bounded invocation of `agy usage --json`.
    final class Request {
        private let cancellation = BoundedProcessCancellation()

        func cancel() {
            cancellation.cancel()
        }

        func run(_ executable: URL, environment: [String: String],
                 timeout: TimeInterval = AgentAntigravityServer.timeout) -> Result<AgentLimits, Failure> {
            guard !cancellation.isCancelled else { return .failure(.unreachable) }
            let env = AgentAntigravityServer.environment(environment, executable: executable)
            let result = BoundedProcessRunner.run(executable.path, ["usage", "--json"],
                                                  timeout: timeout, maxOutputBytes: AgentAntigravityServer.maximumOutputBytes,
                                                  environment: env, cancellation: cancellation)
            guard !cancellation.isCancelled, !result.timedOut else { return .failure(.unreachable) }
            if result.status != 0 {
                let text = String(decoding: result.output.prefix(4096), as: UTF8.self).lowercased()
                return .failure(AgentAntigravityServer.classifyError(text))
            }
            return AgentAntigravityServer.limits(result.output, observed: Date())
        }
    }
}
