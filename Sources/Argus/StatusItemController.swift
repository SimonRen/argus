import AppKit
import ArgusCore
import Observation

struct PopoverWarmup {
    private(set) var didWarm = false

    @discardableResult
    mutating func attempt(isReady: Bool, _ warm: () -> Bool) -> Bool {
        guard !didWarm else { return true }
        guard isReady else { return false }
        guard warm() else { return false }
        didWarm = true
        return true
    }
}

/// Keeps one observation armed for a redraw however it was called. An observation lasts until its first change, so a
/// redraw called for another reason (the menubar's appearance, about four times per popover open and close) left the
/// previous one armed beside it, and each state change then redrew once per such call since launch.
@MainActor final class RedrawTracking {
    private var generation = 0

    /// `build`'s result; `onChange` runs once, on the main actor, after what it read changes, unless `track` ran again since.
    func track<T>(_ build: () -> T, onChange: @escaping @MainActor @Sendable () -> Void) -> T {
        generation += 1
        let armed = generation
        return withObservationTracking(build) { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == armed else { return }
                onChange()
            }
        }
    }
}

/// Owns the status item and redraws it whenever the summary, a Show-in-menubar choice or the menubar's appearance changes.
@MainActor final class StatusItemController: NSObject, NSPopoverDelegate {
    let item: NSStatusItem
    private let state: AppState
    private let preferences: MenuBarPreferences
    private let redraws = RedrawTracking()
    private var appearanceObservation: NSKeyValueObservation?
    private var activation: NSObjectProtocol?
    /// Clicks in other apps, and clicks and Esc in this one, while the popover is shown.
    private var outsideClicks: Any?
    private var localEvents: Any?
    private var popover: NSPopover?
    /// Holds the hosting view in a hidden window until the popover is first shown, so AppKit/SwiftUI bridge setup is off the click path.
    private var warmWindow: NSWindow?
    private var screen: PopoverScreen?
    private var openManager: () -> Void = {}
    private var popoverWarmup = PopoverWarmup()

