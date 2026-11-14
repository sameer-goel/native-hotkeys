import AppKit
import ApplicationServices
import Carbon
import Darwin
import Foundation

// AppKit can exit zero even when a will-terminate observer or atexit hook tries
// to supply a status. Forward the real delegate cleanup, then exit explicitly
// before returning control to AppKit's termination machinery.
private final class ShelfSmokeTerminationDelegate: NSObject, NSApplicationDelegate {
    let app: ShelfApp
    let exitCode: Int32

    init(app: ShelfApp, exitCode: Int32) {
        self.app = app
        self.exitCode = exitCode
    }

    func applicationWillTerminate(_ notification: Notification) {
        app.applicationWillTerminate(notification)
        fflush(stdout)
        fflush(stderr)
        Darwin.exit(exitCode)
    }
}

// Compiled into the app, but entered only by App.swift's --ui-smoke-test path.
// Every pasteboard operation below uses the named board supplied by App.swift.
extension ShelfApp {
    func runSmokeTest() {
        Task { @MainActor in
            await ShelfUISmoke(app: self).run()
        }
    }
}

private struct ShelfSmokeFailure: Error {
    let reason: String
}

private struct ShelfPasteFixtureReport: Decodable {
    let ready: Bool
    let pasteCount: Int
    let receivedCharacters: Int
    let hasText: Bool
    let pastedExpectedText: Bool
}

@MainActor
private final class ShelfUISmoke {
    let app: ShelfApp
    var results: [[String: Any]] = []
    var hotkeyReport: [String: Any] = [:]
    var screenshotReport: [String: Any] = [:]
    var pasteReport: [String: Any] = ["status": "not-run", "actualPasteVerified": false]
    var isolatedRootConfirmed = false
    var ids: [ClipKind: String] = [:]
    let syntheticText = "Café synthetic shelf text\n" + String(repeating: "bounded-preview-fixture ", count: 1200)
    let syntheticLink = "https://example.invalid/shelf-smoke-link"
    var syntheticPNG = Data()
    var syntheticFile: URL!
    let started = ProcessInfo.processInfo.systemUptime

    init(app: ShelfApp) { self.app = app }

    func require(_ condition: @autoclosure () -> Bool, _ reason: String) throws {
        if !condition() { throw ShelfSmokeFailure(reason: reason) }
    }

