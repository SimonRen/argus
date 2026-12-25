import Foundation

/// Sends requests as `<command> curl …` for networks that require a wrapper such as `corp-proxy`. The command may start
/// with environment assignments (`NAME=value corp-proxy`); `/usr/bin/env` sets them ahead of the whole command line.
/// Curl reads the request, tokens included, from stdin, so none of it shows in the process list.
// ponytail: the command is split on spaces, no quoting → a path or value holding a space needs a small wrapper script.
public struct CommandRoute: Sendable {
    /// The defaults key of the owner's command; empty or absent sends requests directly.
    public static let key = "requestCommand"

    let command: @Sendable () -> String?
    let runner: any SecurityRunning

    /// `command` is read at each request. `environment` is the child's; its PATH is where the command and curl are found.
    public init(environment: [String: String], command: @escaping @Sendable () -> String?) {
        self.command = command
        runner = SecurityCLI(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: environment)
    }

    /// The command's words; nil when none is set.
    var words: [String]? {
        let words = (command() ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        return words.isEmpty ? nil : words
    }

    func send(_ request: URLRequest, through words: [String], timeout: TimeInterval) async -> HTTPOutcome {
        // Curl's own limit ends it first; killing the wrapper could leave curl running.
        let outcome = await runner.run(arguments: words + ["curl", "--config", "-"], stdin: Data(Self.config(request, timeout: timeout).utf8),
                                       timeout: .seconds(timeout + 2))
        let name = words.first { !$0.contains("=") } ?? "curl"
        switch outcome {
        case .exited(0, let stdout, _): return Self.response(stdout) ?? .failed("unexpected output from \(name)")
        case .exited(28, _, _), .timedOut: return .timedOut
        case .exited(127, _, _): return .failed("\(name) not found; use its full path in Settings")
        case .exited(let status, _, _): return .failed("\(name) curl exited with status \(status)")
        case .launchFailed: return .failed("could not start \(name)")
        }
    }

    /// The request as a curl config file. The reply's status and Retry-After follow its body, a line each.
    static func config(_ request: URLRequest, timeout: TimeInterval) -> String {
        var headers = request.allHTTPHeaderFields ?? [:]
        if request.value(forHTTPHeaderField: "User-Agent") == nil { headers["User-Agent"] = "argus" }
        var lines = ["silent", "url = \(quoted(request.url!.absoluteString))", "request = \(quoted(request.httpMethod ?? "GET"))",
                     "max-time = \(Int(timeout.rounded(.up)))"]
        lines += headers.sorted { $0.key < $1.key }.map { "header = \(quoted("\($0.key): \($0.value)"))" }
        if let body = request.httpBody { lines.append("data-raw = \(quoted(String(decoding: body, as: UTF8.self)))") }
        lines.append(#"write-out = "\n%{http_code}\n%header{retry-after}""#)
        return lines.joined(separator: "\n") + "\n"
    }

    private static func quoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    private static func response(_ output: Data) -> HTTPOutcome? {
        guard let last = output.lastIndex(of: 0x0A), let before = output[..<last].lastIndex(of: 0x0A),
              let status = Int(String(decoding: output[(before + 1)..<last], as: UTF8.self)), status > 0 else { return nil }
        let retryAfter = String(decoding: output[(last + 1)...], as: UTF8.self)
        return .response(status: status, headers: retryAfter.isEmpty ? [:] : ["Retry-After": retryAfter], body: Data(output[..<before]))
    }
}
