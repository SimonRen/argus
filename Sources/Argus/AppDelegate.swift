import AppKit
import ArgusCore
import notify
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var instanceLock: InstanceLock?
    private var poller: Poller?
    private var statusItem: StatusItemController?
    private var commands: AccountCommands?
    private var autoSwitcher: AutoSwitcher?
    private var manager: ManagerWindowController?
    private var settings: SettingsWindowController?

    static func main() {
        let delegate = AppDelegate()
        let app = NSApplication.shared
        app.delegate = delegate
        // The application holds its delegate weakly.
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.makeMainMenu()

        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let supportRoot = support.appending(path: "Argus", directoryHint: .isDirectory)
        Self.adoptFormerName(support: support, supportRoot: supportRoot)
        guard let lock = InstanceLock.acquire(supportRoot: supportRoot) else {
            // Another copy already runs and owns the vault; with none running, the folder itself can't be opened.
            let copies = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count
            if copies <= 1 {
                let alert = NSAlert()
                alert.messageText = "Argus can't open its folder"
                alert.informativeText = supportRoot.path
                alert.runModal()
            }
            NSApp.terminate(nil)
            return
        }
        instanceLock = lock

        let home = fm.homeDirectoryForCurrentUser
        // known-ceiling: a Finder-launched app does not see a shell-only CODEX_HOME → when the owner sets one.
        let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? home.appending(path: ".codex", directoryHint: .isDirectory)
        let env = ToolEnvironment(home: home, codexHome: codexHome, user: NSUserName(), keychain: .login, security: SecurityCLI())
        // argus-cli's default Codex profile is this same folder.
        UserDefaults.standard.set(codexHome.path, forKey: ArgusCLI.codexHomeKey)
        let vault: Vault
        do {
            vault = try Vault(supportRoot: supportRoot)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Argus can't open its vault"
            alert.informativeText = "\(error)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        let tools: [any ToolAdapter] = [ClaudeTool(env: env), CodexTool(env: env), AgyTool(env: env)]
        let session = URLSession(configuration: .ephemeral)
        // An app opened from Finder gets a bare PATH, so the usual command folders are added.
        var childEnvironment = ProcessInfo.processInfo.environment
        childEnvironment["PATH"] = [childEnvironment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin", "/usr/local/bin", "/opt/homebrew/bin",
                                    home.appending(path: ".local/bin").path, home.appending(path: "bin").path].joined(separator: ":")
        let route = CommandRoute(environment: childEnvironment) { UserDefaults.standard.string(forKey: CommandRoute.key) }
        let http = HTTPClient(session: session, route: route)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let now: @Sendable () -> Date = { Date() }
        let state = AppState(defaults: .standard, now: now)
        let poller = Poller(state: state, tools: tools, vault: vault,
                            fetcher: AllowanceFetcher(http: http, version: version, now: now),
                            sleeper: TaskSleeper(), now: now, renewer: Renewer(http: HTTPClient(session: session, timeout: Renewer.grantTimeout, route: route), tools: tools, now: now),
                            readingsFile: supportRoot.appending(path: "readings.json"), spacing: 3...10)
        self.poller = poller
        // argus-cli posts this after it changes a profile, a saved account or a live login; the profiles, the vault and
        // the live logins are read again (local stores only).
        var cliToken: Int32 = 0
        notify_register_dispatch(ArgusCLI.changedNotification, &cliToken, .main) { _ in
            Task { @MainActor in
                state.reloadContexts()
                await poller.reloadVault()
                await poller.rereadLive()
            }
        }
        let switcher = Switcher(env: env, vault: vault, processes: .system)
        let commands = AccountCommands(state: state, poller: poller, vault: vault, tools: tools, switcher: switcher) { context in
            await CodexDaemon.restart(context, env: env)
        }
        self.commands = commands
        let autoSwitcher = AutoSwitcher(state: state, poller: poller, commands: commands, now: now, notify: SystemNotifications.post)
        self.autoSwitcher = autoSwitcher
        // After sleep, readings from before it may be out of date (a window may have reset): none drives a switch.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { autoSwitcher.didWake() }
        }
        let preferences = MenuBarPreferences(defaults: .standard)
        let loginItem = LoginItemController(service: SMAppServiceLoginItem())
        let updater = Updater()
        let commandLineTool = CommandLineTool(link: home.appending(path: ".local/bin/argus-cli"),
                                              target: Bundle.main.bundleURL.appending(path: "Contents/MacOS/argus-cli"), home: home)
        settings = SettingsWindowController(makeView: {
            AnyView(SettingsView(state: state, commands: commands, autoSwitcher: autoSwitcher, loginItem: loginItem, commandLineTool: commandLineTool, updater: updater))
        })
        manager = ManagerWindowController(makeView: { [weak self] in
            AnyView(ManagerView(state: state, commands: commands, autoSwitcher: autoSwitcher, preferences: preferences) { self?.showSettings(nil) })
        }, onClose: { commands.closeUndo() })
        let statusItem = StatusItemController(state: state, preferences: preferences)
        let screen = PopoverScreen()
        let view = PopoverView(state: state, commands: commands, screen: screen, preferences: preferences, openManager: { [weak self] in self?.openManager() },
                               openSettings: { [weak self] in self?.openSettingsFromPopover() })
        let content = NSHostingController(rootView: view)
        content.sizingOptions = [.preferredContentSize]
        statusItem.attach(popover: content, screen: screen) { [weak self] in self?.openManager() }
        self.statusItem = statusItem
        Task { @MainActor in
            do {
                // Let the first polling batch settle before warming SwiftUI's layout; otherwise its state update dirties the warm layout.
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            for _ in 0..<20 {
                if statusItem.prewarmPopover() { return }
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
            }
        }
        Task {
            await switcher.settleInterruptedSwitch(contexts: state.contexts(.claude))
            poller.start()
        }
    }

    @objc func showSettings(_ sender: Any?) {
        settings?.show()
    }

    private func openSettingsFromPopover() {
        statusItem?.closePopover()
        settings?.show()
    }

    private func openManager() {
        statusItem?.closePopover()
        manager?.show()
    }

    /// The app menu: Settings, Quit, Close, Copy, Paste. An `.accessory` app draws no menu bar, but key equivalents still route here.
    /// The app was Magpie Lite: its folder (the vault) moves over once, and its settings are copied where unset.
    private static func adoptFormerName(support: URL, supportRoot: URL) {
        let fm = FileManager.default
        let former = support.appending(path: "MagpieLite", directoryHint: .isDirectory)
        if !fm.fileExists(atPath: supportRoot.path), fm.fileExists(atPath: former.path) { try? fm.moveItem(at: former, to: supportRoot) }
        guard let settings = UserDefaults.standard.persistentDomain(forName: "io.github.simonren.MagpieLite") else { return }
        for (key, value) in settings where UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Argus",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editItem.submenu = editMenu
        return main
    }
}
