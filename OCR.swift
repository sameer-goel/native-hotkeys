import AppKit
import Vision

func recognize(_ url: URL) throws -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = true
    try VNImageRequestHandler(url: url).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}

func alert(_ message: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.activate(ignoringOtherApps: true)
    let dialog = NSAlert()
    dialog.messageText = "Screenshot OCR"
    dialog.informativeText = message
    dialog.runModal()
}

func showHUD(text: String, duration: TimeInterval = 3.0) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let screen = NSScreen.main ?? NSScreen.screens[0]
    let screenFrame = screen.frame
    let hudWidth: CGFloat = 420
    let hudHeight: CGFloat = 80
    let x = screenFrame.midX - hudWidth / 2
    let y = screenFrame.maxY - 70 - hudHeight
    let hudFrame = NSRect(x: x, y: y, width: hudWidth, height: hudHeight)

    let panel = NSPanel(
        contentRect: hudFrame,
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    panel.isFloatingPanel = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false

    let container = NSVisualEffectView(frame: hudFrame)
    container.material = .hudWindow
    container.blendingMode = .behindWindow
    container.state = .active
    container.wantsLayer = true
    container.layer?.cornerRadius = 16
    container.layer?.masksToBounds = true

    if let image = NSImage(systemSymbolName: "doc.text.magnifyingglass", accessibilityDescription: "OCR") {
        image.size = NSSize(width: 22, height: 22)
        let imageView = NSImageView(frame: NSRect(x: 14, y: 28, width: 24, height: 24))
        imageView.image = image
        imageView.contentTintColor = .secondaryLabelColor
        container.addSubview(imageView)
    }

    let title = NSTextField(labelWithString: "OCR copied")
    title.font = .systemFont(ofSize: 13, weight: .semibold)
    title.textColor = .labelColor
    title.frame = NSRect(x: 46, y: 50, width: hudWidth - 60, height: 18)
    container.addSubview(title)

    let preview = text.replacingOccurrences(of: "\n", with: " ")
    let truncated = preview.count > 120 ? String(preview.prefix(120)) + "…" : preview
    let body = NSTextField(labelWithString: truncated)
    body.font = .systemFont(ofSize: 12)
    body.textColor = .secondaryLabelColor
    body.lineBreakMode = .byTruncatingTail
    body.frame = NSRect(x: 46, y: 24, width: hudWidth - 60, height: 18)
    container.addSubview(body)

    panel.contentView = container
    panel.orderFrontRegardless()

    DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
        panel.orderOut(nil)
        app.setActivationPolicy(.prohibited)
        CFRunLoopStop(CFRunLoopGetMain())
    }

    app.run()
}

do {
    if CommandLine.arguments.contains("--self-test") {
        let image = NSImage(size: NSSize(width: 1000, height: 160))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 1000, height: 160).fill()
        ("Native OCR test 12345" as NSString).draw(at: NSPoint(x: 30, y: 55), withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
        image.unlockFocus()
        let url = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("runtime/self-test.png")
        try NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        guard try recognize(url).contains("Native OCR test 12345") else { fatalError("OCR self-test failed") }
        print("OCR self-test passed; clipboard untouched")
        exit(0)
    }
    guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
        alert("Allow screen recording for the requesting workflow in System Settings → Privacy & Security → Screen & System Audio Recording, then try Control-Option-O again.")
        exit(1)
    }
    let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("runtime")
    let folder = root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    let image = folder.appendingPathComponent("capture.png")
    let capture = Process()
    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    capture.arguments = ["-i", "-x", "-t", "png", image.path]
    try capture.run()
    capture.waitUntilExit()
    // Escape cancels without changing the clipboard.
    guard FileManager.default.fileExists(atPath: image.path) else { exit(0) }
    guard capture.terminationStatus == 0 else { throw NSError(domain: "Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen capture failed. Check Screen & System Audio Recording permission for WorkflowServiceRunner in System Settings."]) }
    let text = try recognize(image)
    guard !text.isEmpty else { alert("No readable text found. Your clipboard has not changed."); exit(0) }
    let clipboard = NSPasteboard.general
    clipboard.clearContents()
    guard clipboard.setString(text, forType: .string) else { throw NSError(domain: "Clipboard", code: 1) }
    showHUD(text: text)
} catch {
    alert(error.localizedDescription)
    exit(1)
}
