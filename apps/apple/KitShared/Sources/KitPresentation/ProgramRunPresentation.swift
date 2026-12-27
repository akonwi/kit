import Foundation
import KitClient

/// A JavaScript program run across a session's MCP servers, from the
/// `codemode` tool's arguments and details (ADR 0094).
public struct ProgramRunPresentation: Sendable {
    /// The tool that runs a program.
    public static let toolName = "codemode"
    /// The tool's name before it was renamed; persisted runs still use it.
    public static let legacyToolName = "mcp_run"
    /// Whether a tool call named `name` is a program run.
    public static func matches(_ name: String) -> Bool {
        name == toolName || name == legacyToolName
    }

    /// One remote call the program made.
    public struct Call: Equatable, Sendable {
        /// The namespace the program called it through, such as `storage`.
        public let namespace: String
        public let tool: String

        public init(namespace: String, tool: String) {
            self.namespace = namespace
            self.tool = tool
        }
    }

    /// The program's source, without the blank lines around it.
    public let program: String
    /// How the run ended: `answered`, `syntax_error`, `error` or `limit`;
    /// nil while it runs or when its details are missing.
    public let outcome: String?
    /// The bound a run that ended with `limit` reached, such as `time`.
    public let limit: String?
    public let calls: [Call]

    public init(_ tool: ToolActivity) {
        let args = Self.object(tool.arguments)
        program = (args["code"] as? String ?? "").trimmingCharacters(in: .newlines)
        let details = Self.object(tool.details)
        let outcome = details["outcome"] as? String
        self.outcome = outcome?.isEmpty == false ? outcome : nil
        limit = (details["limit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        calls = (details["calls"] as? [[String: Any]] ?? []).map { call in
            Call(namespace: call["namespace"] as? String ?? "", tool: call["tool"] as? String ?? "")
        }
    }

    /// The program's length, as a running row says it.
    public var length: String? {
        program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : ToolPresentation.lineLabel(program.filter { $0 == "\n" }.count + 1)
    }

    /// The servers the program called, in the order it first called them,
    /// by the names the session gives them.
    public func servers(_ names: [String]) -> [String] {
        calls.reduce(into: [String]()) { found, call in
            let name = names.first { ToolPresentation.mcpToolName($0) == call.namespace } ?? call.namespace
            if !found.contains(name) { found.append(name) }
        }
    }

    /// The row's chip: the program's length while it runs; once it ends,
    /// the servers it called and how many calls.
    public func chip(servers names: [String]) -> String? {
        guard outcome != nil else { return length }
        if calls.isEmpty { return outcome == "answered" ? "no calls" : length }
        let count = calls.count == 1 ? "1 call" : "\(calls.count) calls"
        return servers(names).joined(separator: ", ") + " · " + count
    }

    /// How a run that didn't answer stopped, or nil.
    public var stop: String? {
        switch outcome {
        case nil, "answered": return nil
        case "syntax_error": return "syntax error"
        case "limit":
            switch limit {
            case "calls": return "call limit"
            case "time": return "time limit"
            case "memory": return "memory limit"
            case "results": return "result size limit"
            case "depth": return "call depth limit"
            case "answer": return "answer size limit"
            case "source": return "program size limit"
            default: return "a limit"
            }
        default: return "failed"
        }
    }

    private static func object(_ text: String?) -> [String: Any] {
        text.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}
