import AppKit
import ArgusCore
import SwiftUI

/// The Settings window: titled and closable, sized to its content.
@MainActor final class SettingsWindowController {
    private let makeView: () -> AnyView
    private var window: NSWindow?

    init(makeView: @escaping () -> AnyView) {
        self.makeView = makeView
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingController(rootView: makeView())
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable]
        window.title = "Settings"
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}

/// Polling, launch at login, auto-switch, the command-line tool and updates (ui/manager-redesign/Settings.dc.html).
struct SettingsView: View {
    let state: AppState
    let commands: AccountCommands
    let autoSwitcher: AutoSwitcher
    let loginItem: LoginItemController
    let commandLineTool: CommandLineTool
    let updater: Updater
    @Environment(\.colorScheme) private var scheme
    @AppStorage(CommandRoute.key) private var requestCommand = ""
    @State private var commandDraft = UserDefaults.standard.string(forKey: CommandRoute.key) ?? ""

    var body: some View {
        let t = Theme(scheme)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        VStack(spacing: 16) {
            card(t) {
                row(height: 56) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Refresh every").font(.system(size: 13, weight: .medium))
                        Text("Accounts in use. Others refresh about every 30 min.").font(.system(size: 11.5)).foregroundStyle(t.ter)
                    }
                    Spacer()
                    Picker("Refresh interval", selection: Binding(get: { state.intervalMinutes }, set: { commands.setInterval($0) })) {
                        ForEach(AppState.intervals, id: \.self) { Text("\($0) min").tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize().help("How often the accounts in use are polled")
                }
                t.hair.frame(height: 1)
                row(height: 56) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Launch at login").font(.system(size: 13, weight: .medium))
                        Text(loginItem.message ?? "Argus needs to be in your Applications folder.").font(.system(size: 11.5))
                            .foregroundStyle(loginItem.message == nil ? t.ter : t.deadText).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("Launch at login", isOn: Binding(get: { loginItem.isOn }, set: { on in Task { await loginItem.set(on) } }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(t.action).disabled(loginItem.isChanging)
                }
            }
            autoSwitchCard(t)
            card(t) {
                row(height: 56) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Send requests through").font(.system(size: 13, weight: .medium))
                        Text("A command put before curl for usage and sign-in renewal requests. Empty sends them directly.")
                            .font(.system(size: 11.5)).foregroundStyle(t.ter).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    TextField("Send requests through", text: $commandDraft, prompt: Text("corp-proxy"))
                        .textFieldStyle(.roundedBorder).labelsHidden().autocorrectionDisabled().frame(width: 150)
                        .onSubmit { applyCommand() }
                        .help("For example corp-proxy, or NAME=value corp-proxy")
                    Button("Apply") { applyCommand() }.disabled(commandDraft == requestCommand)
                }
            }
            card(t) {
                row(height: 56) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Command-line tool").font(.system(size: 13, weight: .medium))
                        Text(commandLineTool.text).font(.system(size: 11.5))
                            .foregroundStyle(commandLineTool.problem == nil ? t.ter : t.deadText).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if let title = commandLineTool.buttonTitle { Button(title) { commandLineTool.install() } }
                }
            }
            card(t) {
                row(height: 52) {
                    Text("Argus").font(.system(size: 13, weight: .medium))
                    Text("Version \(version)").font(.system(size: 12.5)).foregroundStyle(t.ter)
                    Spacer()
                    Button("Check for Updates…") { updater.checkForUpdates() }
                }
                t.hair.frame(height: 1)
                row(height: 48) {
                    Text("Check for updates automatically").font(.system(size: 13, weight: .medium))
                    Spacer()
                    Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(t.action)
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(t.text)
        .background(t.win)
        .onAppear { commandLineTool.refresh() }
    }

    /// Kept only once applied, so a poll never runs a half-typed command.
    private func applyCommand() {
        commandDraft = commandDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        requestCommand = commandDraft
    }

    /// Per-tool switches, the threshold, model windows and the Codex restart (F-11).
    private func autoSwitchCard(_ t: Theme) -> some View {
        let settings = state.autoSwitch
        return card(t) {
            row(height: 56) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Auto-switch").font(.system(size: 13, weight: .medium))
                    Text("When a profile's live account reaches the threshold on its 5-hour or 7-day limit, Argus switches it to the saved account with the most room left. Runs while Argus is open.")
                        .font(.system(size: 11.5)).foregroundStyle(t.ter).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(Tool.allCases, id: \.self) { tool in
                t.hair.frame(height: 1)
                row(height: 44) {
                    Text(tool.displayName).font(.system(size: 13))
                    Spacer()
                    Toggle("Auto-switch \(tool.displayName)", isOn: Binding(get: { settings.tools.contains(tool) }, set: { on in
                        if on { SystemNotifications.ask() }
                        autoSwitcher.setEnabled(tool, on)
                    }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(t.action)
                }
            }
            t.hair.frame(height: 1)
            row(height: 48) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Switch at").font(.system(size: 13, weight: .medium))
                    Text("An account can have its own, from its ••• menu in the manager.").font(.system(size: 11.5)).foregroundStyle(t.ter)
                }
                Spacer()
                Picker("Switch at", selection: Binding(get: { settings.threshold }, set: { autoSwitcher.setThreshold($0) })) {
                    ForEach(AutoSwitchSettings.thresholds, id: \.self) { Text("\($0)%").tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().help("Used share of the 5-hour or 7-day limit that triggers a switch")
            }
            t.hair.frame(height: 1)
            row(height: 56) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Also per-model weekly limits").font(.system(size: 13, weight: .medium))
                    Text("Count limits like Claude's Fable 7d and Antigravity's other model groups too.").font(.system(size: 11.5)).foregroundStyle(t.ter)
                }
                Spacer()
                Toggle("Also per-model weekly limits", isOn: Binding(get: { settings.modelWindows }, set: { autoSwitcher.setModelWindows($0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(t.action)
            }
            t.hair.frame(height: 1)
            row(height: 56) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Restart the Codex app-server").font(.system(size: 13, weight: .medium))
                    Text("After an automatic Codex switch, so open sessions move over; running replies finish first.").font(.system(size: 11.5)).foregroundStyle(t.ter)
                }
                Spacer()
                Toggle("Restart the Codex app-server", isOn: Binding(get: { settings.restartCodex }, set: { autoSwitcher.setRestartCodex($0) }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).tint(t.action)
            }
        }
    }

    private func card(_ t: Theme, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0, content: content)
            .background(t.tableCard).clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(t.hair, lineWidth: 1))
    }

    private func row(height: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 10, content: content)
            .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 8).frame(minHeight: height)
    }
}
