import AppKit
import Carbon
import ImageIO
import Foundation
import Darwin
import ApplicationServices

struct ShelfSettings: Codable {
    var paused = false
    var maxItems = 200
    var maxMiB = 128
    var excludedBundles = ["com.apple.keychainaccess", "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop"]
    var pasteOnClick = true

    enum CodingKeys: String, CodingKey { case paused, maxItems, maxMiB, excludedBundles, pasteOnClick }
    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        paused = try values.decodeIfPresent(Bool.self, forKey: .paused) ?? paused
        maxItems = try values.decodeIfPresent(Int.self, forKey: .maxItems) ?? maxItems
        maxMiB = try values.decodeIfPresent(Int.self, forKey: .maxMiB) ?? maxMiB
        excludedBundles = try values.decodeIfPresent([String].self, forKey: .excludedBundles) ?? excludedBundles
        pasteOnClick = try values.decodeIfPresent(Bool.self, forKey: .pasteOnClick) ?? true
    }
}

final class ClipTableView: NSTableView {
    var onDelete: (() -> Void)?
    var onPaste: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty && [UInt16(51), 117].contains(event.keyCode) {
            onDelete?(); return
        }
        if modifiers.isEmpty && [UInt16(36), 76].contains(event.keyCode) {
            onPaste?(); return
        }
        super.keyDown(with: event)
    }
    func contextMenu(forRow row: Int) -> NSMenu? {
        guard row >= 0, row < numberOfRows else { return nil }
        if !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        window?.makeFirstResponder(self)
        return menu
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu(forRow: row(at: convert(event.locationInWindow, from: nil)))
    }
}

final class ClipCell: NSTableCellView {
    let icon = NSImageView()
    let headline = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateSelectionColors() }
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateSelectionColors()
    }
    func updateSelectionColors() {
        var ancestor = superview
        while let view = ancestor, !(view is ClipRowView) { ancestor = view.superview }
        let row = ancestor as? ClipRowView
        var foreground = NSColor.labelColor
        if let row, row.isSelected {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                if let rgb = row.selectionColor.usingColorSpace(.sRGB) {
                    func linear(_ value: CGFloat) -> CGFloat {
                        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                    }
                    let luminance = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
                    // Choose whichever gives greater contrast. Bright green uses
                    // black; dark accent colors and inactive rows stay readable.
                    foreground = (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05) ? .black : .white
                }
            }
        }
        // Prevent AppKit's emphasized-cell styling from forcing white text back
        // onto our explicit high-contrast foreground color.
        headline.cell?.backgroundStyle = .normal
        subtitle.cell?.backgroundStyle = .normal
        headline.textColor = foreground
        subtitle.textColor = row?.isSelected == true ? foreground : .secondaryLabelColor
        icon.contentTintColor = row?.isSelected == true ? foreground : .secondaryLabelColor
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        headline.font = .systemFont(ofSize: 13, weight: .medium)
        headline.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        let text = NSStackView(views: [headline, subtitle])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 7
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon); addSubview(text)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 94), icon.heightAnchor.constraint(equalToConstant: 68),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            text.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }
}

final class ClipRowView: NSTableRowView {
    var selectionColor: NSColor { isEmphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor }
    override var isSelected: Bool { didSet { updateCellColors() } }
    override var isEmphasized: Bool { didSet { updateCellColors(); needsDisplay = true } }
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        updateCellColors()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCellColors(); needsDisplay = true
    }
    func updateCellColors() {
        for column in 0..<numberOfColumns { (view(atColumn: column) as? ClipCell)?.updateSelectionColors() }
    }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        selectionColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 8, yRadius: 8).fill()
        updateCellColors()
    }
}

