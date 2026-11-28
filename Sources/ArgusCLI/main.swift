import ArgusCore
import Foundation
import notify

// argus-cli: the live environment for `ArgusCLI` (ArgusCore), as AppDelegate builds the app's. It ships inside Argus.app
// (Contents/MacOS/argus-cli) and runs whether the app is open or not; the vault's per-tool lock keeps the two apart.

let arguments = Array(CommandLine.arguments.dropFirst())
let fm = FileManager.default
let supportRoot = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Argus", directoryHint: .isDirectory)
// Run through a symlink on PATH, Bundle.main is the link's folder: the app is found from the real executable instead.
let app = Bundle.main.executableURL.flatMap { executable in
    Bundle(url: executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
}
let version = app?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(1)
}

if let text = ArgusCLI.informational(arguments, version: version) {
    print(text)
    exit(0)
}
// The app moves a Magpie Lite folder over only while Argus has none, so the CLI never creates it first.
guard fm.fileExists(atPath: supportRoot.path) else { fail("Argus has no saved logins on this Mac yet: open Argus once first.") }

// A save or switch writes several stores in turn: Ctrl-C, Ctrl-Z or a dropped SSH session must not stop it halfway.
// A handler, not SIG_IGN, since `exec` resets handlers: `security` and a restarted Codex daemon start with the defaults.
let held: [Int32] = [SIGINT, SIGHUP, SIGTERM, SIGQUIT, SIGTSTP, SIGPIPE]
if ArgusCLI.changes(arguments) {
    for sig in held { signal(sig) { _ in } }
}

// The app's settings (its profiles): `.standard` when the CLI's main bundle is the app itself, else the app's domain by name.
let appID = "io.github.simonren.Argus"
let defaults = Bundle.main.bundleIdentifier == appID ? .standard : UserDefaults(suiteName: appID) ?? .standard
let home = fm.homeDirectoryForCurrentUser
// The default profile is the folder the app reads as its default (recorded at its launch), else ~/.codex. A shell's
// CODEX_HOME only picks a profile (ArgusCLI), so it never turns another folder's login into the default's.
let codexHome = defaults.string(forKey: ArgusCLI.codexHomeKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? home.appending(path: ".codex", directoryHint: .isDirectory)
let env = ToolEnvironment(home: home, codexHome: codexHome, user: NSUserName(), keychain: .login, security: SecurityCLI())
let vault: Vault
do {
    vault = try Vault(supportRoot: supportRoot)
} catch {
    fail("Argus can't open its vault: \(error)")
}
let cli = ArgusCLI(env: env, vault: vault, defaults: defaults, processes: .system,
                   readingsFile: supportRoot.appending(path: "readings.json"), shell: ProcessInfo.processInfo.environment,
                   version: version, restartDaemon: { context in
                       // The switch is written: the app hears of it now, and the restart (up to minutes) can be interrupted.
                       notify_post(ArgusCLI.changedNotification)
                       for sig in held { signal(sig, SIG_DFL) }
                       return await CodexDaemon.restart(context, env: env)
                   },
                   out: { print($0) }, err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
                   confirm: isatty(STDIN_FILENO) == 0 ? nil : { question in
                       FileHandle.standardError.write(Data(question.utf8))
                       return ["y", "yes"].contains(readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? "")
                   })
let outcome = await cli.run(arguments)
if outcome.changed { notify_post(ArgusCLI.changedNotification) }
exit(outcome.status)