    init(state: AppState, preferences: MenuBarPreferences) {
        self.state = state
        self.preferences = preferences
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(clicked)
            appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.render() }
            }
        }
        render()
    }

    /// One popover hosting `content`; with no status item window, clicks open the manager instead.
    func attach(popover content: NSViewController, screen: PopoverScreen, openManager: @escaping () -> Void) {
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.contentViewController = content
        popover.delegate = self
        self.popover = popover
        let warmWindow = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 392, height: 600),
                                  styleMask: .borderless, backing: .buffered, defer: false)
        warmWindow.isReleasedWhenClosed = false
        warmWindow.contentViewController = content
        warmWindow.orderOut(nil)
        warmWindow.contentView?.layoutSubtreeIfNeeded()
        self.warmWindow = warmWindow
        // Activation can land after the popover is shown; it takes key then, or it keeps the inactive look.
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let popover = self?.popover, popover.isShown else { return }
                popover.contentViewController?.view.window?.makeKey()
            }
        }
        self.screen = screen
        self.openManager = openManager
    }

    @objc private func clicked() { togglePopover() }

    /// Builds the popover window once after launch, before the first status-item click.
    @discardableResult
    func prewarmPopover() -> Bool {
        guard let popover, let button = item.button else { return false }
        let warmed = popoverWarmup.attempt(isReady: button.window != nil) {
            guard !popover.isShown else { return true }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            let didShow = popover.contentViewController?.view.window != nil
            popover.performClose(nil)
            return didShow
        }
        if warmed { warmWindow = nil }
        return warmed
    }

    func togglePopover() {
        guard let popover else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item.button, button.window != nil else {
            openManager()
            return
        }
        // The popover's glass looks different until its window is key, which needs the app active when it opens;
        // the cooperative `activate()` can be refused here, leaving the inactive look until the first click.
        // known-ceiling: `activate(ignoringOtherApps:)` is marked to-be-deprecated → when it warns, find the replacement.
        if let frame = (button.window?.screen ?? NSScreen.main)?.visibleFrame { screen?.visibleHeight = frame.height }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installDismissal()
    }

    /// The popover closes only here. On macOS 26 a press on the status item goes to another process and closed a transient
    /// popover before the button's action ran on release, which then reopened it; that press is left to the action.
    private func installDismissal() {
        let downs: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: downs) { [weak self] event in
            let location = event.locationInWindow, isLeft = event.type == .leftMouseDown
            MainActor.assumeIsolated {
                guard let self else { return }
                if isLeft, self.item.button?.window?.frame.contains(location) == true { return }
                self.closePopover()
            }
        }
        localEvents = NSEvent.addLocalMonitorForEvents(matching: downs.union(.keyDown)) { [weak self] event in
            let window = event.window, type = event.type, isEscape = type == .keyDown && event.keyCode == 53
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, let panel = self.popover?.contentViewController?.view.window else { return false }
                if type == .keyDown {
                    guard isEscape, window === panel else { return false }
                    self.closePopover()
                    return true
                }
                if window === panel || (type == .leftMouseDown && window === self.item.button?.window) { return false }
                self.closePopover()
                return false
            }
            return consumed ? nil : event
        }
    }

    func closePopover() { popover?.performClose(nil) }

    func popoverDidClose(_ notification: Notification) {
        for monitor in [outsideClicks, localEvents].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
        outsideClicks = nil
        localEvents = nil
    }

    /// Draws the current summary and re-arms observation of everything it read.
    private func render() {
        let summary = redraws.track {
            MenuBarSummary.build(Tool.allCases.flatMap(state.contexts).map(state.snapshot), fiveHour: preferences.showsFiveHour,
                               modelWindows: state.autoSwitch.modelWindows, isShown: preferences.isShown)
        } onChange: { [weak self] in
            self?.render()
        }
        guard let button = item.button else { return }
        button.image = summary.showsGlyphOnly ? Self.glyph() : Self.image(summary)
        button.setAccessibilityLabel(summary.accessibilityLabel)
    }

    // MARK: - Drawing (DEC-10)

    /// `mark` is the letter fallback's box; a tool icon's box is 20 pt, so with its 10 % margin per side the glyph itself is a standard 16 pt menubar icon.
    /// The system already spaces status items apart, so the side padding is small; the tool icons carry about 10 % empty
    /// margin per side, so the icon-to-value gap and the gap between tools are drawn tighter than they read.
    private static let padding: CGFloat = 2, mark: CGFloat = 14, iconMark: CGFloat = 20, gap: CGFloat = 1, spacing: CGFloat = 5, height: CGFloat = 22
    /// The menu bar's own font (size and regular weight), with digits of equal width so values don't shift as they change.
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
    /// The 5 h over 7 d rows: two lines fit the 22 pt button.
    private static let stackedFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    private static let letterFont = NSFont.systemFont(ofSize: 8.5, weight: .heavy)

    /// A white-silhouette tool icon filled with `color`.
    private static func tinted(_ glyph: NSImage, _ color: NSColor) -> NSImage {
        NSImage(size: glyph.size, flipped: false) { rect in
            glyph.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// A value over 85 % used, light or dark to match the menu bar.
    private static let low = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0x8A / 255, blue: 0x8A / 255, alpha: 1)
            : NSColor(srgbRed: 0xC2 / 255, green: 0x36 / 255, blue: 0x2F / 255, alpha: 1)
    }

    /// One non-template image whose colours resolve when it is drawn, in the button's own appearance, so the first frame
    /// after launch already matches the menu bar (resolving them up front drew a light-mode image until the button settled).
    static func image(_ summary: MenuBarSummary) -> NSImage {
        let label = NSColor.labelColor
        let widths = summary.segments.map { segment in
            segment.fiveHour.map { max(width($0.text, stackedFont), width(segment.sevenDay.text, stackedFont)) } ?? width(segment.sevenDay.text)
        }
        let glyphs = summary.segments.map { ToolIcon.glyph($0.tool).map { tinted($0, label) } }
        let marks = glyphs.map { $0 == nil ? mark : iconMark }
        let total = padding * 2 + zip(marks, widths).reduce(0) { $0 + $1.0 + gap + $1.1 } + spacing * CGFloat(max(0, widths.count - 1))
        let image = NSImage(size: NSSize(width: ceil(total), height: height), flipped: false) { _ in
            var x = padding
            for (((segment, valueWidth), glyph), markWidth) in zip(zip(zip(summary.segments, widths), glyphs), marks) {
                if let glyph {
                    glyph.draw(in: NSRect(x: x, y: (height - iconMark) / 2, width: iconMark, height: iconMark))
                } else {
                    let square = NSRect(x: x + 0.75, y: (height - mark) / 2 + 0.75, width: mark - 1.5, height: mark - 1.5)
                    let path = NSBezierPath(roundedRect: square, xRadius: 4, yRadius: 4)
                    path.lineWidth = 1.5
                    label.setStroke()
                    path.stroke()
                    let letter = NSAttributedString(string: segment.letter, attributes: [.font: letterFont, .foregroundColor: label])
                    let size = letter.size()
                    letter.draw(at: NSPoint(x: x + (mark - size.width) / 2, y: capCentred(letterFont, in: height)))
                }
                x += markWidth + gap
                // One row centred in the button, or 5 h over 7 d, each right-aligned and centred in its half.
                let rows: [(MenuBarValue, bottom: CGFloat, height: CGFloat)] = segment.fiveHour.map { [($0, height / 2, height / 2), (segment.sevenDay, 0, height / 2)] } ?? [(segment.sevenDay, 0, height)]
                for (value, bottom, rowHeight) in rows {
                    let font = segment.fiveHour == nil ? valueFont : stackedFont
                    let text = NSAttributedString(string: value.text, attributes: [.font: font, .foregroundColor: value.severity == .low ? low : label])
                    text.draw(at: NSPoint(x: x + valueWidth - text.size().width, y: bottom + capCentred(font, in: rowHeight)))
                }
                x += valueWidth + spacing
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The draw origin that centres digits and capitals by their cap height: centring the line box sits them high, since
    /// it keeps room below the baseline for descenders they don't have. The origin is the descender below the baseline.
    private static func capCentred(_ font: NSFont, in rowHeight: CGFloat) -> CGFloat {
        (rowHeight - font.capHeight) / 2 + font.descender
    }

    private static func width(_ text: String, _ font: NSFont = valueFont) -> CGFloat {
        ceil(NSAttributedString(string: text, attributes: [.font: font]).size().width)
    }

    /// The app glyph: three rising rounded bars, as a template image.
    static func glyph() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let barWidth: CGFloat = 4
            let gap: CGFloat = 2
            let heights: [CGFloat] = [7, 11, 15]
            let originX = (size.width - (3 * barWidth + 2 * gap)) / 2
            let baseline: CGFloat = 1.5
            NSColor.black.setFill()
            for (index, height) in heights.enumerated() {
                let rect = NSRect(x: originX + CGFloat(index) * (barWidth + gap), y: baseline, width: barWidth, height: height)
                NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