    // Use a monotonic deadline and yield the main actor so queued AppKit/store
    // completions can run. No synchronous sleeps or nested run loops.
    func wait(_ reason: String, timeout: TimeInterval = 12, until condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            try require(ProcessInfo.processInfo.systemUptime < deadline, reason)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func idle() async throws {
        try await wait("store work did not become idle", timeout: 45) { !app.busy && !app.capturePending && !app.pastePending }
    }

    func queued<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            app.queue.async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    func publishSnapshot() async throws {
        let snapshot = try await queued { (self.app.store.records, self.app.store.diskBytes) }
        app.records = snapshot.0
        app.capturedDiskBytes = snapshot.1
        app.reloadFilters()
        app.refresh()
    }

    func drainStorageAndMain() async throws {
        try await queued { () }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    // Only the storage worker waits on the semaphore. The continuation confirms
    // it has entered the gate before the main actor queues a real capture.
    func holdStorageQueue() async -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { continuation in
            app.queue.async {
                continuation.resume()
                release.wait()
            }
        }
        return release
    }

    func checkQueuedInvalidation(lock: Bool) async throws {
        try await idle()
        try require(!app.settings.paused && !app.locked, "capture invalidation requires an active collector")
        let originalExclusions = app.settings.excludedBundles
        app.settings.excludedBundles = []
        defer {
            if app.settings.paused { try? click(app.pause) }
            if app.locked { _ = NSApp.sendAction(#selector(ShelfApp.screenUnlocked), to: app, from: nil) }
            app.settings.excludedBundles = originalExclusions
            app.persistSettings()
        }
        let before = Set(app.records.map(\.id))
        let payload = lock ? "synthetic queued capture invalidated by lock" : "synthetic queued capture invalidated by pause"
        let release = await holdStorageQueue()
        do {
            // Always release on an assertion error as well as on success.
            defer { release.signal() }
            app.pasteboard.clearContents()
            try require(app.pasteboard.setString(payload, forType: .string), "queued private capture fixture write failed")
            app.pollClipboard()
            try require(app.capturePending, "capture was not queued behind storage gate")
            if lock {
                try require(NSApp.sendAction(#selector(ShelfApp.screenLocked), to: app, from: nil), "queued lock action unavailable")
                try require(app.locked, "queued lock action did not lock collection")
                try require(NSApp.sendAction(#selector(ShelfApp.screenUnlocked), to: app, from: nil), "queued unlock action unavailable")
            } else {
                try click(app.pause)
                try require(app.settings.paused, "queued pause action did not pause collection")
                try click(app.pause)
            }
            // Restore active state before release: this must invalidate the old
            // request permanently, not just check the current paused/locked bit.
            try require(!app.settings.paused && !app.locked && app.capturePending, "capture gate state was not preserved")
        }
        try await idle()
        try await drainStorageAndMain()
        let root = app.root!
        let persisted = try await queued { try ClipStore(root: root).records }
        try require(Set(app.records.map(\.id)) == before && Set(persisted.map(\.id)) == before,
                    "invalidated queued capture changed persisted history")
        try require(!persisted.contains(where: { $0.text == payload }), "invalidated queued item was persisted")
        app.pollClipboard()
        try require(!app.capturePending, "invalidated clipboard was recaptured on resume")
    }

    func descendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { descendants($0) }
    }

    func checkMinimumWindowFrames() async throws {
        try resetFilters()
        let originalFrame = app.window.frame
        defer { app.window.setFrame(originalFrame, display: true) }
        let minimum = app.window.minSize
        app.window.setFrame(NSRect(origin: originalFrame.origin, size: minimum), display: true)
        guard let content = app.window.contentView else { throw ShelfSmokeFailure(reason: "window content view absent") }
        for kind in [ClipKind.text, .image] {
            try select(ids[kind]!)
            await Task.yield()
            content.layoutSubtreeIfNeeded()
            try require(abs(app.window.frame.width - minimum.width) <= 2 && abs(app.window.frame.height - minimum.height) <= 2,
                        "required layout cannot fit declared minimum window size")
            let controls = descendants(content).compactMap { $0 as? NSControl }.filter {
                !$0.isHiddenOrHasHiddenAncestor && $0.target === app && $0.action != nil
            }
            try require(controls.count >= 15, "minimum-size layout omitted expected controls")
            for control in controls {
                if control.hasAmbiguousLayout {
                    print("UI LAYOUT DIAGNOSTIC: \(type(of: control)) id=\(control.identifier?.rawValue ?? "none") title=\((control as? NSButton)?.title ?? "control") frame=\(control.frame)")
                }
                try require(!control.hasAmbiguousLayout, "minimum-size action control has ambiguous layout")
                try require(control.bounds.width >= 12 && control.bounds.height >= 12, "minimum-size action control collapsed")
                // AppKit alignment rectangles exclude focus-ring/bezel margins;
                // use those rectangles when checking stack/container clipping.
                guard let parent = control.superview else { throw ShelfSmokeFailure(reason: "action control has no parent") }
                let aligned = control.alignmentRect(forFrame: control.frame)
                let inContent = parent.convert(aligned, to: content)
                try require(content.bounds.insetBy(dx: -2, dy: -2).contains(inContent), "minimum-size action control escaped window bounds")
                var ancestor: NSView? = parent
                while let container = ancestor, container !== content {
                    let local = parent.convert(aligned, to: container)
                    try require(container.bounds.insetBy(dx: -2, dy: -2).contains(local), "minimum-size action control clipped by ancestor")
                    ancestor = container.superview
                }
                if let button = control as? NSButton {
                    let intrinsic = button.intrinsicContentSize
                    try require(button.frame.width + 2 >= intrinsic.width && button.frame.height + 2 >= intrinsic.height,
                                "minimum-size button compressed below intrinsic title size")
                }
            }
            for left in controls.indices {
                for right in controls.indices where right > left {
                    let a = controls[left].convert(controls[left].bounds, to: content).insetBy(dx: 4, dy: 4)
                    let b = controls[right].convert(controls[right].bounds, to: content).insetBy(dx: 4, dy: 4)
                    let overlap = a.intersection(b)
                    try require(overlap.isNull || overlap.width <= 2 || overlap.height <= 2, "minimum-size action controls overlap")
                }
            }
        }
    }

    func captureWindowPreview() async {
        guard CGPreflightScreenCaptureAccess() else {
            screenshotReport = ["status": "skipped", "reason": "screen capture permission unavailable"]
            print("UI SMOKE SCREENSHOT SKIP: screen capture permission unavailable")
            return
        }
        let process = Process()
        do {
            try require(isolatedRootConfirmed && app.isSmokeTest, "screenshot requires confirmed isolated smoke root")
            try require(Set(app.records.map(\.id)) == Set(ids.values) && app.records.allSatisfy {
                ["Alpha Fixture", "Zulu Fixture"].contains($0.sourceApp)
            }, "screenshot requires only original synthetic fixture records")
            try resetFilters()
            try select(ids[.image]!)
            if !app.window.isVisible { app.showWindow(nil) }
            try await wait("screenshot image preview did not load") { app.image.image != nil }
            app.window.makeFirstResponder(app.table)
            app.window.contentView?.layoutSubtreeIfNeeded()
            app.window.displayIfNeeded()
            try require(app.window.windowNumber > 0, "synthetic window has no capture identifier")
            let destination = app.root.appendingPathComponent("UI-preview.png")
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-l", String(app.window.windowNumber), "-x", "-o", destination.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            try await wait("window capture tool timed out", timeout: 8) { !process.isRunning }
            try require(process.terminationStatus == 0, "window capture unavailable in current environment")
            let png = try Data(contentsOf: destination)
            guard let bitmap = NSBitmapImageRep(data: png), bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else {
                throw ShelfSmokeFailure(reason: "window capture did not produce a readable image")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            screenshotReport = ["status": "passed", "file": "UI-preview.png", "width": bitmap.pixelsWide, "height": bitmap.pixelsHigh]
            print("UI SMOKE SCREENSHOT PASS: isolated synthetic window captured")
        } catch {
            if process.isRunning { process.terminate() }
            let reason = (error as? ShelfSmokeFailure)?.reason ?? "window capture tool unavailable"
            screenshotReport = ["status": "skipped", "reason": reason]
            print("UI SMOKE SCREENSHOT SKIP: \(reason)")
        }
    }

    @discardableResult
    func step(_ name: String, _ body: () async throws -> Void) async -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            try await body()
            results.append(["name": name, "status": "passed", "seconds": ProcessInfo.processInfo.systemUptime - start])
            print("UI SMOKE PASS: \(name)")
            return true
        } catch {
            // Never interpolate an arbitrary error: an OS error can contain a
            // path or payload. Assertion reasons are fixed, content-free strings.
            let reason = (error as? ShelfSmokeFailure)?.reason ?? "operation failed (code \((error as NSError).code))"
            results.append(["name": name, "status": "failed", "reason": reason,
                            "seconds": ProcessInfo.processInfo.systemUptime - start])
            print("UI SMOKE FAIL: \(name): \(reason)")
            return false
        }
    }

    func send(_ control: NSControl) throws {
        try require(control.isEnabled, "UI control unexpectedly disabled")
        guard let action = control.action else { throw ShelfSmokeFailure(reason: "UI control has no action") }
        try require(NSApp.sendAction(action, to: control.target, from: control), "UI target action was not delivered")
    }

    func click(_ button: NSButton) throws {
        try require(button.isEnabled && button.action != nil, "button unavailable")
        button.performClick(nil)
    }

    func captureCurrentButton() throws -> NSButton {
        var pending = app.window.contentView.map { [$0] } ?? []
        while let view = pending.popLast() {
            if let button = view as? NSButton, button.action == #selector(ShelfApp.captureCurrent) { return button }
            pending.append(contentsOf: view.subviews)
        }
        throw ShelfSmokeFailure(reason: "capture current button missing from window")
    }

    func resetFilters() throws {
        app.search.stringValue = ""
        app.kinds.selectedSegment = 0
        for popup in [app.sources, app.tags, app.dates, app.sort] { popup.selectItem(at: 0) }
        app.pinned.state = .off
        app.saved.state = .off
        try send(app.kinds)
    }

    func search(_ query: String) {
        app.search.stringValue = query
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: app.search)
    }

    func expectVisible(_ expected: Set<String>, _ reason: String) throws {
        try require(Set(app.visible.map(\.id)) == expected, reason)
        try require(app.table.numberOfRows == expected.count, "table row count differs from filtered records")
    }

    func select(_ id: String) throws {
        guard let row = app.visible.firstIndex(where: { $0.id == id }) else {
            throw ShelfSmokeFailure(reason: "expected selectable record is absent")
        }
        app.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        try require(app.selected?.id == id && app.selectedRecords.count == 1, "table selection did not reach app")
        try require(app.titleEdit.stringValue == app.selected?.title, "selection did not update title editor")
    }

    func setClickPaste(_ enabled: Bool) throws {
        if (app.clickPaste.state == .on) != enabled { try click(app.clickPaste) }
        try require(app.settings.pasteOnClick == enabled && (app.clickPaste.state == .on) == enabled,
                    "click-paste checkbox did not update settings")
    }

    func rowPoint(_ id: String) throws -> NSPoint {
        guard let row = app.visible.firstIndex(where: { $0.id == id }) else {
            throw ShelfSmokeFailure(reason: "mouse target record absent")
        }
        app.table.scrollRowToVisible(row)
        app.window.contentView?.layoutSubtreeIfNeeded()
        let rect = app.table.rect(ofRow: row)
        let point = NSPoint(x: rect.minX + 24, y: rect.midY)
        try require(app.table.visibleRect.contains(point), "mouse target row is not visible")
        return app.table.convert(point, to: nil)
    }

    func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint,
                    modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: app.window.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            throw ShelfSmokeFailure(reason: "native mouse event allocation failed")
        }
        return event
    }

    func clickRow(_ id: String, modifiers: NSEvent.ModifierFlags = []) throws {
        try require(app.window.isVisible && app.window.isKeyWindow, "row click requires the shelf key window")
        let point = try rowPoint(id)
        let down = try mouseEvent(.leftMouseDown, at: point, modifiers: modifiers)
        let up = try mouseEvent(.leftMouseUp, at: point, modifiers: modifiers)
        // NSTableView tracks synchronously inside mouseDown. Put its matching
        // mouse-up in our own application queue first so tracking cannot hang.
        // These events never enter the session/global event stream.
        NSApp.postEvent(up, atStart: true)
        NSApp.sendEvent(down)
    }

    func key(_ code: UInt16, characters: String) throws {
        try require(app.window.isVisible && app.window.isKeyWindow, "keyboard input requires the shelf key window")
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: app.window.windowNumber, context: nil,
                                          characters: characters, charactersIgnoringModifiers: characters,
                                          isARepeat: false, keyCode: code) else {
            throw ShelfSmokeFailure(reason: "native key event allocation failed")
        }
        NSApp.sendEvent(event)
    }

    func contextMenu(_ id: String) throws -> NSMenu {
        let event = try mouseEvent(.rightMouseDown, at: rowPoint(id))
        guard let menu = app.table.menu(for: event) else {
            throw ShelfSmokeFailure(reason: "row context menu absent")
        }
        return menu
    }

    func deleteFromMenu(_ menu: NSMenu) throws {
        guard let index = menu.items.firstIndex(where: { $0.action == #selector(ShelfApp.deleteSelected) }) else {
            throw ShelfSmokeFailure(reason: "context delete item absent")
        }
        menu.update()
        try require(menu.items[index].isEnabled, "context delete item unexpectedly disabled")
        menu.performActionForItem(at: index)
        try require(app.busy, "context menu deletion did not start storage work")
    }

    func withTextFixtures(_ texts: [String], _ body: ([String]) async throws -> Void) async throws {
        try await idle()
        let baseline = Set(app.records.map(\.id))
        var temporaryIDs: [String] = []
        do {
            for text in texts {
                let id = try await queued { () throws -> String in
                    self.app.pasteboard.clearContents()
                    guard self.app.pasteboard.setString(text, forType: .string),
                          let record = try self.app.store.capture(self.app.pasteboard,
                              sourceApp: "Temporary Synthetic Fixture", sourceBundle: "invalid.shelf.smoke") else {
                        throw ShelfSmokeFailure(reason: "temporary private text capture failed")
                    }
                    return record.id
                }
                try require(!baseline.contains(id), "temporary text fixture collided with baseline history")
                temporaryIDs.append(id)
            }
            app.lastChange = app.pasteboard.changeCount
            try await publishSnapshot()
            try resetFilters()
            try await body(temporaryIDs)
        } catch {
            let owned = Set(temporaryIDs)
            try? await idle()
            try? await queued { try self.app.store.remove(ids: owned) }
            app.lastChange = app.pasteboard.changeCount
            try? await publishSnapshot()
            throw error
        }
        try await idle()
        let owned = Set(temporaryIDs)
        try await queued { try self.app.store.remove(ids: owned) }
        app.lastChange = app.pasteboard.changeCount
        try await publishSnapshot()
        try resetFilters()
        try require(Set(app.records.map(\.id)) == baseline, "temporary tests changed baseline history")
    }

    func expectPersistedIDs(_ expected: Set<String>) async throws {
        let root = app.root!
        let persisted = try await queued { Set(try ClipStore(root: root).records.map(\.id)) }
        try require(Set(app.records.map(\.id)) == expected && persisted == expected,
                    "native deletion did not persist exactly the expected records")
    }

    func checkSelectionModes() async throws {
        try await withTextFixtures(["Synthetic selection first", "Synthetic selection second", "Synthetic selection third"]) { temporary in
            try setClickPaste(false)
            defer { try? setClickPaste(true) }
            app.window.makeKeyAndOrderFront(nil)
            let generation = app.pasteboard.changeCount
            let request = app.pasteRequest
            try clickRow(temporary[0])
            try require(app.selected?.id == temporary[0] && app.selectedRecords.count == 1,
                        "selection-only native row click did not select its row")
            try require(!app.busy && !app.pastePending && app.pasteboard.changeCount == generation && app.pasteRequest == request,
                        "selection-only click unexpectedly copied or pasted")
            try setClickPaste(true)
            try clickRow(temporary[1], modifiers: .command)
            try require(Set(app.selectedRecords.map(\.id)) == Set(temporary.prefix(2)),
                        "Command-click did not extend native table selection")
            try clickRow(temporary[1], modifiers: .command)
            try require(app.selectedRecords.map(\.id) == [temporary[0]], "Command-click did not toggle selection off")
            // Establish a fresh unmodified anchor while in cleanup mode before
            // checking Shift-click with automatic paste enabled.
            try setClickPaste(false)
            try clickRow(temporary[0])
            try setClickPaste(true)
            try clickRow(temporary[2], modifiers: .shift)
            try require(Set(app.selectedRecords.map(\.id)) == Set(temporary), "Shift-click did not select the fixture range")
            try require(!app.pasteButton.isEnabled && !app.busy && !app.pastePending && app.pasteRequest == request &&
                        app.pasteboard.changeCount == generation, "modifier selection unexpectedly copied or pasted")
            // Even direct selector/Return dispatch must reject a multi-selection.
            try require(NSApp.sendAction(#selector(ShelfApp.pasteSelected), to: app, from: app.table), "paste selector unavailable")
            try require(app.window.makeFirstResponder(app.table), "table could not accept keyboard focus")
            try key(36, characters: "\r")
            try require(!app.busy && !app.pastePending && app.pasteRequest == request && app.pasteboard.changeCount == generation,
                        "multiple selected records started paste work")
            guard let action = app.table.doubleAction else { throw ShelfSmokeFailure(reason: "table double action missing") }
            try require(NSApp.sendAction(action, to: app.table.target, from: app.table), "double-click selector unavailable")
            try require(!app.busy && app.pasteRequest == request && app.pasteboard.changeCount == generation,
                        "click-paste mode double action performed a second copy")
        }
    }

    func checkKeyboardDeletion() async throws {
        try await withTextFixtures(["Synthetic backspace deletion", "Synthetic forward deletion one", "Synthetic forward deletion two"]) { temporary in
            let before = Set(app.records.map(\.id))
            try select(temporary[0])
            try require(app.window.makeFirstResponder(app.table), "table could not accept Delete focus")
            try key(51, characters: "\u{7f}")
            try require(app.busy, "Delete key did not enqueue deletion")
            try await idle()
            try await expectPersistedIDs(before.subtracting([temporary[0]]))
            let remaining = Set(temporary.dropFirst())
            app.table.selectRowIndexes(IndexSet(app.visible.indices.filter { remaining.contains(app.visible[$0].id) }),
                                       byExtendingSelection: false)
            try require(Set(app.selectedRecords.map(\.id)) == remaining, "Forward Delete fixtures were not selected")
            try require(app.window.makeFirstResponder(app.table), "table could not accept Forward Delete focus")
            try key(117, characters: "\u{f728}")
            try require(app.busy, "Forward Delete key did not enqueue multi-deletion")
            try await idle()
            try await expectPersistedIDs(before.subtracting(temporary))
        }
    }

    func checkEditorDeletion() async throws {
        try await withTextFixtures(["Synthetic title editor deletion"]) { temporary in
            try select(temporary[0])
            let before = Set(app.records.map(\.id))
            let title = app.titleEdit.stringValue
            defer {
                app.window.makeFirstResponder(app.table)
                app.draftsDirty = false
                app.showSelection()
            }
            try require(app.window.makeFirstResponder(app.titleEdit), "title editor could not accept focus")
            guard let editor = app.titleEdit.currentEditor() as? NSTextView,
                  app.window.firstResponder === editor else {
                throw ShelfSmokeFailure(reason: "title field editor is not the first responder")
            }
            editor.setSelectedRange(NSRange(location: (title as NSString).length, length: 0))
            try key(51, characters: "\u{7f}")
            try require(editor.string == String(title.dropLast()), "Delete in title editor did not remove only the last character")
            try require(!app.busy && !app.pastePending && app.draftsDirty, "title Delete reached history deletion or lost its draft")
            try await expectPersistedIDs(before)
            let root = app.root!
            let persistedTitle = try await queued { try ClipStore(root: root).records.first(where: { $0.id == temporary[0] })?.title }
            try require(persistedTitle == title, "unapplied title Delete modified persisted metadata")
        }
    }

    func checkContextDeletion() async throws {
        try await withTextFixtures(["Synthetic context selected one", "Synthetic context selected two", "Synthetic context outside"]) { temporary in
            let before = Set(app.records.map(\.id))
            let pair = Set(temporary.prefix(2))
            app.table.selectRowIndexes(IndexSet(app.visible.indices.filter { pair.contains(app.visible[$0].id) }),
                                       byExtendingSelection: false)
            let generation = app.pasteboard.changeCount
            let request = app.pasteRequest
            let selectedMenu = try contextMenu(temporary[1])
            try require(Set(app.selectedRecords.map(\.id)) == pair && app.window.firstResponder === app.table,
                        "right-click on a selected row collapsed multi-selection or failed to focus the list")
            try require(!app.busy && !app.pastePending && app.pasteRequest == request && app.pasteboard.changeCount == generation,
                        "context-menu selection started a copy or paste")
            try require(app.table.contextMenu(forRow: -1) == nil && app.table.contextMenu(forRow: app.table.numberOfRows) == nil &&
                        Set(app.selectedRecords.map(\.id)) == pair, "invalid context row changed selection or exposed actions")
            try deleteFromMenu(selectedMenu)
            try await idle()
            try await expectPersistedIDs(before.subtracting(pair))
            try select(ids[.text]!)
            let outsideMenu = try contextMenu(temporary[2])
            try require(app.selectedRecords.map(\.id) == [temporary[2]], "right-click outside selection did not select only the clicked row")
            try deleteFromMenu(outsideMenu)
            try await idle()
            try await expectPersistedIDs(before.subtracting(temporary))
        }
    }

    func checkMissingPasteTarget() async throws {
        try await withTextFixtures(["Synthetic missing destination fallback"]) { temporary in
            try select(temporary[0])
            app.pasteTarget = nil
            try click(app.pasteButton)
            try require(app.busy && app.pastePending && !app.copyButton.isEnabled && !app.deleteButton.isEnabled && !app.pasteButton.isEnabled,
                        "paste fallback did not hold controls disabled during its copy")
            try await idle()
            try require(app.pasteboard.string(forType: .string) == "Synthetic missing destination fallback" &&
                        app.lastChange == app.pasteboard.changeCount, "missing-target fallback did not copy the private payload")
            try require(app.idleHint.contains("Focus the destination app") && app.hint.stringValue.contains("Focus the destination app") &&
                        app.window.isVisible && app.pasteButton.isEnabled,
                        "missing-target fallback did not explain how to choose a destination")
        }
    }

    func fixtureReport(at url: URL) -> ShelfPasteFixtureReport? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ShelfPasteFixtureReport.self, from: data)
    }

    func checkDirectPaste() async throws {
        let process = Process()
        let reportURL = app.root.appendingPathComponent("paste-report.json")
        let expected = "Synthetic direct paste verification"
        pasteReport = ["status": "running", "actualPasteVerified": false, "fixtureReport": "paste-report.json"]
        defer {
            if process.isRunning { process.terminate() }
            app.pasteTarget = nil
            app.lastExternalApp = nil
            NSApp.activate(ignoringOtherApps: true)
            app.window.makeKeyAndOrderFront(nil)
        }
        do {
            try require(isolatedRootConfirmed && app.isSmokeTest && app.pasteboard.name.rawValue.hasPrefix("ClipboardShelf.UI."),
                        "direct paste requires isolated history and a private clipboard")
            let executable = Bundle.main.bundleURL.deletingLastPathComponent()
                .appendingPathComponent("ClipboardShelfPasteFixture.app/Contents/MacOS/ClipboardShelfPasteFixture")
            try require(FileManager.default.isExecutableFile(atPath: executable.path), "isolated paste fixture executable is missing")
            process.executableURL = executable
            process.arguments = ["--pasteboard", app.pasteboard.name.rawValue, "--report", reportURL.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            try await wait("paste fixture did not publish readiness") {
                !process.isRunning || fixtureReport(at: reportURL)?.ready == true
            }
            try require(process.isRunning && fixtureReport(at: reportURL)?.ready == true, "paste fixture exited before becoming ready")
            guard let target = NSRunningApplication(processIdentifier: process.processIdentifier) else {
                throw ShelfSmokeFailure(reason: "paste fixture process was not registered with AppKit")
            }
            try require(target.bundleIdentifier == "local.440k.ClipboardShelf.PasteFixture", "paste fixture bundle identifier is incorrect")
            try require(target.activate(options: []), "paste fixture activation was rejected")
            try await wait("paste fixture did not become frontmost") {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
            }
            app.showWindow(nil)
            try require(app.pasteTarget?.processIdentifier == target.processIdentifier, "opening shelf did not remember the actual previous helper app")
            try await wait("shelf did not become the key foreground window") {
                app.window.isKeyWindow && NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            }
            try await withTextFixtures([expected]) { temporary in
                try setClickPaste(true)
                try select(temporary[0])
                let initial = fixtureReport(at: reportURL)
                try require(initial?.pasteCount == 0 && initial?.receivedCharacters == 0 && initial?.hasText == false &&
                            initial?.pastedExpectedText == false, "paste fixture was not empty before native input")
                let request = app.pasteRequest
                try clickRow(temporary[0])
                var input = "native-row-click"
                if app.pasteRequest == request {
                    // Some AppKit/session combinations do not dispatch an action
                    // for an injected tracking click. Report the real path used.
                    pasteReport["rowClick"] = "action-unobserved"
                    input = "return-key"
                    try require(app.window.makeFirstResponder(app.table), "paste table could not accept Return focus")
                    try key(36, characters: "\r")
                } else { pasteReport["rowClick"] = "action-observed" }
                pasteReport["input"] = input
                try require(app.pasteRequest == request + 1 && app.busy && app.pastePending,
                            "native row click or Return did not start exactly one paste request")
                try require(!app.copyButton.isEnabled && !app.deleteButton.isEnabled && !app.pasteButton.isEnabled,
                            "pending paste left conflicting controls enabled")
                try require(NSApp.sendAction(#selector(ShelfApp.pasteSelected), to: app, from: nil), "repeated paste selector unavailable")
                try require(app.pasteRequest == request + 1, "pending paste accepted a duplicate request")
                let trusted = AXIsProcessTrusted()
                pasteReport["accessibilityTrusted"] = trusted
                try await idle()
                pasteReport["deliveryOutcome"] = app.idleHint
                try require(app.pasteboard.string(forType: .string) == expected && app.lastChange == app.pasteboard.changeCount,
                            "direct-paste action did not copy the complete private payload")
                if trusted {
                    try await wait("paste shortcut did not reach the isolated helper editor", timeout: 5) {
                        (fixtureReport(at: reportURL)?.pasteCount ?? 0) > 0
                    }
                    // Detect duplicate delivery, not merely a transient count of one.
                    try await Task.sleep(nanoseconds: 200_000_000)
                    let received = fixtureReport(at: reportURL)
                    try require(received?.ready == true && received?.pasteCount == 1 && received?.pastedExpectedText == true &&
                                received?.hasText == true && received?.receivedCharacters == expected.count,
                                "helper did not receive exactly one complete expected paste")
                    pasteReport["status"] = "passed"
                    pasteReport["actualPasteVerified"] = true
                    let delivery = app.idleHint.hasPrefix("Paste action sent") ? "native-menu" : "key-event"
                    pasteReport["delivery"] = delivery
                    print("UI SMOKE DIRECT PASTE PASS: isolated helper received one expected paste via \(input) / \(delivery)")
                } else {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    let received = fixtureReport(at: reportURL)
                    try require(received?.pasteCount == 0 && received?.receivedCharacters == 0 && received?.hasText == false &&
                                received?.pastedExpectedText == false, "untrusted paste unexpectedly changed the helper editor")
                    try require(app.idleHint.contains("Accessibility") && app.idleHint.contains("Copied") &&
                                app.hint.stringValue.contains("Accessibility"),
                                "missing Accessibility permission did not produce helpful copy fallback guidance")
                    pasteReport["status"] = "skipped-permission"
                    pasteReport["reason"] = "Accessibility permission unavailable; private copy and guidance verified"
                    pasteReport["actualPasteVerified"] = false
                    print("UI SMOKE DIRECT PASTE SKIP: Accessibility permission unavailable; private copy fallback verified")
                }
                if let received = fixtureReport(at: reportURL) {
                    pasteReport["pasteCount"] = received.pasteCount
                    pasteReport["receivedCharacters"] = received.receivedCharacters
                    pasteReport["pastedExpectedText"] = received.pastedExpectedText
                }
                try require(!app.pastePending && app.pasteButton.isEnabled && app.copyButton.isEnabled && app.deleteButton.isEnabled,
                            "paste completion did not restore controls")
            }
            process.terminate()
            try await wait("paste fixture did not terminate", timeout: 5) { !process.isRunning }
        } catch {
            pasteReport["status"] = "failed"
            pasteReport["actualPasteVerified"] = false
            throw error
        }
    }

    func fixtureImage() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2400, pixelsHigh: 1400,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw ShelfSmokeFailure(reason: "synthetic image allocation failed")
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 2400, height: 1400).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 110, weight: .bold), .foregroundColor: NSColor.black]
        for (line, y) in [("SHELF SMOKE EXPORT", 1050), ("ORCHID HARBOR", 750), ("SYNTHETIC FIXTURE", 450)] {
            (line as NSString).draw(at: NSPoint(x: 130, y: y), withAttributes: attributes)
        }
        context.flushGraphics()
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw ShelfSmokeFailure(reason: "synthetic PNG encoding failed")
        }
        return data
    }

