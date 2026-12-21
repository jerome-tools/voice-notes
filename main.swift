import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Global shortcut ⌥T (on its own it only types "†")

enum Shortcut {
    static let label = "⌥T"
    private static var ref: EventHotKeyRef?

    static func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in (NSApp.delegate as? AppDelegate)?.transcribeFromShortcut() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x564E_5453), id: 1)  // "VNTS"
        RegisterEventHotKey(UInt32(kVK_ANSI_T), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &ref)
    }
}

// MARK: - Transcript window

/// Accepts audio files dropped anywhere on the window.
final class DropView: NSView {
    var onDrop: (URL) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func audioURL(_ info: NSDraggingInfo) -> URL? {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        return urls.first { WhatsApp.audioExtensions.contains($0.pathExtension.lowercased()) }
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { audioURL(info) == nil ? [] : .copy }

    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        guard let url = audioURL(info) else { return false }
        onDrop(url)
        return true
    }
}

@MainActor
final class TranscriptWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let title = NSTextField(labelWithString: "")
    private let textView = NSTextView()
    private let spinner = NSProgressIndicator()
    private let languages = NSSegmentedControl()
    private let copyButton = NSButton(title: "Copy", target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private var transcripts: [Transcriber.Transcript] = []
    private var label = ""
    private var job: Task<Void, Never>?

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Voice Notes"
        window.minSize = NSSize(width: 340, height: 220)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self

        let content = DropView()
        content.onDrop = { [weak self] url in self?.transcribe(url, label: url.deletingPathExtension().lastPathComponent) }
        window.contentView = content

        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        textView.isEditable = true
        textView.isRichText = false
        textView.font = .systemFont(ofSize: 15)
        textView.textContainerInset = NSSize(width: 4, height: 8)
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.unregisterDraggedTypes()  // let drops reach the window instead
        scroll.documentView = textView

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        languages.segmentStyle = .rounded
        languages.target = self
        languages.action = #selector(switchLanguage)
        languages.toolTip = "Wrong language? Switch here."

        copyButton.target = self
        copyButton.action = #selector(copyText)
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "c"
        copyButton.keyEquivalentModifierMask = [.command, .shift]
        copyButton.toolTip = "Copy the transcript (⇧⌘C)"

        let header = NSStackView(views: [title, spinner])
        header.orientation = .horizontal
        let footer = NSStackView(views: [languages, NSView(), copyButton])
        footer.orientation = .horizontal
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.isHidden = true
        let stack = NSStackView(views: [header, scroll, footer, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            footer.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            header.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            hint.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        window.center()
        show(title: "Drop a voice message here", text: """
        Press \(Shortcut.label) to transcribe the latest WhatsApp voice message, \
        or drag any audio file onto this window.
        """)
    }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// A small grey line under the transcript.
    func note(_ text: String) {
        hint.stringValue = text
        hint.isHidden = false
    }

    func showError(_ message: String) {
        present()
        job?.cancel()
        spinner.stopAnimation(nil)
        show(title: "Couldn't transcribe", text: message)
    }

    func transcribe(_ url: URL, label: String) {
        present()
        job?.cancel()
        transcripts = []
        self.label = label
        spinner.startAnimation(nil)
        show(title: label, text: "Transcribing…")
        job = Task {
            do {
                let results = try await Transcriber.transcribe(url) { status in
                    Task { @MainActor in
                        guard self.transcripts.isEmpty else { return }
                        self.textView.string = status
                    }
                }
                guard !Task.isCancelled else { return }
                spinner.stopAnimation(nil)
                transcripts = results
                languages.segmentCount = results.count
                for (i, result) in results.enumerated() {
                    languages.setLabel(result.language, forSegment: i)
                    languages.setWidth(0, forSegment: i)
                }
                languages.selectedSegment = 0
                languages.isHidden = results.count < 2
                showTranscript(0)
            } catch {
                guard !Task.isCancelled else { return }
                spinner.stopAnimation(nil)
                show(title: "Couldn't transcribe", text: error.localizedDescription)
            }
        }
    }

    private func showTranscript(_ index: Int) {
        let transcript = transcripts[index]
        title.stringValue = "\(label) · \(transcript.language)"
        textView.string = transcript.text.isEmpty ? "No speech found in this voice message." : transcript.text
        copyButton.isEnabled = !transcript.text.isEmpty
    }

    private func show(title text: String, text body: String) {
        hint.isHidden = true
        title.stringValue = text
        textView.string = body
        languages.isHidden = true
        copyButton.isEnabled = false
    }

    @objc private func switchLanguage() {
        guard transcripts.indices.contains(languages.selectedSegment) else { return }
        showTranscript(languages.selectedSegment)
    }

    @objc private func copyText() {
        let text = textView.selectedRange().length > 0
            ? (textView.string as NSString).substring(with: textView.selectedRange())
            : textView.string
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copyButton.title = "Copied ✓"
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copyButton.title = "Copy"
        }
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private lazy var transcriptWindow = TranscriptWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice Notes")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.menu = menu
        menu.delegate = self
        Shortcut.register()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { transcriptWindow.transcribe(url, label: url.deletingPathExtension().lastPathComponent) }
    }

    /// ⌥T: the voice message under the mouse in WhatsApp, or the newest one when the mouse is elsewhere.
    func transcribeFromShortcut() {
        let canPoint = AXIsProcessTrusted()
        if !canPoint {
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(prompt)
        }
        Task {
            do {
                let messages = try await Task.detached { try WhatsApp.recent(limit: 500) }.value
                var chosen = messages.first
                if canPoint {
                    switch WhatsApp.Hover.voiceMessageUnderMouse(among: messages) {
                    case .found(let message): chosen = message
                    case .notOverWhatsApp: break
                    case .notFound:
                        transcriptWindow.showError("""
                        Couldn't tell which voice message is under the mouse. Put the mouse right on the \
                        voice message (on its play button or its length) and press \(Shortcut.label) again.
                        """)
                        return
                    }
                }
                guard let message = chosen else {
                    transcriptWindow.showError("""
                    No voice messages found yet. Play the voice message once in WhatsApp \
                    (so it downloads), then try again.
                    """)
                    return
                }
                transcribe(message)
                if !canPoint {
                    transcriptWindow.note("""
                    To pick a voice message by pointing at it, turn on Voice Notes in System Settings → \
                    Privacy & Security → Accessibility. Until then \(Shortcut.label) takes the newest one.
                    """)
                }
            } catch {
                transcriptWindow.showError(error.localizedDescription)
            }
        }
    }

    private func transcribe(_ message: WhatsApp.VoiceMessage) {
        guard let url = message.url else {
            transcriptWindow.showError("""
            The voice message from \(message.label) hasn't been downloaded yet. \
            Play it once in WhatsApp, then try again.
            """)
            return
        }
        transcriptWindow.transcribe(url, label: message.label)
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("Transcribe Newest Voice Message", #selector(latestClicked)))
        let tip = NSMenuItem(title: "Tip: point at a voice message in WhatsApp and press \(Shortcut.label)", action: nil, keyEquivalent: "")
        tip.isEnabled = false
        menu.addItem(tip)

        let recent = NSMenuItem(title: "Recent Voice Messages", action: nil, keyEquivalent: "")
        let list = NSMenu()
        let messages = (try? WhatsApp.recent(limit: 15)) ?? []
        for message in messages {
            let entry = item(message.label, #selector(recentClicked(_:)))
            entry.representedObject = message
            list.addItem(entry)
        }
        if messages.isEmpty { list.addItem(withTitle: "None found", action: nil, keyEquivalent: "") }
        recent.submenu = list
        menu.addItem(recent)

        menu.addItem(item("Transcribe a File…", #selector(chooseFile)))
        menu.addItem(.separator())
        menu.addItem(item("Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled))
        menu.addItem(item("Quit Voice Notes", #selector(NSApplication.terminate(_:)), target: NSApp))
    }

    private func item(_ title: String, _ action: Selector, on: Bool? = nil, target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target ?? self
        if let on { item.state = on ? .on : .off }
        return item
    }

    @objc private func latestClicked() { transcribeFromShortcut() }

    @objc private func recentClicked(_ sender: NSMenuItem) {
        if let message = sender.representedObject as? WhatsApp.VoiceMessage { transcribe(message) }
    }

    @objc private func chooseFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.message = "Choose a voice message or audio file to transcribe"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        transcriptWindow.transcribe(url, label: url.deletingPathExtension().lastPathComponent)
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at Login"
            alert.informativeText = """
            Move Voice Notes into your Applications folder and try again, or add it under \
            System Settings → General → Login Items.

            \(error.localizedDescription)
            """
            alert.runModal()
        }
    }

    /// Menu bar apps have no Edit menu, so ⌘C / ⌘A wouldn't work in the transcript without this.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem())
        main.addItem(editItem)
        NSApp.mainMenu = main
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
