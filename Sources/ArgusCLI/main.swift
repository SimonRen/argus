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

// The app moves a Magpie Lite folder over only while Argus has none, so the CLI never creates it first.
guard fm.fileExists(atPath: supportRoot.path) || arguments.contains(where: { ["-h", "--help", "help", "-V", "--version"].contains($0) }) else {
    fail("Argus has no saved logins on this Mac yet: open Argus once first.")
}
// A save or switch writes several stores in turn: Ctrl-C or a dropped SSH session must not stop it halfway.
if ArgusCLI.changes(arguments) {
    for sig in [SIGINT, SIGHUP, SIGTERM, SIGPIPE] { signal(sig, SIG_IGN) }
}
let home = fm.homeDirectoryForCurrentUser
// The default profile is the variable unset: ~/.codex, as the app sees it when opened from Finder. A shell's CODEX_HOME
// only picks a profile (ArgusCLI), so it never turns another folder's login into the default's.
let env = ToolEnvironment(home: home, codexHome: home.appending(path: ".codex", directoryHint: .isDirectory), user: NSUserName(),
                          keychain: .login, security: SecurityCLI())
let vault: Vault
do {
    vault = try Vault(supportRoot: supportRoot)
} catch {
    fail("Argus can't open its vault: \(error)")
}
// The app's settings (its profiles): `.standard` when the CLI's main bundle is the app itself, else the app's domain by name.
let appID = "io.github.simonren.Argus"
let defaults = Bundle.main.bundleIdentifier == appID ? .standard : UserDefaults(suiteName: appID) ?? .standard
let cli = ArgusCLI(env: env, vault: vault, defaults: defaults, processes: .system,
                   readingsFile: supportRoot.appending(path: "readings.json"), shell: ProcessInfo.processInfo.environment,
                   version: version, restartDaemon: { context in await CodexDaemon.restart(context, env: env) },
                   out: { print($0) }, err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) })
let outcome = await cli.run(arguments)
if outcome.changed { notify_post(ArgusCLI.changedNotification) }
exit(outcome.status)
