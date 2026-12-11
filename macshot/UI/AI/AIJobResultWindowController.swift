import AppKit

@MainActor final class AIJobResultWindowController {
    static let shared = AIJobResultWindowController()
    private var viewers: [ObjectIdentifier: JobViewer] = [:]
    private var toast: NSPanel?

    func track(handle: AgentJobHandle) {
        let id = ObjectIdentifier(handle)
        if let viewer = viewers[id] {
            viewer.reopen()
            return
        }
        if handle.job.preset == .clipboardBundle, handle.finalResult?.succeeded == true {
            showClipboardToast()
            return
        }
        let viewer = JobViewer(handle: handle)
        viewers[id] = viewer
        viewer.onRelease = { [weak self] in self?.viewers.removeValue(forKey: id) }
        let screen = NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            let size = viewer.window.frame.size
            let offset = CGFloat((viewers.count - 1) % 4) * 22
            viewer.window.setFrameOrigin(NSPoint(x: max(frame.minX, frame.maxX - size.width - 18 - offset),
                                                y: max(frame.minY, frame.maxY - size.height - 18 - offset)))
        }
        viewer.start()
    }

    private func showClipboardToast() {
        toast?.close()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 332, height: 54),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.appearance = NSAppearance(named: .darkAqua)
        let hud = NSVisualEffectView()
        hud.state = .active
        hud.material = .hudWindow
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 12
        hud.layer?.masksToBounds = true
        panel.contentView = hud
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        image.contentTintColor = .systemGreen
        let label = NSTextField(labelWithString: "Skopiowano obraz + prompt do schowka")
        let row = NSStackView(views: [image, label])
        row.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(row)
        NSLayoutConstraint.activate([row.centerXAnchor.constraint(equalTo: hud.centerXAnchor),
                                     row.centerYAnchor.constraint(equalTo: hud.centerYAnchor)])
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 18, y: frame.maxY - panel.frame.height - 18))
        }
        toast = panel
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self, weak panel] in
            guard let self, let panel, self.toast === panel else { return }
            panel.close()
            self.toast = nil
        }
    }
}

@MainActor private final class JobViewer: NSObject, NSWindowDelegate {
    let window: NSPanel
    var onRelease: (() -> Void)?
    private let handle: AgentJobHandle
    private let log = NSTextView()
    private let spinner = NSProgressIndicator()
    private let badge = NSImageView()
    private let state = NSTextField(labelWithString: "")
    private let stop = NSButton()
    private var closed = false

    init(handle: AgentJobHandle) {
        self.handle = handle
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 492, height: 320),
                         styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.title = "ShotCraft AI"
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 472, height: 190)
        window.appearance = NSAppearance(named: .darkAqua)
        buildContent()
    }

    func start() {
        log.string = handle.accumulatedLog
        log.scrollToEndOfDocument(nil)
        handle.onLogChunk = { [weak self] chunk in self?.append(chunk) }
        handle.onCompletion = { [weak self] result in self?.finish(result) }
        if let result = handle.finalResult {
            finish(result)
        } else {
            state.stringValue = "W toku"
            stop.isEnabled = handle.isRunning
            spinner.startAnimation(nil)
        }
        window.orderFrontRegardless()
    }

    func reopen() {
        closed = false
        log.string = handle.accumulatedLog
        if let result = handle.finalResult { finish(result) }
        log.scrollToEndOfDocument(nil)
        window.orderFrontRegardless()
    }

    private func buildContent() {
        let hud = NSVisualEffectView()
        hud.material = .hudWindow
        hud.state = .active
        window.contentView = hud

        let preset = handle.job.preset
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: preset.symbolName, accessibilityDescription: nil)
        let folder = handle.job.workspaceURL.lastPathComponent
        let title = NSTextField(labelWithString: folder.isEmpty ? preset.displayName : "\(preset.displayName) — \(folder)")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        badge.isHidden = true
        let header = NSStackView(views: [icon, title, NSView(), spinner, badge, state])

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        log.isEditable = false
        log.isSelectable = true
        log.isRichText = false
        log.backgroundColor = NSColor(white: 0.08, alpha: 1)
        log.textColor = .labelColor
        log.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        log.textContainerInset = NSSize(width: 8, height: 8)
        log.isVerticallyResizable = true
        log.isHorizontallyResizable = false
        log.autoresizingMask = [.width]
        log.textContainer?.widthTracksTextView = true
        scroll.documentView = log

        stop.title = "Zatrzymaj"
        stop.target = self
        stop.action = #selector(cancelJob)
        let copy = NSButton(title: "Kopiuj wynik", target: self, action: #selector(copyResult))
        let open = NSButton(title: "Otwórz folder zadania", target: self, action: #selector(openFolder))
        let close = NSButton(title: "Zamknij", target: self, action: #selector(closeWindow))
        for button in [stop, copy, open, close] {
            button.bezelStyle = .rounded
            button.controlSize = .small
        }
        let actions = NSStackView(views: [stop, copy, open, NSView(), close])
        let content = NSStackView(views: [header, scroll, actions])
        content.orientation = .vertical
        content.alignment = .width
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: hud.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: hud.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: hud.topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: hud.bottomAnchor, constant: -12)
        ])
    }

    private func append(_ chunk: String) {
        guard !closed, !chunk.isEmpty, let storage = log.textStorage else { return }
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        storage.append(NSAttributedString(string: chunk, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        log.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
    }

    private func finish(_ result: AgentJobResult) {
        spinner.stopAnimation(nil)
        stop.isEnabled = false
        let success = result.succeeded
        badge.image = NSImage(systemSymbolName: success ? "checkmark.circle.fill" : "xmark.circle.fill",
                              accessibilityDescription: success ? "Ukończono" : "Błąd")
        badge.contentTintColor = success ? .systemGreen : .systemRed
        badge.isHidden = false
        state.stringValue = "Kod \(result.exitCode)"
        if !result.summaryText.isEmpty && !result.logText.contains(result.summaryText) {
            append((log.string.isEmpty ? "" : "\n\n") + result.summaryText)
        }
        if closed { onRelease?() }
    }

    @objc private func cancelJob() {
        stop.isEnabled = false
        state.stringValue = "Zatrzymywanie…"
        handle.cancel()
    }

    @objc private func copyResult() {
        let summary = handle.finalResult?.summaryText ?? ""
        let text = summary.isEmpty ? handle.accumulatedLog : summary
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func openFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([handle.job.imageURL, handle.job.logURL])
    }

    @objc private func closeWindow() { window.close() }

    func windowWillClose(_ notification: Notification) {
        closed = true
        if !handle.isRunning { onRelease?() }
    }
}
