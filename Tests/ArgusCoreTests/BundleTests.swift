import Foundation
import Testing
import ArgusCore

/// Package root: three levels above this file (`Tests/ArgusCoreTests/BundleTests.swift`).
fileprivate func packageRoot(filePath: String = #filePath) -> URL {
    URL(fileURLWithPath: filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

fileprivate struct RunResult {
    let status: Int32
    let output: String
}

/// Runs a tool to completion with output captured in a file, so a long build never fills a pipe.
/// The child inherits this process's environment (and so its `PATH`).
fileprivate func run(_ executable: String, _ arguments: [String], in directory: URL, logDir: URL) async throws -> RunResult {
    let logURL = logDir.appendingPathComponent("\(UUID().uuidString).log")
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    let log = try FileHandle(forWritingTo: logURL)
    defer { try? log.close() }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardOutput = log
    process.standardError = log
    process.standardInput = FileHandle.nullDevice

    let status: Int32 = try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { finished in
            continuation.resume(returning: finished.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
        }
    }
    let output = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    return RunResult(status: status, output: output)
}

fileprivate func tail(_ text: String, lines: Int = 40) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
}

@Suite(.serialized)
struct BundleTests {
    @Test(.timeLimit(.minutes(15)))
    func `REQ/F05-AC-5.c6 REQ/F10-AC-10.c8 make build produces a signed menubar-only app bundle with argus-cli inside`() async throws {
        let fm = FileManager.default
        let root = packageRoot()
        let out = fm.temporaryDirectory.appendingPathComponent("argus-bundle-\(UUID().uuidString)", isDirectory: true)
        let logs = fm.temporaryDirectory.appendingPathComponent("argus-bundle-logs-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: out)
            try? fm.removeItem(at: logs)
        }

        let scratch = root.appendingPathComponent(".build-bundle-test", isDirectory: true)
        let build = try await run(
            "/usr/bin/make",
            ["build", "SCRATCH=\(scratch.path)", "OUT=\(out.path)"],
            in: root,
            logDir: logs
        )
        try #require(build.status == 0, "make build exited \(build.status):\n\(tail(build.output))")

        let app = out.appendingPathComponent("Argus.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)

        // The executable.
        let executable = contents.appendingPathComponent("MacOS/Argus")
        var isDirectory: ObjCBool = false
        let executableExists = fm.fileExists(atPath: executable.path, isDirectory: &isDirectory)
        #expect(executableExists && !isDirectory.boolValue && fm.isExecutableFile(atPath: executable.path),
                "Contents/MacOS/Argus is not an executable file")

        // argus-cli beside it, signed with the bundle, its version the bundle's.
        let cli = contents.appendingPathComponent("MacOS/argus-cli")
        #expect(fm.isExecutableFile(atPath: cli.path), "Contents/MacOS/argus-cli is not an executable file")
        let cliVerify = try await run("/usr/bin/codesign", ["--verify", "--strict", cli.path], in: root, logDir: logs)
        #expect(cliVerify.status == 0, "codesign --verify argus-cli exited \(cliVerify.status):\n\(tail(cliVerify.output))")
        let cliVersion = try await run(cli.path, ["--version"], in: root, logDir: logs)
        let stamped = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(cliVersion.status == 0 && cliVersion.output.trimmingCharacters(in: .whitespacesAndNewlines) == stamped,
                "argus-cli --version printed \(cliVersion.output), not \(stamped)")

        // The icon.
        let icon = contents.appendingPathComponent("Resources/AppIcon.icns")
        var iconIsDirectory: ObjCBool = false
        let iconExists = fm.fileExists(atPath: icon.path, isDirectory: &iconIsDirectory)
        #expect(iconExists && !iconIsDirectory.boolValue, "Contents/Resources/AppIcon.icns is missing")

        // Info.plist with LSUIElement true.
        let plistURL = contents.appendingPathComponent("Info.plist")
        let plistData = try #require(fm.contents(atPath: plistURL.path), "Contents/Info.plist is missing")
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
            "Contents/Info.plist is not a dictionary"
        )
        #expect((plist["LSUIElement"] as? Bool) == true, "LSUIElement is not true")
        // The version comes from the VERSION file; the build number is the commit count.
        let version = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect((plist["CFBundleShortVersionString"] as? String) == version, "CFBundleShortVersionString is not \(version)")
        let buildNumber = plist["CFBundleVersion"] as? String
        #expect(buildNumber.flatMap(Int.init).map { $0 >= 0 } == true, "CFBundleVersion is not a number: \(buildNumber ?? "missing")")

        // The updater: Sparkle embedded without its XPC services, and pointed at the GitHub release feed.
        let sparkle = contents.appendingPathComponent("Frameworks/Sparkle.framework/Versions/B")
        #expect(fm.isExecutableFile(atPath: sparkle.appendingPathComponent("Sparkle").path), "Sparkle.framework is not embedded")
        #expect(!fm.fileExists(atPath: sparkle.appendingPathComponent("XPCServices").path), "Sparkle's XPC services are embedded")
        #expect((plist["SUFeedURL"] as? String) == "https://github.com/SimonRen/argus/releases/latest/download/appcast.xml")
        #expect((plist["SUPublicEDKey"] as? String)?.isEmpty == false, "SUPublicEDKey is missing")

        // The signature verifies, the embedded framework's included.
        let verify = try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], in: root, logDir: logs)
        #expect(verify.status == 0, "codesign --verify exited \(verify.status):\n\(tail(verify.output))")

        // The binary records the SDK it was built with, not the deployment target: macOS 26 runs an app that says
        // "SDK 15" in its old-SDK compatibility mode.
        let buildVersion = try await run("/usr/bin/xcrun", ["vtool", "-show-build", executable.path], in: root, logDir: logs)
        let sdk = buildVersion.output.split(separator: "\n")
            .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("sdk ") }
            .flatMap { $0.split(separator: " ").last?.split(separator: ".").first }
            .flatMap { Int($0) }
        #expect((sdk ?? 0) >= 26, "the binary's SDK version is not 26 or later:\n\(tail(buildVersion.output))")
    }
}
