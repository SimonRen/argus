import Foundation
import Testing
import ArgusCore

@MainActor @Suite struct CommandLineToolTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "argus-cli-link-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var link: URL { root.appending(path: "home/.local/bin/argus-cli") }
    private var target: URL { root.appending(path: "Argus.app/Contents/MacOS/argus-cli") }
    private func tool() -> CommandLineTool { CommandLineTool(link: link, target: target, home: root.appending(path: "home")) }

    @Test func `REQ/F10-AC-10.c11 Install links argus-cli into ~/.local/bin, making the folder`() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = tool()
        #expect(cli.status == .notInstalled && cli.buttonTitle == "Install")
        #expect(cli.text == "Run Argus from a shell: links argus-cli into ~/.local/bin/argus-cli.")
        cli.install()
        #expect(cli.status == .installed && cli.buttonTitle == nil && cli.problem == nil)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(tool().status == .installed)
    }

    @Test func `REQ/F10-AC-10.c11 a link to another copy is replaced, a file Argus didn't make never is`() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Applications/Old Argus.app/Contents/MacOS/argus-cli")
        let cli = tool()
        #expect(cli.status == .otherCopy("/Applications/Old Argus.app/Contents/MacOS/argus-cli") && cli.buttonTitle == "Link This Copy")
        cli.install()
        #expect(cli.status == .installed)

        try FileManager.default.removeItem(at: link)
        try Data("#!/bin/sh\n".utf8).write(to: link)
        cli.refresh()
        #expect(cli.status == .notALink && cli.buttonTitle == nil)
        cli.install()
        #expect(cli.problem == "~/.local/bin/argus-cli is a file Argus didn't make. Move it away, then install again.")
        #expect(try String(contentsOf: link, encoding: .utf8) == "#!/bin/sh\n")
    }
}
