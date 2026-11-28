import Foundation
import Observation

/// Settings' "Command-line tool" row: a symlink at `link` (`~/.local/bin/argus-cli`, no admin rights needed) to the
/// argus-cli inside this copy of the app, so it updates with the app.
@MainActor @Observable public final class CommandLineTool {
    public enum Status: Sendable, Equatable {
        case notInstalled
        case installed
        /// A link to another path: another copy of Argus, or one moved or deleted since.
        case otherCopy(String)
        /// A file or folder Argus didn't make; it is never replaced.
        case notALink
    }

    public private(set) var status: Status = .notInstalled
    /// Why the last install failed, until the next one.
    public private(set) var problem: String?

    @ObservationIgnored let link: URL
    @ObservationIgnored let target: URL
    @ObservationIgnored let shownLink: String

    /// `home` only shortens the path shown ("~/.local/bin/argus-cli").
    public init(link: URL, target: URL, home: URL) {
        self.link = link
        self.target = target
        let path = link.path, homePath = home.path
        shownLink = path.hasPrefix(homePath + "/") ? "~" + path.dropFirst(homePath.count) : path
        refresh()
    }

    public func refresh() {
        let fm = FileManager.default
        if let destination = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            let resolved = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path
            status = resolved == target.standardizedFileURL.path ? .installed : .otherCopy(destination)
        } else if (try? fm.attributesOfItem(atPath: link.path)) != nil {
            status = .notALink
        } else {
            status = .notInstalled
        }
    }

    /// Links `link` to this copy's argus-cli, creating its folder and replacing a link elsewhere.
    public func install() {
        refresh()
        let fm = FileManager.default
        do {
            switch status {
            case .installed:
                break
            case .notALink:
                problem = "\(shownLink) is a file Argus didn't make. Move it away, then install again."
                return
            case .otherCopy:
                try fm.removeItem(at: link)
                fallthrough
            case .notInstalled:
                try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: link, withDestinationURL: target)
            }
            problem = nil
        } catch {
            problem = "Couldn't link \(shownLink): \(error.localizedDescription)"
        }
        refresh()
    }

    /// The row's line under its title.
    public var text: String {
        if let problem { return problem }
        return switch status {
        case .notInstalled: "Run Argus from a shell: links argus-cli into \(shownLink)."
        case .installed: "Linked at \(shownLink). Your shell needs ~/.local/bin on its PATH."
        case .otherCopy(let destination): "\(shownLink) runs another copy: \(destination)."
        case .notALink: "\(shownLink) is a file Argus didn't make."
        }
    }

    /// The row's button; nil when there is nothing to do.
    public var buttonTitle: String? {
        switch status {
        case .notInstalled: "Install"
        case .otherCopy: "Link This Copy"
        case .installed, .notALink: nil
        }
    }
}