final class ShelfApp: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate, NSMenuItemValidation {
    let queue = DispatchQueue(label: "local.clipboardshelf.storage", qos: .utility)
    var store: ClipStore!
    var records: [ClipRecord] = []
    var visible: [ClipRecord] = []
    var settings = ShelfSettings()
    var root: URL!
    var settingsURL: URL!
    var pasteboard = NSPasteboard.general
    var lastChange = -1
    var capturePending = false
    var busy = false
    var locked = false
    var timer: Timer?
    var statusItem: NSStatusItem!
    var hotkey: EventHotKeyRef?
    var hotkeyHandler: EventHandlerRef?
    var hotkeyStatus: OSStatus = -1
    var hotkeyDeliveries = 0
    var windowShows = 0
    var window: NSWindow!
    let table = ClipTableView()
    let search = NSSearchField()
    let kinds = NSSegmentedControl(labels: ["All", "Images", "Text", "Links", "Files", "★ Favorites"], trackingMode: .selectOne, target: nil, action: nil)
    let sources = NSPopUpButton()
    let tags = NSPopUpButton()
    let sort = NSPopUpButton()
    let dates = NSPopUpButton()
    let pinned = NSButton(checkboxWithTitle: "Pinned", target: nil, action: nil)
    let saved = NSButton(checkboxWithTitle: "Saved", target: nil, action: nil)
    let clickPaste = NSButton(checkboxWithTitle: "Paste on click", target: nil, action: nil)
    let pause = NSButton()
    let status = NSTextField(labelWithString: "Starting…")
    let hint = NSTextField(labelWithString: "")
    let image = NSImageView()
    let text = NSTextView()
    let textScroll = NSScrollView()
    let detail = NSTextField(wrappingLabelWithString: "")
    let titleEdit = NSTextField()
    let tagEdit = NSTextField()
    let pinButton = NSButton(checkboxWithTitle: "★ Favorite (keep pinned)", target: nil, action: nil)
    var copyButton: NSButton!
    var saveButton: NSButton!
    var revealButton: NSButton!
    var openButton: NSButton!
    var deleteButton: NSButton!
    var applyButton: NSButton!
    var pasteButton: NSButton!
    var thumbnailCache = NSCache<NSString, NSImage>()
    var previewID: String?
    var isSmokeTest = CommandLine.arguments.contains("--ui-smoke-test")
    var diagnostics = CommandLine.arguments.contains("--diagnostics")
    var idleHint = ""
    var capturedDiskBytes: Int64 = 0
    var lockDescriptor: Int32 = -1
    let generationLock = NSLock()
    var captureGeneration = 0
    var editingID: String?
    var draftsDirty = false
    var lastExternalApp: NSRunningApplication?
    var pasteTarget: NSRunningApplication?
    var pastePending = false
    var pastePermissionPrompted = false
    var pasteRequest = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let executable = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            let project = executable // build/ClipboardShelf.app -> native-hotkeys
            root = project.appendingPathComponent(isSmokeTest ? "build/ui-smoke" : "runtime/clipboard-shelf")
            if isSmokeTest {
                root = root.appendingPathComponent(UUID().uuidString)
                pasteboard = NSPasteboard(name: NSPasteboard.Name("ClipboardShelf.UI.\(UUID().uuidString)"))
            }
            settingsURL = root.appendingPathComponent("settings.json")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lockDescriptor = open(root.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockDescriptor >= 0, flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                // LaunchServices normally reuses the running instance; direct binary
                // invocations also must not acquire a second writer for this index.
                fputs("ClipboardShelf is already using this history. Open the running app.\n", stderr)
                NSApp.terminate(nil); return
            }
            store = try ClipStore(root: root)
            if FileManager.default.fileExists(atPath: settingsURL.path) {
                settings = try JSONDecoder().decode(ShelfSettings.self, from: Data(contentsOf: settingsURL))
            }
            settings.maxItems = min(1000, max(20, settings.maxItems))
            settings.maxMiB = min(2048, max(32, settings.maxMiB))
            store.maxItems = settings.maxItems; store.maxBytes = Int64(settings.maxMiB) * 1024 * 1024
            lastExternalApp = NSWorkspace.shared.frontmostApplication
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeApplicationChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
            try store.enforceLimits()
            records = store.records; capturedDiskBytes = store.diskBytes
            thumbnailCache.countLimit = 60; thumbnailCache.totalCostLimit = 8 * 1024 * 1024
            buildWindow(); buildMenu(); registerHotkey(); registerLockObservers()
            reloadFilters(); refresh(); showWindow(nil)
            if isSmokeTest {
                lastChange = pasteboard.changeCount
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.runSmokeTest() }
            } else {
                pollClipboard()
                timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.pollClipboard() }
                timer?.tolerance = 0.25
                RunLoop.main.add(timer!, forMode: .common)
            }
            updateStatus()
        } catch {
            let alert = NSAlert(); alert.messageText = "ClipboardShelf could not start"
            alert.informativeText = "\(error.localizedDescription)\nYour existing history has not been reset."
            alert.runModal(); NSApp.terminate(nil)
        }
    }

    func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "ClipboardShelf — Your local clipboard"
        window.minSize = NSSize(width: 1080, height: 820); window.setContentSize(NSSize(width: 1180, height: 820)); window.center()
        window.isReleasedWhenClosed = false; window.delegate = self
        let rootView = NSStackView(); rootView.orientation = .vertical
        rootView.alignment = .leading; rootView.spacing = 12
        rootView.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 16, right: 22)
        rootView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(rootView)
        NSLayoutConstraint.activate([
            rootView.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor), rootView.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            rootView.topAnchor.constraint(equalTo: window.contentView!.topAnchor), rootView.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor)
        ])
        let heading = NSTextField(labelWithString: "ClipboardShelf")
        heading.font = .systemFont(ofSize: 25, weight: .bold)
        let badge = NSTextField(labelWithString: "LOCAL · NO CLOUD · OCR ON SAVE")
        badge.font = .systemFont(ofSize: 10, weight: .semibold); badge.textColor = .secondaryLabelColor
        let branding = NSStackView(views: [heading, badge]); branding.orientation = .vertical; branding.alignment = .leading; branding.spacing = 3
        search.placeholderString = "Search text, links, tags, apps, saved OCR…"; search.delegate = self
        search.setAccessibilityIdentifier("clip-search")
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 250).isActive = true
        pause.title = "Pause"; pause.target = self; pause.action = #selector(togglePause)
        let prefs = button("Settings", #selector(showSettings))
        let header = row([branding, spacer(), search, pause, prefs])
        rootView.addArrangedSubview(header)
        kinds.selectedSegment = 0; kinds.target = self; kinds.action = #selector(sectionChanged)
        kinds.setAccessibilityIdentifier("clip-types")
        rootView.addArrangedSubview(kinds)
        sort.addItems(withTitles: ["Newest first", "Oldest first", "Title A–Z", "Source app"])
        dates.addItems(withTitles: ["Any time", "Last 24 hours", "Last 7 days", "Last 30 days"])
        // Long user tags/app names must not push the remaining filters offscreen.
        for (popup, width) in [(sources, 145.0), (tags, 130.0), (dates, 135.0), (sort, 130.0)] {
            popup.widthAnchor.constraint(equalToConstant: width).isActive = true
            popup.cell?.lineBreakMode = .byTruncatingTail
        }
        for popup in [sources, tags, sort, dates] { popup.target = self; popup.action = #selector(filtersChanged) }
        for toggle in [pinned, saved] { toggle.target = self; toggle.action = #selector(filtersChanged) }
        clickPaste.state = settings.pasteOnClick ? .on : .off
        clickPaste.target = self; clickPaste.action = #selector(toggleClickPaste)
        clickPaste.toolTip = "Click a row to paste into the previous app. Command/Shift-click selects only. Turn off for cleanup."
        let filters = row([sources, tags, dates, sort, pinned, saved, clickPaste, spacer()])
        rootView.addArrangedSubview(filters)
        let divider = NSBox(); divider.boxType = .separator; rootView.addArrangedSubview(divider)
        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .thin
        split.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .noBorder
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clip")))
        table.headerView = nil; table.rowHeight = 88; table.intercellSpacing = NSSize(width: 0, height: 4)
        table.dataSource = self; table.delegate = self; table.allowsMultipleSelection = true
        table.style = .sourceList; table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.target = self; table.action = #selector(clickedClip); table.doubleAction = #selector(doubleClickedClip)
        table.onDelete = { [weak self] in self?.deleteSelected() }
        table.onPaste = { [weak self] in self?.pasteSelected() }
        let context = NSMenu()
        context.addItem(withTitle: "Paste into previous app", action: #selector(pasteSelected), keyEquivalent: "").target = self
        context.addItem(withTitle: "Copy again", action: #selector(copySelected), keyEquivalent: "").target = self
        context.addItem(.separator())
        context.addItem(withTitle: "Delete selected", action: #selector(deleteSelected), keyEquivalent: "").target = self
        table.menu = context
        table.setAccessibilityIdentifier("clip-list")
        scroll.documentView = table
        let preview = NSStackView(); preview.orientation = .vertical; preview.alignment = .leading; preview.spacing = 8
        preview.edgeInsets = NSEdgeInsets(top: 8, left: 18, bottom: 0, right: 0)
        preview.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
        preview.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
        preview.addArrangedSubview(detail)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.heightAnchor.constraint(equalToConstant: 150).isActive = true
        image.setAccessibilityIdentifier("clip-preview")
        preview.addArrangedSubview(image)
        text.isEditable = false; text.isSelectable = true; text.font = .systemFont(ofSize: 13)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.isVerticallyResizable = true; text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = true
        textScroll.documentView = text; textScroll.hasVerticalScroller = true
        textScroll.borderType = .bezelBorder
        textScroll.heightAnchor.constraint(equalToConstant: 100).isActive = true
        preview.addArrangedSubview(textScroll)
        titleEdit.placeholderString = "Title"; titleEdit.setAccessibilityIdentifier("clip-title")
        tagEdit.placeholderString = "Tags, separated by commas"; tagEdit.setAccessibilityIdentifier("clip-tags")
        NotificationCenter.default.addObserver(self, selector: #selector(editChanged), name: NSControl.textDidChangeNotification, object: titleEdit)
        NotificationCenter.default.addObserver(self, selector: #selector(editChanged), name: NSControl.textDidChangeNotification, object: tagEdit)
        preview.addArrangedSubview(titleEdit); preview.addArrangedSubview(tagEdit)
        pinButton.target = self; pinButton.action = #selector(applyEdits)
        pinButton.setAccessibilityIdentifier("clip-favorite")
        pinButton.toolTip = "Favorite clips appear in ★ Favorites and are kept when unpinned history is cleared or trimmed."
        pinButton.widthAnchor.constraint(equalToConstant: pinButton.intrinsicContentSize.width).isActive = true
        pinButton.heightAnchor.constraint(equalToConstant: pinButton.intrinsicContentSize.height).isActive = true
        preview.addArrangedSubview(pinButton)
        applyButton = button("Apply title & tags", #selector(applyEdits)); preview.addArrangedSubview(applyButton)
        copyButton = button("Copy again", #selector(copySelected)); copyButton.setAccessibilityIdentifier("clip-copy")
        saveButton = button("Save image · OCR name", #selector(saveSelected)); saveButton.setAccessibilityIdentifier("clip-save")
        pasteButton = button("Paste into app", #selector(pasteSelected))
        preview.addArrangedSubview(row([pasteButton, copyButton]))
        preview.addArrangedSubview(saveButton)
        revealButton = button("Show saved file", #selector(revealSelected))
        openButton = button("Open link", #selector(openSelected))
        deleteButton = button("Delete selected", #selector(deleteSelected))
        deleteButton.setAccessibilityIdentifier("clip-delete")
        deleteButton.toolTip = "Delete selected history items. With the list focused, press Delete. Command/Shift-click to select several."
        preview.addArrangedSubview(row([revealButton, openButton]))
        preview.addArrangedSubview(spacer())
        split.addArrangedSubview(scroll); split.addArrangedSubview(preview)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        rootView.addArrangedSubview(split)
        split.heightAnchor.constraint(greaterThanOrEqualToConstant: 440).isActive = true
        let footer = row([status, spacer(), deleteButton, button("Capture current", #selector(captureCurrent)), button("Clear unpinned…", #selector(clearHistory))])
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        rootView.addArrangedSubview(footer)
        hint.font = .systemFont(ofSize: 11); hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        rootView.addArrangedSubview(hint)
        for view in [header, kinds, filters, divider, split, footer, hint] {
            view.widthAnchor.constraint(equalTo: rootView.widthAnchor, constant: -44).isActive = true
        }
        for view in [detail, image, textScroll, titleEdit, tagEdit] {
            view.widthAnchor.constraint(equalTo: preview.widthAnchor, constant: -18).isActive = true
        }
        split.setPosition(650, ofDividerAt: 0)
    }

    func row(_ views: [NSView]) -> NSStackView {
        let result = NSStackView(views: views); result.orientation = .horizontal
        result.alignment = .centerY; result.spacing = 8; return result
    }
    func spacer() -> NSView {
        let view = NSView(); view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentHuggingPriority(.init(1), for: .vertical); return view
    }
    func button(_ title: String, _ action: Selector) -> NSButton {
        let result = NSButton(title: title, target: self, action: action)
        result.widthAnchor.constraint(equalToConstant: result.intrinsicContentSize.width).isActive = true
        result.heightAnchor.constraint(equalToConstant: result.intrinsicContentSize.height).isActive = true
        return result
    }
    func buildMenu() {
        let main = NSMenu(); let appMenu = NSMenu()
        let appItem = NSMenuItem(); appItem.submenu = appMenu; main.addItem(appItem)
        appMenu.addItem(withTitle: "Show ClipboardShelf", action: #selector(showWindow(_:)), keyEquivalent: "0").target = self
        appMenu.addItem(withTitle: "★ Favorites", action: #selector(showFavorites), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide ClipboardShelf", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit ClipboardShelf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(); let edit = NSMenu(title: "Edit"); editItem.submenu = edit; main.addItem(editItem)
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = main
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "clipboard", accessibilityDescription: "ClipboardShelf")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open ClipboardShelf  ⌥⌘C", action: #selector(showWindow(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "★ Favorites", action: #selector(showFavorites), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Pause / resume capture", action: #selector(togglePause), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ClipboardShelf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    func registerHotkey() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var eventID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &eventID)
            guard status == noErr, eventID.signature == 0x43534846, eventID.id == 1 else { return OSStatus(eventNotHandledErr) }
            let app = Unmanaged<ShelfApp>.fromOpaque(context).takeUnretainedValue()
            app.hotkeyDeliveries += 1; app.showWindow(nil)
            return noErr
        }, 1, &type, pointer, &hotkeyHandler)
        guard handlerStatus == noErr else { hotkeyStatus = handlerStatus; return }
        hotkeyStatus = RegisterEventHotKey(UInt32(kVK_ANSI_C), UInt32(optionKey | cmdKey), EventHotKeyID(signature: 0x43534846, id: 1), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotkey)
    }

    func registerLockObservers() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(screenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        center.addObserver(self, selector: #selector(screenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenLocked), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenUnlocked), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    }
    func invalidateCaptures() { generationLock.lock(); captureGeneration += 1; generationLock.unlock() }
    @objc func screenLocked() { invalidateCaptures(); locked = true; lastChange = pasteboard.changeCount; updateStatus() }
    @objc func screenUnlocked() { invalidateCaptures(); locked = false; lastChange = pasteboard.changeCount; updateStatus() }

    @objc func showWindow(_ sender: Any?) {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApp = frontmost
            pasteTarget = frontmost
        } else if pasteTarget == nil || pasteTarget?.isTerminated == true { pasteTarget = lastExternalApp }
        windowShows += 1
        NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(search); showSelection(); updateStatus()
    }
    @objc func activeApplicationChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        lastExternalApp = app
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        // Also handle clicking an already-open background shelf window, not
        // just reopening via the global shortcut or Dock.
        if let lastExternalApp, !lastExternalApp.isTerminated,
           lastExternalApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            pasteTarget = lastExternalApp
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(nil); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func windowWillClose(_ notification: Notification) { image.image = nil; previewID = nil; thumbnailCache.removeAllObjects() }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let hotkeyHandler { RemoveEventHandler(hotkeyHandler) }
        queue.sync {}
        if lockDescriptor >= 0 { flock(lockDescriptor, LOCK_UN); close(lockDescriptor) }
    }

    @objc func togglePause() {
        invalidateCaptures()
        settings.paused.toggle(); lastChange = pasteboard.changeCount
        persistSettings(); updateStatus()
    }
    @objc func toggleClickPaste() {
        settings.pasteOnClick = clickPaste.state == .on
        persistSettings()
        message(settings.pasteOnClick ? "Click a clip to paste. Command/Shift-click selects without pasting." : "Selection-only mode. Select items and press Delete to remove them.")
    }
    func persistSettings() {
        do {
            let data = try JSONEncoder().encode(settings); try data.write(to: settingsURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        } catch { showError(error) }
    }
    @objc func captureCurrent() {
        guard !settings.paused, !locked else { message("Resume capture first."); return }
        pollClipboard(force: true)
    }
    func pollClipboard(force: Bool = false) {
        let count = pasteboard.changeCount
        guard !settings.paused, !locked else { lastChange = count; return }
        if #available(macOS 15.4, *), pasteboard.accessBehavior == .alwaysDeny {
            message("Clipboard access denied. System Settings → Privacy & Security → Paste from Other Apps → ClipboardShelf → Allow.")
            return
        }
        guard !capturePending, force || count != lastChange else { return }
        let app = NSWorkspace.shared.frontmostApplication
        let bundle = app?.bundleIdentifier ?? ""
        guard !settings.excludedBundles.contains(where: { !$0.isEmpty && bundle == $0 }) else {
            lastChange = count; message("Skipped excluded app."); return
        }
        capturePending = true; lastChange = count
        let source = app?.localizedName ?? "Unknown app"
        let board = pasteboard
        generationLock.lock(); let token = captureGeneration; generationLock.unlock()
        queue.async {
            var errorMessage: String?
            var captured = false
            // Pause/lock invalidates queued work. Reject changed boards rather than
            // attributing a later (possibly excluded) copy to an earlier source app.
            self.generationLock.lock()
            let eligible = token == self.captureGeneration && board.changeCount == count
            if eligible {
                do { captured = try self.store.capture(board, sourceApp: source, sourceBundle: bundle) != nil }
                catch { errorMessage = error.localizedDescription }
            }
            self.generationLock.unlock()
            let snapshot = self.store.records; let bytes = self.store.diskBytes
            DispatchQueue.main.async {
                self.capturePending = false
                self.records = snapshot; self.capturedDiskBytes = bytes
                if let errorMessage { self.message(errorMessage) }
                else if captured { self.idleHint = "Captured locally. Images get OCR names when saved." }
                else if eligible { self.idleHint = "Skipped empty, unsupported or concealed clipboard data." }
                self.reloadFilters(); self.refresh()
            }
        }
    }

    func reloadFilters() {
        let oldSource = sources.titleOfSelectedItem; let oldTag = tags.titleOfSelectedItem
        sources.removeAllItems(); sources.addItem(withTitle: "All apps")
        sources.addItems(withTitles: Array(Set(records.map(\.sourceApp))).sorted())
        tags.removeAllItems(); tags.addItem(withTitle: "All tags")
        tags.addItems(withTitles: Array(Set(records.flatMap(\.tags))).sorted())
        if let oldSource, sources.itemTitles.contains(oldSource) { sources.selectItem(withTitle: oldSource) }
        if let oldTag, tags.itemTitles.contains(oldTag) { tags.selectItem(withTitle: oldTag) }
    }
    @objc func sectionChanged() {
        // Favorites is a one-click destination for every saved pin, even when
        // the previous category had narrow search/date/source filters applied.
        if showingFavorites {
            search.stringValue = ""
            for popup in [sources, tags, dates] { popup.selectItem(at: 0) }
            pinned.state = .off; saved.state = .off
        }
        refresh()
    }
    @objc func showFavorites() {
        kinds.selectedSegment = 5; sectionChanged(); showWindow(nil)
    }
    @objc func filtersChanged() { refresh() }
    func controlTextDidChange(_ obj: Notification) { if obj.object as? NSSearchField === search { refresh() } }
    @objc func editChanged() { draftsDirty = true }
    var showingFavorites: Bool { kinds.selectedSegment == 5 }
    var currentKind: ClipKind? {
        switch kinds.selectedSegment {
        case 1: return .image
        case 2: return .text
        case 3: return .link
        case 4: return .file
        default: return nil
        }
    }
    var selected: ClipRecord? {
        let row = table.selectedRow
        return row >= 0 && row < visible.count ? visible[row] : nil
    }
    var selectedRecords: [ClipRecord] { table.selectedRowIndexes.compactMap { $0 < visible.count ? visible[$0] : nil } }

    func refresh() {
        let ids = Set(selectedRecords.map(\.id))
        kinds.setLabel("★ Favorites (\(records.filter(\.pinned).count))", forSegment: 5)
        let terms = search.stringValue.split(whereSeparator: \.isWhitespace).map(String.init)
        let tag = tags.indexOfSelectedItem > 0 ? tags.titleOfSelectedItem : nil
        let source = sources.indexOfSelectedItem > 0 ? sources.titleOfSelectedItem : nil
        let days = [0, 1, 7, 30][max(0, dates.indexOfSelectedItem)]
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        visible = records.filter { record in
            (currentKind == nil || record.kind == currentKind) && (tag == nil || record.tags.contains(tag!)) &&
            (source == nil || record.sourceApp == source!) && (!(showingFavorites || pinned.state == .on) || record.pinned) &&
            (saved.state != .on || record.savedPath != nil) && (days == 0 || record.lastCopiedAt >= cutoff) &&
            terms.allSatisfy { term in
                ([record.title, record.text, record.sourceApp] + record.tags).joined(separator: "\n").range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        visible.sort { a, b in
            switch sort.indexOfSelectedItem {
            case 1: return a.lastCopiedAt < b.lastCopiedAt
            case 2: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case 3: return a.sourceApp == b.sourceApp ? a.lastCopiedAt > b.lastCopiedAt : a.sourceApp.localizedStandardCompare(b.sourceApp) == .orderedAscending
            default: return a.lastCopiedAt > b.lastCopiedAt
            }
        }
        table.reloadData()
        let indices = IndexSet(visible.indices.filter { ids.contains(visible[$0].id) })
        if !indices.isEmpty { table.selectRowIndexes(indices, byExtendingSelection: false) }
        else if !visible.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        else { table.deselectAll(nil) }
        showSelection(); updateStatus()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ClipRowView() }
    func tableViewSelectionDidChange(_ notification: Notification) { showSelection(); updateStatus() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("ClipCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? ClipCell ?? ClipCell()
        cell.identifier = identifier
        let record = visible[row]
        cell.headline.stringValue = (record.pinned ? "★ " : "") + record.title
        let date = DateFormatter.localizedString(from: record.lastCopiedAt, dateStyle: .short, timeStyle: .short)
        let labels = record.tags.isEmpty ? record.kind.rawValue.capitalized : record.tags.map { "#" + $0 }.joined(separator: " ")
        cell.subtitle.stringValue = "\(record.sourceApp) · \(date) · \(labels)" + (record.savedPath == nil ? "" : " · Saved")
        if let file = record.thumbnailFile {
            if let cached = thumbnailCache.object(forKey: file as NSString) { cell.icon.image = cached }
            else {
                let url = root.appendingPathComponent("thumbnails").appendingPathComponent(file)
                let thumb = NSImage(contentsOf: url)
                cell.icon.image = thumb
                if let thumb { thumbnailCache.setObject(thumb, forKey: file as NSString, cost: 320 * 320 * 4) }
            }
        } else {
            let symbol = record.kind == .link ? "link" : record.kind == .file ? "doc" : "text.alignleft"
            cell.icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: record.kind.rawValue)
        }
        return cell
    }

    func showSelection() {
        guard window != nil else { return }
        let record = selected
        let has = record != nil
        for control in [copyButton, deleteButton, applyButton] { control?.isEnabled = has && !busy && !pastePending }
        pasteButton?.isEnabled = selectedRecords.count == 1 && !busy && !pastePending
        titleEdit.isEnabled = has && !busy; tagEdit.isEnabled = has && !busy; pinButton.isEnabled = has && !busy
        saveButton.isEnabled = selectedRecords.contains(where: { $0.kind == .image }) && !busy
        revealButton.isEnabled = record?.savedPath != nil
        openButton.isEnabled = record?.kind == .link
        image.isHidden = record?.kind != .image
        textScroll.isHidden = record?.kind == .image && record?.text.isEmpty == true
        guard let record else {
            detail.stringValue = showingFavorites
                ? "No favorites match this view.\nSelect a clip in All and check ★ Favorite to pin it here."
                : "Your clipboard, organized.\nCopy an image, text or link to get started."
            titleEdit.stringValue = ""; tagEdit.stringValue = ""; text.string = ""
            pinButton.state = .off; editingID = nil; draftsDirty = false
            image.image = nil; previewID = nil; return
        }
        if editingID != record.id || !draftsDirty {
            titleEdit.stringValue = record.title; tagEdit.stringValue = record.tags.joined(separator: ", ")
            pinButton.state = record.pinned ? .on : .off
            editingID = record.id; draftsDirty = false
        }
        let date = DateFormatter.localizedString(from: record.lastCopiedAt, dateStyle: .medium, timeStyle: .short)
        detail.stringValue = "\(record.kind.rawValue.capitalized) · \(record.sourceApp) · \(date)" + (selectedRecords.count > 1 ? "\n\(selectedRecords.count) selected · Save exports selected images" : "")
        // Long clips stay on disk/metadata, but only a bounded preview is laid out.
        text.string = String(record.text.prefix(20_000)) + (record.text.count > 20_000 ? "\n…preview truncated; Copy again preserves the full text." : "")
        if !window.isVisible { image.image = nil; previewID = nil; return }
        if previewID != record.id {
            image.image = nil; previewID = record.id
            if let file = record.imageFile {
                let url = root.appendingPathComponent("images").appendingPathComponent(file)
                queue.async {
                    let preview: NSImage? = autoreleasepool {
                        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1000, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
                        let result = NSImage(size: NSSize(width: cg.width, height: cg.height))
                        result.addRepresentation(NSBitmapImageRep(cgImage: cg))
                        return result
                    }
                    DispatchQueue.main.async { if self.previewID == record.id { self.image.image = preview } }
                }
            }
        }
    }

    func work(_ action: @escaping () throws -> String?, completion: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true; showSelection(); updateStatus()
        queue.async {
            var note: String?; var failure: Error?
            do { note = try autoreleasepool { try action() } } catch { failure = error }
            let snapshot = self.store.records; let bytes = self.store.diskBytes
            DispatchQueue.main.async {
                self.busy = false; self.records = snapshot; self.capturedDiskBytes = bytes
                self.reloadFilters(); self.refresh()
                if let failure { self.showError(failure) } else if let note { self.message(note) }
                completion?()
            }
        }
    }
    @objc func applyEdits() {
        guard var record = selected else { return }
        record.title = String(titleEdit.stringValue.prefix(200))
        record.tags = Array(Set(tagEdit.stringValue.split(separator: ",").map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)) }.filter { !$0.isEmpty })).sorted()
        record.pinned = pinButton.state == .on
        draftsDirty = false
        work { try self.store.update(record); return "Title, tags and pin saved." }
    }
    @objc func copySelected() {
        guard !busy, !pastePending, let record = selected else { return }
        let board = pasteboard
        var copiedGeneration = -1
        work({ copiedGeneration = try self.store.copyToPasteboard(record, pasteboard: board); return "Copied. Switch to your app and paste." }, completion: { self.lastChange = copiedGeneration })
    }
    @objc func clickedClip() {
        guard settings.pasteOnClick, table.clickedRow >= 0,
              (NSApp.currentEvent?.clickCount ?? 1) == 1,
              (NSApp.currentEvent?.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty ?? true),
              NSApp.currentEvent?.type != .rightMouseDown else { return }
        pasteSelected()
    }
    @objc func doubleClickedClip() {
        if !settings.pasteOnClick { copySelected() }
    }
    @objc func pasteSelected() {
        guard !busy, !pastePending, selectedRecords.count == 1, let record = selected else { return }
        let target = pasteTarget
        let board = pasteboard
        pastePending = true
        pasteRequest += 1
        let request = pasteRequest
        var copiedGeneration = -1
        work({
            copiedGeneration = try self.store.copyToPasteboard(record, pasteboard: board)
            return nil
        }, completion: {
            self.lastChange = copiedGeneration
            guard copiedGeneration >= 0 else { self.finishPaste("Could not copy this clip."); return }
            guard let target, !target.isTerminated,
                  target.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                self.finishPaste("Copied. Focus the destination app, then reopen ClipboardShelf to paste into it."); return
            }
            // Isolated UI tests must never inject paste events into user apps.
            guard !self.isSmokeTest || target.bundleIdentifier == "local.440k.ClipboardShelf.PasteFixture" else {
                self.finishPaste("Copied to the private test clipboard; external paste skipped."); return
            }
            guard AXIsProcessTrusted() else {
                self.finishPaste("Copied. Enable ClipboardShelf in System Settings → Privacy & Security → Accessibility for automatic paste.")
                if !self.pastePermissionPrompted && !self.isSmokeTest {
                    self.pastePermissionPrompted = true
                    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                }
                return
            }
            guard target.activate(options: []) else {
                self.finishPaste("Copied, but the destination app could not be activated."); return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                self.deliverPaste(to: target, generation: copiedGeneration, request: request, deadline: Date().addingTimeInterval(1.5))
            }
        })
    }
    func deliverPaste(to target: NSRunningApplication, generation: Int, request: Int, deadline: Date) {
        guard request == pasteRequest, !target.isTerminated, !locked,
              pasteboard.changeCount == generation else {
            finishPaste("Paste cancelled because the clipboard or destination changed."); return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            guard Date() < deadline else { finishPaste("Copied. Destination did not become active; paste manually with ⌘V."); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                self.deliverPaste(to: target, generation: generation, request: request, deadline: deadline)
            }
            return
        }
        // Wait until the click/shortcut modifiers are released, then direct the
        // standard Paste shortcut only to the confirmed destination process.
        if !CGEventSource.flagsState(.combinedSessionState).intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty {
            guard Date() < deadline else { finishPaste("Copied. Release modifier keys and paste with ⌘V."); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                self.deliverPaste(to: target, generation: generation, request: request, deadline: deadline)
            }
            return
        }
        // A native menu action avoids keyboard events being dropped during app
        // activation. Identify standard Command-V by its shortcut, not its
        // localized title; custom apps without such an item use the key fallback.
        if let item = standardPasteMenuItem(in: target) {
            guard pasteboard.changeCount == generation,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                finishPaste("Paste cancelled because the clipboard or destination changed."); return
            }
            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                finishPaste("Paste action sent to \(target.localizedName ?? "the previous app").")
                return
            }
        }
        guard pasteboard.changeCount == generation,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
            finishPaste("Paste cancelled because the clipboard or destination changed."); return
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            finishPaste("Copied. Automatic paste could not send the shortcut."); return
        }
        down.flags = .maskCommand; up.flags = .maskCommand
        down.postToPid(target.processIdentifier); up.postToPid(target.processIdentifier)
        finishPaste("Paste shortcut sent to \(target.localizedName ?? "the previous app").")
    }
    func standardPasteMenuItem(in target: NSRunningApplication) -> AXUIElement? {
        let application = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.3)
        func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
            return result
        }
        func children(_ element: AXUIElement) -> [AXUIElement] { value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        guard let raw = value(application, kAXMenuBarAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let bar = raw as! AXUIElement
        for heading in children(bar) {
            for menu in children(heading) {
                for item in children(menu) {
                    guard (value(item, kAXMenuItemCmdCharAttribute) as? String)?.lowercased() == "v",
                          (value(item, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue == 0,
                          (value(item, kAXEnabledAttribute) as? Bool) == true else { continue }
                    return item
                }
            }
        }
        return nil
    }
    func finishPaste(_ note: String) {
        pastePending = false; showSelection(); message(note)
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(deleteSelected) || menuItem.action == #selector(copySelected) {
            return !busy && !pastePending && !selectedRecords.isEmpty
        }
        if menuItem.action == #selector(pasteSelected) { return !busy && !pastePending && selectedRecords.count == 1 }
        return true
    }
    @objc func saveSelected() {
        let images = selectedRecords.filter { $0.kind == .image }
        guard !images.isEmpty else { return }
        let folder = isSmokeTest ? root.appendingPathComponent("exports") : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Screenshots")
        message("Saving with local OCR…")
        work {
            for record in images { try self.store.saveImage(id: record.id, to: folder) }
            return "Saved \(images.count) image\(images.count == 1 ? "" : "s") to \(self.isSmokeTest ? "test exports" : "~/Screenshots") with OCR names."
        }
    }
    @objc func revealSelected() { if let path = selected?.savedPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
    @objc func openSelected() { if let record = selected, record.kind == .link, let url = URL(string: record.text.trimmingCharacters(in: .whitespacesAndNewlines)) { NSWorkspace.shared.open(url) } }
    @objc func deleteSelected() {
        let ids = Set(selectedRecords.map(\.id)); guard !busy, !pastePending, !ids.isEmpty else { return }
        work { try self.store.remove(ids: ids); return "Deleted \(ids.count) item(s) from history. Exported files kept." }
    }
    @objc func clearHistory() {
        let alert = NSAlert(); alert.messageText = "Clear unpinned clipboard history?"
        alert.informativeText = "Pinned items and files already saved to Screenshots will be kept."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Clear unpinned")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        work { try self.store.clearUnpinned(); return "Unpinned history cleared." }
    }
    func message(_ text: String) { idleHint = text; updateStatus() }
    func showError(_ error: Error) {
        message(error.localizedDescription)
        if !isSmokeTest {
            let alert = NSAlert(); alert.messageText = "ClipboardShelf"; alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
        }
    }
    func updateStatus() {
        guard statusItem != nil else { return }
        pause.title = settings.paused ? "Resume" : "Pause"
        statusItem.button?.appearsDisabled = settings.paused || locked
        let mode = settings.paused ? "Paused" : locked ? "Locked" : "Capturing"
        status.stringValue = "\(mode) · \(selectedRecords.count) selected · \(visible.count)/\(records.count) items · \(ByteCountFormatter.string(fromByteCount: capturedDiskBytes, countStyle: .file))" + (busy ? " · Working…" : "")
        let help = idleHint.isEmpty ? "⌥⌘C opens · Click to paste · ⌘/Shift-click selects · Delete removes selected history · Quit stops collection" : idleHint
        hint.stringValue = hotkeyStatus == noErr ? help : help + " · ⌥⌘C unavailable (\(hotkeyStatus)); open from Dock/menu bar."
        if diagnostics || isSmokeTest {
            let report: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "recordCount": records.count, "visibleCount": visible.count, "hotkeyStatus": Int(hotkeyStatus), "hotkeyDeliveries": hotkeyDeliveries, "windowShows": windowShows, "paused": settings.paused, "busy": busy, "pastePending": pastePending, "automaticPasteAuthorized": AXIsProcessTrusted(), "windowVisible": window.isVisible, "diskBytes": capturedDiskBytes]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                let url = root.appendingPathComponent("diagnostics.json")
                try? data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
    }

    @objc func showSettings() {
        let alert = NSAlert(); alert.messageText = "ClipboardShelf settings"
        alert.informativeText = "Limits evict oldest unpinned items. Pinned entries can exceed them. Exclusions use exact app bundle IDs. Nothing is sent to a server."
        let itemField = NSTextField(string: String(settings.maxItems))
        let sizeField = NSTextField(string: String(settings.maxMiB))
        let excludeField = NSTextField(string: settings.excludedBundles.joined(separator: ", "))
        let box = NSStackView(views: [NSTextField(labelWithString: "History items (20–1000)"), itemField, NSTextField(labelWithString: "Disk budget in MiB (32–2048)"), sizeField, NSTextField(labelWithString: "Exclude bundle IDs (comma-separated)"), excludeField])
        box.orientation = .vertical; box.alignment = .leading; box.spacing = 8
        box.frame = NSRect(x: 0, y: 0, width: 420, height: 175)
        for field in [itemField, sizeField, excludeField] { field.widthAnchor.constraint(equalToConstant: 420).isActive = true }
        alert.accessoryView = box; alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let count = Int(itemField.stringValue), (20...1000).contains(count), let size = Int(sizeField.stringValue), (32...2048).contains(size) else { message("Settings not changed: enter item count 20–1000 and MiB 32–2048."); return }
        settings.maxItems = count; settings.maxMiB = size
        settings.excludedBundles = excludeField.stringValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        invalidateCaptures()
        persistSettings()
        work { self.store.maxItems = count; self.store.maxBytes = Int64(size) * 1024 * 1024; try self.store.enforceLimits(); return "Settings saved." }
    }
}

@main
struct ClipboardShelfMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ShelfApp(); app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