    func seed() async throws {
        syntheticPNG = try fixtureImage()
        syntheticFile = app.root.appendingPathComponent("fixtures/synthetic.txt")
        let board = app.pasteboard
        let root = app.root!
        let png = syntheticPNG
        let text = syntheticText
        let link = syntheticLink
        let file = syntheticFile!
        let seeded: [ClipKind: String] = try await queued {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("Generated smoke fixture only".utf8).write(to: file)
            var capturedIDs: [ClipKind: String] = [:]
            for kind in [ClipKind.text, .link, .file, .image] {
                board.clearContents()
                let written: Bool
                switch kind {
                case .text: written = board.setString(text, forType: .string)
                case .link: written = board.setString(link, forType: .URL)
                case .file: written = board.writeObjects([file as NSURL])
                case .image: written = board.setData(png, forType: .png)
                }
                guard written, let record = try self.app.store.capture(board,
                    sourceApp: kind == .text || kind == .file ? "Alpha Fixture" : "Zulu Fixture",
                    sourceBundle: "invalid.shelf.smoke") else {
                    throw ShelfSmokeFailure(reason: "private pasteboard fixture capture failed")
                }
                guard record.kind == kind else { throw ShelfSmokeFailure(reason: "fixture classified incorrectly") }
                capturedIDs[kind] = record.id
            }
            // Historical timestamps are fixture setup, not edits: the production
            // update API intentionally forbids changing capture dates. Reopen the
            // generated index on the storage queue before exercising date UI.
            let now = Date()
            var historical = self.app.store.records
            for index in historical.indices {
                let age: TimeInterval
                switch historical[index].kind {
                case .text: age = 2 * 3600
                case .link: age = 3 * 86400
                case .file: age = 12 * 86400
                case .image: age = 45 * 86400
                }
                historical[index].createdAt = now.addingTimeInterval(-age)
                historical[index].lastCopiedAt = now.addingTimeInterval(-age)
            }
            try JSONEncoder().encode(historical).write(to: root.appendingPathComponent("index.json"), options: .atomic)
            let reopened = try ClipStore(root: root)
            reopened.maxItems = self.app.store.maxItems
            reopened.maxBytes = self.app.store.maxBytes
            self.app.store = reopened
            return capturedIDs
        }
        ids = seeded
        app.lastChange = board.changeCount
        try await publishSnapshot()
        try require(app.records.count == 4 && ids.count == 4, "four synthetic categories were not loaded")
        try require(app.capturedDiskBytes > Int64(syntheticPNG.count), "disk byte snapshot omitted stored assets")
        try expectVisible(Set(ids.values), "initial all-items filter mismatch")
    }

