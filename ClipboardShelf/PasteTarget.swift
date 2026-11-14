import AppKit
import Darwin

private struct FixtureArguments {
    let pasteboardName: NSPasteboard.Name
    let reportURL: URL
    let expected: String

    init() throws {
        var values: [String: String] = [:]
        var arguments = CommandLine.arguments.dropFirst().makeIterator()
        while let key = arguments.next() {
            guard ["--pasteboard", "--report", "--expected"].contains(key),
                  values[key] == nil, let value = arguments.next() else {
                throw FixtureError.invalidArguments
            }
            values[key] = value
        }
        guard let name = values["--pasteboard"],
              name.hasPrefix("ClipboardShelf.UI."),
              name.count > "ClipboardShelf.UI.".count,
              name != NSPasteboard.Name.general.rawValue,
              let path = values["--report"], path.hasPrefix("/"),
              !path.contains("\0"),
              let executable = Bundle.main.executableURL else {
            throw FixtureError.invalidArguments
        }

        // The separately built app lives directly in native-hotkeys/build.
        // Also permit a compile-check executable directly in that same build.
        let bundle = Bundle.main.bundleURL
        let build = (bundle.pathExtension == "app"
                     ? bundle.deletingLastPathComponent()
                     : executable.deletingLastPathComponent()).standardizedFileURL
        guard build.lastPathComponent == "build",
              build.deletingLastPathComponent().lastPathComponent == "native-hotkeys" else {
            throw FixtureError.invalidArguments
        }
        let smoke = build.appendingPathComponent("ui-smoke", isDirectory: true)
        let report = URL(fileURLWithPath: path).standardizedFileURL
        let directory = report.deletingLastPathComponent()
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard report.pathExtension.lowercased() == "json",
              UUID(uuidString: directory.lastPathComponent) != nil,
              directory.deletingLastPathComponent().path == smoke.path,
              fm.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              // Reject symlink escapes, including a preexisting report symlink.
              smoke.resolvingSymlinksInPath().path == smoke.path,
              report.resolvingSymlinksInPath().path == report.path else {
            throw FixtureError.invalidArguments
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        pasteboardName = NSPasteboard.Name(name)
        reportURL = report
        expected = values["--expected"] ?? "Synthetic direct paste verification"
    }
}

private enum FixtureError: Error {
    case invalidArguments
}

private struct FixtureReport: Encodable {
    let ready: Bool
    let pasteCount: Int
    let receivedCharacters: Int
    let hasText: Bool
    let pastedExpectedText: Bool
}

@MainActor
private final class FixtureTextView: NSTextView {
    var fixturePasteboard: NSPasteboard!
    var didPaste: (() -> Void)?

    override func paste(_ sender: Any?) {
        // Never call super: NSTextView's implementation reads the general board.
        guard let text = fixturePasteboard.string(forType: .string) else { return }
        insertText(text, replacementRange: selectedRange())
        didPaste?()
    }

    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        // Inherited Paste validation may inspect the general clipboard. Keep
        // Paste enabled even if that board is empty; paste() checks our board.
        item.action == #selector(paste(_:)) ||
        item.action == #selector(pasteAsPlainText(_:)) ||
        item.action == #selector(pasteAsRichText(_:))
    }

    // Keep the editable fixture from publishing text to the general board, too.
    override func copy(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
}

@MainActor
private final class PasteFixtureDelegate: NSObject, NSApplicationDelegate {
    private let arguments: FixtureArguments
    private let textView = FixtureTextView(frame: .zero)
    private var window: NSWindow!
    private var readinessTimer: Timer?
    private var ready = false
    private var pasteCount = 0

    init(arguments: FixtureArguments) {
        self.arguments = arguments
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu(title: "Paste Fixture")
        appMenu.addItem(withTitle: "Quit Paste Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem()
        menu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editItem.submenu = editMenu
        NSApp.mainMenu = menu

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "ClipboardShelf Paste Fixture"
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        textView.frame = scroll.contentView.bounds
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: scroll.contentSize.width,
                                                      height: .greatestFiniteMagnitude)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = .systemFont(ofSize: 16)
        textView.setAccessibilityIdentifier("ClipboardShelf.PasteFixture.Text")
        textView.fixturePasteboard = NSPasteboard(name: arguments.pasteboardName)
        textView.didPaste = { [weak self] in
            guard let self else { return }
            self.pasteCount += 1
            self.writeReport()
        }
        scroll.documentView = textView
        textView.unregisterDraggedTypes()
        window.contentView = scroll
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        NSApp.activate(ignoringOtherApps: true)

        // Activation is asynchronous. Publish readiness only once AppKit has
        // actually made the visible window and its editor the keyboard target.
        readinessTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishReadiness() }
        }
    }

    private func publishReadiness() {
        guard NSApp.isActive, window.isVisible, window.isKeyWindow,
              window.firstResponder === textView else { return }
        ready = true
        readinessTimer?.invalidate()
        readinessTimer = nil
        writeReport()
    }

    private func writeReport() {
        let report = FixtureReport(ready: ready, pasteCount: pasteCount,
                                   receivedCharacters: textView.string.count,
                                   hasText: !textView.string.isEmpty,
                                   pastedExpectedText: pasteCount > 0 && textView.string == arguments.expected)
        do {
            // main() installs a private umask before Foundation creates the
            // atomic replacement file, so it is private even before chmod.
            try JSONEncoder().encode(report).write(to: arguments.reportURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: arguments.reportURL.path)
        } catch {
            fixtureFailure("Paste fixture report write failed.\n", status: 1)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private func fixtureFailure(_ message: String, status: Int32) -> Never {
    // Only fixed diagnostics: never interpolate arguments or received text.
    FileHandle.standardError.write(Data(message.utf8))
    exit(status)
}

@main
private enum PasteFixtureMain {
    @MainActor
    static func main() {
        umask(0o077)
        let arguments: FixtureArguments
        do {
            arguments = try FixtureArguments()
        } catch {
            fixtureFailure("Paste fixture requires a private UI pasteboard and an existing build/ui-smoke/UUID JSON report directory.\n", status: 2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = PasteFixtureDelegate(arguments: arguments)
        app.delegate = delegate
        // No SIGTERM handler: Process.terminate() retains its normal semantics.
        withExtendedLifetime(delegate) { app.run() }
    }
}