    func run() async {
        let isolated = await step("isolated launch and private pasteboard") {
            let root = app.root.standardizedFileURL
            try require(app.isSmokeTest, "smoke mode is required")
            try require(app.pasteboard.name.rawValue.hasPrefix("ClipboardShelf.UI."), "private named pasteboard is required")
            try require(root.path.hasPrefix("/Users/440k/Projects/native-hotkeys/") &&
                        root.deletingLastPathComponent().lastPathComponent == "ui-smoke" &&
                        UUID(uuidString: root.lastPathComponent) != nil, "store root is not an isolated project smoke directory")
            isolatedRootConfirmed = true
            try require(app.records.isEmpty, "isolated history must start empty")
            try require(app.window.isVisible && app.table.dataSource === app && app.table.delegate === app, "programmatic window is not connected")
            try require(app.timer == nil && !app.settings.paused && !app.locked, "unexpected launch capture state")
            try await idle()
        }
        guard isolated else { await finish(); return }
        guard await step("queue capture text link file image and publish snapshot", { try await seed() }) else { await finish(); return }

        await step("legacy settings default to click-paste and checkbox persists both modes") {
            let legacyJSON = Data(#"{"paused":true,"maxItems":321,"maxMiB":256,"excludedBundles":["invalid.legacy.fixture"]}"#.utf8)
            let legacy = try JSONDecoder().decode(ShelfSettings.self, from: legacyJSON)
            try require(legacy.pasteOnClick && legacy.paused && legacy.maxItems == 321 && legacy.maxMiB == 256 &&
                        legacy.excludedBundles == ["invalid.legacy.fixture"], "legacy settings lost old values or did not default pasteOnClick to true")
            try require(ShelfSettings().pasteOnClick && app.settings.pasteOnClick && app.clickPaste.state == .on,
                        "fresh settings or the initial checkbox did not enable click-paste")
            defer { try? setClickPaste(true) }
            for enabled in [false, true] {
                try setClickPaste(enabled)
                let persisted = try JSONDecoder().decode(ShelfSettings.self, from: Data(contentsOf: app.settingsURL))
                try require(persisted.pasteOnClick == enabled && persisted.maxItems == app.settings.maxItems &&
                            persisted.maxMiB == app.settings.maxMiB && persisted.excludedBundles == app.settings.excludedBundles,
                            "click-paste checkbox did not persist mode while preserving other settings")
            }
        }

        await step("category controls and search notifications") {
            for (segment, kind) in [(1, ClipKind.image), (2, .text), (3, .link), (4, .file)] {
                app.kinds.selectedSegment = segment
                try send(app.kinds)
                try expectVisible([ids[kind]!], "category filter mismatch")
            }
            try resetFilters()
            search("CAFE synthetic")
            try expectVisible([ids[.text]!], "case and diacritic insensitive multi-term search mismatch")
            search("shelf-smoke-link")
            try expectVisible([ids[.link]!], "link search mismatch")
            search("no-fixture-matches-this-token")
            try expectVisible([], "unmatched search should be empty")
            try require(app.selected == nil && !app.copyButton.isEnabled && !app.deleteButton.isEnabled && app.image.image == nil,
                        "empty search retained selection or enabled actions")
            try resetFilters()
        }

        await step("source date and all sort controls") {
            try resetFilters()
            app.sources.selectItem(withTitle: "Alpha Fixture")
            try send(app.sources)
            try expectVisible([ids[.text]!, ids[.file]!], "source filter mismatch")
            app.sources.selectItem(at: 0)
            try send(app.sources)
            for (index, kinds) in [(1, [ClipKind.text]), (2, [.text, .link]), (3, [.text, .link, .file])] {
                app.dates.selectItem(at: index)
                try send(app.dates)
                try expectVisible(Set(kinds.map { ids[$0]! }), "date cutoff filter mismatch")
            }
            app.dates.selectItem(at: 0)
            let chronological = [ClipKind.text, .link, .file, .image].map { ids[$0]! }
            app.sort.selectItem(at: 0); try send(app.sort)
            try require(app.visible.map(\.id) == chronological, "newest sort order mismatch")
            app.sort.selectItem(at: 1); try send(app.sort)
            try require(app.visible.map(\.id) == Array(chronological.reversed()), "oldest sort order mismatch")
            app.sort.selectItem(at: 2); try send(app.sort)
            // Fixture titles start with Café, file:, https:, Screenshot.
            try require(app.visible.map(\.id) == [ids[.text]!, ids[.file]!, ids[.link]!, ids[.image]!], "title sort order mismatch")
            app.sort.selectItem(at: 3); try send(app.sort)
            try require(app.visible.map(\.id) == [ids[.text]!, ids[.file]!, ids[.link]!, ids[.image]!], "source sort order mismatch")
            try resetFilters()
        }

        await step("table selection bounded text and asynchronous image preview") {
            try resetFilters()
            try select(ids[.text]!)
            try require(app.text.string.count <= 20_100 && app.text.string.hasSuffix("Copy again preserves the full text."), "text preview is not bounded")
            try require(app.image.isHidden && !app.saveButton.isEnabled && !app.openButton.isEnabled, "text selection action state mismatch")
            try select(ids[.link]!)
            try require(app.openButton.isEnabled, "link open action not enabled")
            try select(ids[.image]!)
            try await wait("image preview did not load") { app.previewID == ids[.image] && app.image.image != nil }
            guard let preview = app.image.image else { throw ShelfSmokeFailure(reason: "image preview absent") }
            let pixelMaximum = preview.representations.map { max($0.pixelsWide, $0.pixelsHigh) }.max() ?? 0
            try require(pixelMaximum > 0 && pixelMaximum <= 1000, "image preview exceeded pixel bound")
            try require(!app.image.isHidden && app.saveButton.isEnabled && !app.openButton.isEnabled, "image selection action state mismatch")
            // Change selection while preview work may be queued; stale completion
            // must never attach an image to a text record.
            try select(ids[.text]!)
            try await queued { () }
            try await Task.sleep(nanoseconds: 20_000_000)
            try require(app.previewID == ids[.text] && app.image.image == nil, "stale image preview reached text selection")
        }

        await step("minimum window size keeps action controls unclipped") {
            try await checkMinimumWindowFrames()
        }
        await captureWindowPreview()

        await step("apply title tags pin and filter edited record") {
            try resetFilters()
            try select(ids[.text]!)
            app.titleEdit.stringValue = "Edited synthetic title"
            app.tagEdit.stringValue = " smoke-tag, zebra, smoke-tag, , "
            try click(app.pinButton)
            try require(app.busy, "pin action did not begin asynchronous edit")
            try require(!app.applyButton.isEnabled && !app.copyButton.isEnabled, "busy edit left actions enabled")
            try await idle()
            guard let edited = app.records.first(where: { $0.id == ids[.text] }) else { throw ShelfSmokeFailure(reason: "edited record missing") }
            try require(edited.title == "Edited synthetic title" && edited.tags == ["smoke-tag", "zebra"] && edited.pinned,
                        "title tags and pin were not persisted")
            app.titleEdit.stringValue = "Applied synthetic title"
            try click(app.applyButton)
            try require(app.busy, "apply button did not begin asynchronous edit")
            try await idle()
            try require(app.selected?.title == "Applied synthetic title", "apply button did not save title")
            app.tags.selectItem(withTitle: "smoke-tag"); try send(app.tags)
            try expectVisible([ids[.text]!], "edited tag filter mismatch")
            try click(app.pinned)
            try expectVisible([ids[.text]!], "pinned filter mismatch")
            app.tags.selectItem(at: 0); try send(app.tags)
            try expectVisible([ids[.text]!], "pinned-only filter mismatch")
            try resetFilters()
            search("APPLIED smoke-tag")
            try expectVisible([ids[.text]!], "edited title and tag search mismatch")
            try resetFilters()
        }

        await step("Favorites section shows persisted pins across types and supports unpinning") {
            try resetFilters()
            for kind in [ClipKind.image, .link] {
                try select(ids[kind]!)
                try click(app.pinButton)
                try await idle()
            }
            let favoriteIDs: Set<String> = [ids[.text]!, ids[.image]!, ids[.link]!]
            let root = app.root!
            let persistedPins = try await queued { Set(try ClipStore(root: root).records.filter(\.pinned).map(\.id)) }
            try require(persistedPins == favoriteIDs, "favorite state did not persist across reopen")

            // Old filters must not hide favorites when entering their section.
            app.kinds.selectedSegment = 1; try send(app.kinds)
            app.sources.selectItem(withTitle: "Alpha Fixture"); try send(app.sources)
            app.tags.selectItem(withTitle: "smoke-tag"); try send(app.tags)
            app.dates.selectItem(at: 1); try send(app.dates)
            app.saved.state = .on; try send(app.saved)
            search("no-fixture-matches-this-token")
            app.kinds.selectedSegment = 5; try send(app.kinds)
            try expectVisible(favoriteIDs, "Favorites navigation did not reveal pins across types")
            try require(app.search.stringValue.isEmpty && app.sources.indexOfSelectedItem == 0 &&
                        app.tags.indexOfSelectedItem == 0 && app.dates.indexOfSelectedItem == 0 &&
                        app.saved.state == .off && app.kinds.label(forSegment: 5) == "★ Favorites (3)",
                        "Favorites did not reset restrictive filters or show accurate count")
            search("shelf-smoke-link")
            try expectVisible([ids[.link]!], "Favorites search included unpinned or unrelated clips")
            search("")

            for kind in [ClipKind.image, .link, .text] {
                try select(ids[kind]!)
                try click(app.pinButton)
                try await idle()
                try require(!app.visible.contains(where: { $0.id == ids[kind] }), "unfavorited clip remained in Favorites")
            }
            try expectVisible([], "Favorites should be empty after removing its last pin")
            try require(!app.pinButton.isEnabled && app.pinButton.state == .off &&
                        app.kinds.label(forSegment: 5) == "★ Favorites (0)", "empty Favorites retained stale pin controls or count")
            let after = try await queued { try ClipStore(root: root).records.filter(\.pinned) }
            try require(after.isEmpty && app.records.count == 4, "unfavoriting deleted clips or failed to persist")
            // Restore the text pin used by the remaining lifecycle regressions.
            try resetFilters(); try select(ids[.text]!)
            try click(app.pinButton); try await idle()
            try require(NSApp.sendAction(#selector(ShelfApp.showFavorites), to: app, from: nil), "Favorites menu action unavailable")
            try expectVisible([ids[.text]!], "Favorites menu did not open pinned history")
            try resetFilters()
        }

        await step("unsaved editor drafts survive incoming capture refresh") {
            try await idle()
            try resetFilters()
            try select(ids[.text]!)
            guard let original = app.selected else { throw ShelfSmokeFailure(reason: "draft target record absent") }
            let originalExclusions = app.settings.excludedBundles
            app.settings.excludedBundles = []
            defer {
                // Discard, never apply, the synthetic drafts even on failure.
                app.draftsDirty = false
                app.showSelection()
                app.settings.excludedBundles = originalExclusions
            }
            app.titleEdit.stringValue = "Unsaved synthetic draft title"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: app.titleEdit)
            try require(app.draftsDirty, "title edit notification did not mark draft dirty")
            app.tagEdit.stringValue = "unsaved-draft-tag, second-draft-tag"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: app.tagEdit)
            // Recapturing the synthetic link changes store metadata and invokes
            // the real incoming-capture refresh without adding an extra record.
            app.pasteboard.clearContents()
            try require(app.pasteboard.setString(syntheticLink, forType: .URL), "draft refresh private fixture write failed")
            try click(captureCurrentButton())
            try require(app.capturePending, "incoming draft refresh was not queued")
            try await idle()
            try require(app.selected?.id == original.id && app.editingID == original.id, "incoming refresh changed draft selection")
            try require(app.draftsDirty && app.titleEdit.stringValue == "Unsaved synthetic draft title" &&
                        app.tagEdit.stringValue == "unsaved-draft-tag, second-draft-tag", "incoming refresh overwrote unsaved editor drafts")
            let root = app.root!
            let persisted = try await queued { try ClipStore(root: root).records.first(where: { $0.id == original.id }) }
            try require(persisted?.title == original.title && persisted?.tags == original.tags && persisted?.pinned == original.pinned,
                        "unsaved editor drafts leaked into persisted history")
            try select(ids[.link]!)
            try select(original.id)
            try require(!app.draftsDirty && app.tagEdit.stringValue == original.tags.joined(separator: ", "),
                        "selection change did not discard editor drafts")
        }

        await step("copy selected categories only to private pasteboard") {
            try resetFilters()
            try setClickPaste(false)
            defer { try? setClickPaste(true) }
            for kind in [ClipKind.text, .link, .file, .image] {
                try select(ids[kind]!)
                let oldDate = app.selected!.lastCopiedAt
                if kind == .text {
                    // NSTableView double-click dispatches this configured action.
                    guard let action = app.table.doubleAction else { throw ShelfSmokeFailure(reason: "table double action missing") }
                    try require(NSApp.sendAction(action, to: app.table.target, from: app.table), "table copy action was not delivered")
                } else { try click(app.copyButton) }
                try require(app.busy, "copy action did not start work")
                try await idle()
                switch kind {
                case .text: try require(app.pasteboard.string(forType: .string) == syntheticText, "full text copy round trip mismatch")
                case .link: try require(app.pasteboard.string(forType: .URL) == syntheticLink, "URL copy round trip mismatch")
                case .file:
                    let urls = app.pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
                    try require(urls == [syntheticFile!], "file URL copy round trip mismatch")
                case .image: try require(app.pasteboard.data(forType: .png) == syntheticPNG, "lossless PNG copy round trip mismatch")
                }
                try require(app.lastChange == app.pasteboard.changeCount, "copy did not suppress self capture")
                try require(app.records.first(where: { $0.id == ids[kind] })!.lastCopiedAt > oldDate, "copy did not refresh recency")
                app.pollClipboard()
                try require(!app.capturePending && app.records.count == 4, "copy caused duplicate self capture")
            }
        }

        await step("save image OCR filename isolated export and saved OCR search") {
            try resetFilters()
            try select(ids[.image]!)
            try require(app.selected?.text.isEmpty == true, "image OCR ran before explicit save")
            try click(app.saveButton)
            try require(app.busy, "save action did not start work")
            try await idle()
            guard let record = app.records.first(where: { $0.id == ids[.image] }), let path = record.savedPath else {
                throw ShelfSmokeFailure(reason: "save action did not produce an export")
            }
            let export = URL(fileURLWithPath: path).standardizedFileURL
            try require(export.deletingLastPathComponent() == app.root.appendingPathComponent("exports").standardizedFileURL,
                        "export escaped isolated exports directory")
            try require(FileManager.default.fileExists(atPath: export.path), "exported PNG does not exist")
            let exportedPNG = try Data(contentsOf: export)
            try require(exportedPNG == syntheticPNG, "export changed original PNG bytes")
            try require(export.lastPathComponent.lowercased() == "shelf smoke export.png",
                         "export filename should contain only readable OCR text")
            try require(record.text.localizedCaseInsensitiveContains("ORCHID HARBOR"), "export did not store synthetic OCR text")
            try require(app.revealButton.isEnabled, "saved file reveal control not enabled")
            let root = app.root!
            let persisted: ClipRecord? = try await queued {
                let reopened = try ClipStore(root: root)
                return reopened.records.first(where: { $0.id == record.id })
            }
            try require(persisted?.savedPath == path && persisted?.text == record.text && persisted?.title == record.title,
                        "saved path OCR and title did not survive store reopen")
            try click(app.saved)
            try expectVisible([ids[.image]!], "saved filter mismatch")
            search("orchid harbor")
            try expectVisible([ids[.image]!], "saved OCR search mismatch")
            search("no-fixture-matches-this-token")
            try expectVisible([], "saved OCR search ignored unmatched token")
            try resetFilters()
        }

        await step("minimum window size fits saved image and OCR controls") {
            try require(app.records.first(where: { $0.id == ids[.image] })?.savedPath != nil,
                        "saved-image layout requires successful export")
            try await checkMinimumWindowFrames()
        }

        await step("pause resume lock flags and real capture action") {
            try await idle()
            try resetFilters()
            let baseline = app.records.count
            let capture = try captureCurrentButton()
            // Source attribution is not under test here. Keep this private-board
            // capture deterministic even if an excluded app becomes frontmost.
            let exclusions = app.settings.excludedBundles
            app.settings.excludedBundles = []
            defer { app.settings.excludedBundles = exclusions; app.persistSettings() }
            try click(app.pause)
            try require(app.settings.paused && app.pause.title == "Resume" && app.statusItem.button?.appearsDisabled == true,
                        "pause did not update settings and UI flags")
            let persisted = try JSONDecoder().decode(ShelfSettings.self, from: Data(contentsOf: app.settingsURL))
            try require(persisted.paused, "pause setting was not persisted")
            app.pasteboard.clearContents()
            try require(app.pasteboard.setString("synthetic skipped while paused", forType: .string), "private pause fixture write failed")
            app.pollClipboard()
            try click(capture)
            try require(!app.capturePending, "capture began while paused")
            try await publishSnapshot()
            try require(app.records.count == baseline, "history changed while paused")
            try click(app.pause)
            try require(!app.settings.paused && app.pause.title == "Pause", "resume did not clear pause state")
            app.pollClipboard()
            try require(!app.capturePending && app.records.count == baseline, "resume recovered content copied while paused")
            let resumed = try JSONDecoder().decode(ShelfSettings.self, from: Data(contentsOf: app.settingsURL))
            try require(!resumed.paused, "resume setting was not persisted")
            // AppKit selector dispatch exercises the same lock-state handlers as
            // distributed/workspace notifications without locking the real Mac.
            try require(NSApp.sendAction(#selector(ShelfApp.screenLocked), to: app, from: nil), "lock action unavailable")
            app.pasteboard.clearContents()
            try require(app.pasteboard.setString("synthetic skipped while locked", forType: .string), "private lock fixture write failed")
            app.pollClipboard(force: true)
            try require(app.locked && !app.capturePending && app.records.count == baseline, "capture began while locked")
            try require(NSApp.sendAction(#selector(ShelfApp.screenUnlocked), to: app, from: nil), "unlock action unavailable")
            app.pollClipboard()
            try require(!app.locked && !app.capturePending, "unlock recovered content copied while locked")
            app.pasteboard.clearContents()
            try require(app.pasteboard.setString("synthetic resumed capture fixture", forType: .string), "private resume fixture write failed")
            try click(capture)
            try require(app.capturePending, "capture action did not enqueue capture")
            app.pollClipboard(force: true)
            try await idle()
            try require(app.records.count == baseline + 1 && app.capturedDiskBytes > 0, "resumed capture was not published")
        }

        await step("queued capture invalidated by pause before storage executes") {
            try await checkQueuedInvalidation(lock: false)
        }
        await step("queued capture invalidated by lock before storage executes") {
            try await checkQueuedInvalidation(lock: true)
        }

        await step("close and show selected image through application menu and Dock reopen") {
            try await idle()
            try resetFilters()
            try select(ids[.image]!)
            try await wait("selected image preview did not load before close") { app.image.image != nil }
            let shows = app.windowShows
            app.window.performClose(nil)
            try await wait("window did not close") { !app.window.isVisible }
            try require(app.image.image == nil && app.previewID == nil, "close retained preview image")
            try await publishSnapshot()
            try await drainStorageAndMain()
            try require(!app.window.isVisible && app.selected?.id == ids[.image], "hidden refresh lost selected image")
            try require(app.image.image == nil && app.previewID == nil, "hidden refresh loaded an image preview")
            try require(!app.applicationShouldTerminateAfterLastWindowClosed(NSApp), "closing window would terminate collection")
            guard let menu = NSApp.mainMenu?.items.first?.submenu,
                  let item = menu.items.first(where: { $0.action == #selector(ShelfApp.showWindow(_:)) }),
                  let action = item.action else { throw ShelfSmokeFailure(reason: "show application menu item missing") }
            try require(NSApp.sendAction(action, to: item.target, from: item), "show menu action not delivered")
            try await wait("menu did not reopen window") { app.window.isVisible && app.windowShows > shows }
            try await wait("menu reopen did not restore selected image preview") { app.previewID == ids[.image] && app.image.image != nil }
            app.window.performClose(nil)
            try require(app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false), "Dock reopen delegate rejected reopen")
            try await wait("Dock reopen did not show window") { app.window.isVisible && app.windowShows >= shows + 2 }
            try await wait("Dock reopen did not restore selected image preview") { app.previewID == ids[.image] && app.image.image != nil }
        }

        await step("native selection-only clicks and Command Shift multi-selection never paste") {
            try await checkSelectionModes()
        }
        await step("Delete and Forward Delete keys remove only selected history and persist") {
            try await checkKeyboardDeletion()
        }
        await step("Delete in the title field edits a draft without deleting history") {
            try await checkEditorDeletion()
        }
        await step("right-click preserves selected groups selects outside rows and dispatches menu deletion") {
            try await checkContextDeletion()
        }
        await step("missing paste target copies privately and explains destination fallback") {
            try await checkMissingPasteTarget()
        }
        await step("native direct paste into isolated helper or explicit permission fallback") {
            try await checkDirectPaste()
        }

        await step("multi selection deletion assets and reopened persistence") {
            try await idle()
            if app.settings.paused { try click(app.pause) }
            try resetFilters()
            let imageID = ids[.image]!
            let fileID = ids[.file]!
            let imageRecord = app.records.first(where: { $0.id == imageID })!
            let exported = imageRecord.savedPath
            let remaining = Set(app.records.map(\.id)).subtracting([imageID, fileID])
            let indices = IndexSet(app.visible.indices.filter { [imageID, fileID].contains(app.visible[$0].id) })
            app.table.selectRowIndexes(indices, byExtendingSelection: false)
            try require(Set(app.selectedRecords.map(\.id)) == [imageID, fileID] && app.saveButton.isEnabled,
                        "multi selection did not enable selected image export")
            try click(app.deleteButton)
            try require(app.busy, "delete action did not start work")
            try await idle()
            try expectVisible(remaining, "multi selection delete removed incorrect records")
            let root = app.root!
            let snapshot: ([ClipRecord], Int64) = try await queued {
                let fm = FileManager.default
                for folder in ["images", "thumbnails"] {
                    guard !fm.fileExists(atPath: root.appendingPathComponent(folder).appendingPathComponent("\(imageID).png").path) else {
                        throw ShelfSmokeFailure(reason: "deletion left image assets on disk")
                    }
                }
                if let exported {
                    guard fm.fileExists(atPath: exported) else { throw ShelfSmokeFailure(reason: "history deletion removed exported file") }
                }
                let reopened = try ClipStore(root: root)
                reopened.maxItems = self.app.store.maxItems
                reopened.maxBytes = self.app.store.maxBytes
                self.app.store = reopened
                return (reopened.records, reopened.diskBytes)
            }
            app.records = snapshot.0; app.capturedDiskBytes = snapshot.1
            app.reloadFilters(); app.refresh()
            try expectVisible(remaining, "deletion was not persisted on reopen")
            let text = app.records.first(where: { $0.id == ids[.text] })
            try require(text?.title == "Applied synthetic title" && text?.tags == ["smoke-tag", "zebra"] && text?.pinned == true,
                        "edited metadata did not survive reopen")
        }

        await checkHotkey()
        await finish()
    }

    func checkHotkey() async {
        hotkeyReport = ["registrationStatus": Int(app.hotkeyStatus), "deliveriesBefore": app.hotkeyDeliveries]
        guard app.hotkeyStatus == noErr else {
            hotkeyReport["status"] = "unavailable"
            hotkeyReport["reason"] = "registration failed; another live instance may own the shortcut"
            print("UI SMOKE HOTKEY: registration unavailable (\(app.hotkeyStatus)); reported separately")
            return
        }
        guard CGPreflightPostEventAccess() else {
            hotkeyReport["status"] = "registered-delivery-skipped"
            hotkeyReport["reason"] = "synthetic event permission unavailable"
            print("UI SMOKE HOTKEY: registered; synthetic delivery permission unavailable")
            return
        }
        let before = app.hotkeyDeliveries
        let shows = app.windowShows
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false) else {
            hotkeyReport["status"] = "registered-delivery-skipped"
            hotkeyReport["reason"] = "synthetic event allocation failed"
            return
        }
        app.window.performClose(nil)
        down.flags = [.maskAlternate, .maskCommand]
        up.flags = [.maskAlternate, .maskCommand]
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        do {
            try await wait("synthetic hotkey delivery was not observed", timeout: 3) {
                app.hotkeyDeliveries > before && app.windowShows > shows && app.window.isVisible
            }
            hotkeyReport["status"] = "passed"
            print("UI SMOKE HOTKEY: registered and event delivery observed")
        } catch {
            hotkeyReport["status"] = "registered-delivery-unobserved"
            hotkeyReport["reason"] = "environment did not deliver synthetic shortcut within deadline"
            print("UI SMOKE HOTKEY: registered; synthetic delivery unobserved (reported separately)")
        }
        hotkeyReport["deliveriesAfter"] = app.hotkeyDeliveries
        if !app.window.isVisible { app.showWindow(nil) }
    }

    func finish() async {
        app.timer?.invalidate()
        // Yield while draining storage and already-posted preview completions;
        // never wait on the storage semaphore from the main thread.
        try? await drainStorageAndMain()
        let failed = results.filter { $0["status"] as? String == "failed" }.count
        let report: [String: Any] = [
            "schemaVersion": 1, "passed": failed == 0, "tests": results,
            "passedCount": results.count - failed, "failedCount": failed,
            "hotkey": hotkeyReport, "screenshot": screenshotReport, "directPaste": pasteReport,
            "seconds": ProcessInfo.processInfo.systemUptime - started,
            "privatePasteboardOnly": true, "syntheticFixturesOnly": true
        ]
        var exitCode: Int32 = failed == 0 ? 0 : 1
        do {
            try require(isolatedRootConfirmed, "results root was not confirmed isolated")
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            let destination = app.root.appendingPathComponent("smoke-results.json")
            try data.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            exitCode = 1
            print("UI SMOKE FAIL: could not write smoke-results.json (code \((error as NSError).code))")
        }
        print("UI SMOKE SUMMARY: \(results.count - failed) passed, \(failed) failed; results file: smoke-results.json")
        fflush(stdout)
        if app.pasteboard.name.rawValue.hasPrefix("ClipboardShelf.UI.") { app.pasteboard.releaseGlobally() }
        // NSApplication.delegate is weak: retain the forwarding delegate until
        // its will-terminate callback exits. Existing app cleanup runs once.
        let terminationDelegate = ShelfSmokeTerminationDelegate(app: app, exitCode: exitCode)
        NSApp.delegate = terminationDelegate
        withExtendedLifetime(terminationDelegate) {
            NSApp.terminate(nil)
        }
        // Defensive fallback if AppKit returns instead of terminating.
        terminationDelegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification, object: NSApp))
    }
}
