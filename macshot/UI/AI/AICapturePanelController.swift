import AppKit
import QuartzCore

@MainActor protocol AICapturePanelDelegate: AnyObject {
    func aiCapturePanelDidDismiss(_ controller: AICapturePanelController)
    func aiCapturePanel(_ controller: AICapturePanelController, didStartJob handle: AgentJobHandle)
    func aiCapturePanelDidRequestOpenSettings(_ controller: AICapturePanelController)
}

private final class CaptureHUD: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var shortcut: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if attachedSheet == nil, shortcut?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, shortcut?(event) == true { return }
        super.sendEvent(event)
    }
}

private final class AudioMeter: NSView {
    var level: Float = 0 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let segments = 10
        let width = bounds.width / CGFloat(segments)
        for index in 0..<segments {
            let active = Float(index) < min(1, max(0, level)) * Float(segments)
            (active ? NSColor.systemRed : NSColor.quaternaryLabelColor).setFill()
            let height = 4 + CGFloat(index) * 1.4
            NSBezierPath(roundedRect: NSRect(x: CGFloat(index) * width, y: bounds.midY - height / 2,
                                            width: max(1, width - 2), height: height),
                         xRadius: 1, yRadius: 1).fill()
        }
    }
}

private final class PromptEditor: NSTextView {
    override var needsPanelToBecomeKey: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let hint = "Opisz co zmienić lub użyj mikrofonu… (⌘↩ wyślij)" as NSString
        let inset = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        hint.draw(in: bounds.insetBy(dx: inset, dy: textContainerInset.height),
                  withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13),
                                   .foregroundColor: NSColor.placeholderTextColor])
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }
}

@MainActor final class AICapturePanelController: NSObject, NSWindowDelegate {
    weak var delegate: AICapturePanelDelegate?
    private let settings = AICaptureSettings.shared
    private let recorder = VoiceRecorder()
    private var panel: CaptureHUD?
    private var appName: String?
    private var windowTitle: String?
    private var imageProvider: (() -> NSImage?)?
    private var ocrProvider: ((@escaping (String?) -> Void) -> Void)?
    private var voiceTask: Task<Void, Never>?
    private enum Phase { case ready, requestingMic, recording, transcribing, dispatching }
    private var phase = Phase.ready { didSet { updateControls() } }

    private let preview = NSImageView()
    private let mic = NSButton()
    private let meter = AudioMeter()
    private let status = NSTextField(labelWithString: "")
    private let prompt = PromptEditor()
    private let agents = NSPopUpButton()
    private let workspaces = NSPopUpButton()
    private let copyButton = NSButton()
    private let sendButton = NSButton()
    private var selectedPath: String?
    private var refreshOnFocus = false

    func show(anchorScreenRect: NSRect, screen: NSScreen, appName: String?, windowTitle: String?,
              captureImageProvider: @escaping () -> NSImage?,
              ocrProvider: @escaping (@escaping (String?) -> Void) -> Void) {
        if panel != nil { closePanel() }
        self.appName = appName
        self.windowTitle = windowTitle
        imageProvider = captureImageProvider
        self.ocrProvider = ocrProvider
        let frame = screen.visibleFrame
        let size = NSSize(width: min(406, frame.width), height: min(440, frame.height))
        let window = CaptureHUD(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel = window
        refreshOnFocus = false
        window.delegate = self
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.hasShadow = true
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = "ShotCraft AI"
        window.shortcut = { [weak self] in self?.handleKey($0) ?? false }
        window.contentView = makeContent()
        prompt.string = ""
        preview.image = captureImageProvider()
        phase = .ready
        status.stringValue = "Gotowy"
        configureRecorder()
        window.setFrameOrigin(Self.position(size: size, anchor: anchorScreenRect, frame: frame))
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(prompt)
    }

    private static func position(size: NSSize, anchor: NSRect, frame: NSRect) -> NSPoint {
        let maxX = frame.maxX - size.width, maxY = frame.maxY - size.height
        let x = min(max(anchor.midX - size.width / 2, frame.minX), maxX)
        let y = min(max(anchor.maxY - size.height, frame.minY), maxY)
        let candidates = [NSPoint(x: anchor.maxX + 14, y: y),
                          NSPoint(x: anchor.minX - size.width - 14, y: y),
                          NSPoint(x: x, y: anchor.minY - size.height - 14),
                          NSPoint(x: x, y: anchor.maxY + 14)]
        return candidates.first { frame.contains(NSRect(origin: $0, size: size)) }
            ?? NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2)
    }

    func dismiss() {
        guard panel != nil else { return }
        closePanel()
        delegate?.aiCapturePanelDidDismiss(self)
    }

    private func closePanel() {
        guard let window = panel else { return }
        panel = nil
        voiceTask?.cancel()
        voiceTask = nil
        recorder.onAutoStop = nil
        recorder.onError = nil
        recorder.cancelRecording()
        meter.level = 0
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        window.delegate = nil
        window.close()
        imageProvider = nil
        ocrProvider = nil
        preview.image = nil
    }

    func windowWillClose(_ notification: Notification) {
        dismiss()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard refreshOnFocus else { return }
        refreshOnFocus = false
        refreshPreview()
    }

    func windowDidResignKey(_ notification: Notification) {
        refreshOnFocus = true
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
        switch (event.keyCode, flags) {
        case (53, []): if !event.isARepeat { dismiss() }
        case (36, .command), (76, .command): if !event.isARepeat { send() }
        case (49, .option): if !event.isARepeat { toggleMic() }
        default:
            guard flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "m" else { return false }
            if !event.isARepeat { toggleMic() }
        }
        return true
    }

    private func makeContent() -> NSView {
        let hud = NSVisualEffectView()
        hud.material = .hudWindow
        hud.state = .active
        hud.wantsLayer = true
        hud.layer?.cornerRadius = 14
        hud.layer?.masksToBounds = true
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        hud.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: hud.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: hud.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: hud.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: hud.bottomAnchor, constant: -12)
        ])

        let title = NSTextField(labelWithString: "ShotCraft AI")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        let brand = NSImageView(image: symbol("sparkles"))
        brand.contentTintColor = .controlAccentColor
        let pill = NSTextField(labelWithString: appName.map { "  " + $0 + "  " } ?? "")
        pill.font = .systemFont(ofSize: 11, weight: .medium)
        pill.textColor = .secondaryLabelColor
        pill.lineBreakMode = .byTruncatingTail
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 6
        pill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        pill.isHidden = appName?.isEmpty != false
        pill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let gear = iconButton("gearshape", "Ustawienia AI", #selector(openSettings))
        let close = iconButton("xmark", "Zamknij (Esc)", #selector(closeAction))
        stack.addArrangedSubview(row([brand, title, pill, NSView(), gear, close]))

        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.cornerRadius = 6
        preview.layer?.masksToBounds = true
        preview.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        preview.widthAnchor.constraint(equalToConstant: 80).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let hint = NSTextField(wrappingLabelWithString: "Możesz nadal rysować strzałki i ramki na zaznaczeniu")
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        stack.addArrangedSubview(row([preview, hint, iconButton("arrow.clockwise", "Odśwież podgląd", #selector(refreshPreview))]))

        configure(mic, title: "", action: #selector(toggleMic))
        mic.wantsLayer = true
        meter.widthAnchor.constraint(equalToConstant: 42).isActive = true
        meter.heightAnchor.constraint(equalToConstant: 22).isActive = true
        stack.addArrangedSubview(row([mic, meter, NSView()]))
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(status)

        let chips = ["Napraw UI", "Zmień kod", "Wyjaśnij", "OCR → MD"].enumerated().map { index, title -> NSButton in
            let chip = NSButton(title: title, target: self, action: #selector(insertChip(_:)))
            chip.tag = index
            chip.controlSize = .small
            chip.bezelStyle = .roundRect
            return chip
        }
        stack.addArrangedSubview(row(chips + [NSView()]))
        let editorScroll = NSScrollView()
        editorScroll.borderType = .bezelBorder
        editorScroll.hasVerticalScroller = true
        editorScroll.autohidesScrollers = true
        prompt.isRichText = false
        prompt.allowsUndo = true
        prompt.font = .systemFont(ofSize: 13)
        prompt.textContainerInset = NSSize(width: 6, height: 7)
        prompt.isVerticallyResizable = true
        prompt.isHorizontallyResizable = false
        prompt.autoresizingMask = [.width]
        prompt.textContainer?.widthTracksTextView = true
        editorScroll.documentView = prompt
        editorScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 54).isActive = true
        stack.addArrangedSubview(editorScroll)

        agents.removeAllItems()
        for preset in AIAgentPreset.allCases {
            agents.addItem(withTitle: preset.displayName)
            agents.lastItem?.image = symbol(preset.symbolName)
        }
        agents.selectItem(at: AIAgentPreset.allCases.firstIndex(of: settings.selectedPreset) ?? 0)
        agents.target = self
        agents.action = #selector(presetChanged)
        workspaces.target = self
        workspaces.action = #selector(workspaceChanged)
        selectedPath = settings.suggestedWorkspace(forAppName: appName)
        populateWorkspaces()
        stack.addArrangedSubview(row([agents, workspaces, NSView()]))
        let ocr = checkbox("Dołącz OCR", settings.includeOCRContext, #selector(ocrChanged(_:)))
        let context = checkbox("Kontekst aplikacji", settings.includeAppContext, #selector(appContextChanged(_:)))
        let copy = checkbox("Kopiuj obraz do schowka", settings.autoCopyImageOnDispatch, #selector(autoCopyChanged(_:)))
        stack.addArrangedSubview(row([ocr, context, NSView()]))
        stack.addArrangedSubview(row([copy, NSView()]))
        configure(copyButton, title: "Kopiuj obraz + prompt", action: #selector(copyBundle))
        configure(sendButton, title: "Wyślij (⌘↩)", action: #selector(send))
        sendButton.bezelColor = .controlAccentColor
        stack.addArrangedSubview(row([copyButton, NSView(), sendButton]))
        return hud
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.alignment = .centerY
        stack.spacing = 7
        return stack
    }

    private func symbol(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(size: .zero)
    }

    private func iconButton(_ name: String, _ label: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: symbol(name), target: self, action: action)
        button.isBordered = false
        button.toolTip = label
        button.setAccessibilityLabel(label)
        return button
    }

    private func configure(_ button: NSButton, title: String, action: Selector) {
        button.bezelStyle = .rounded
        button.title = title
        button.target = self
        button.action = action
    }

    private func checkbox(_ title: String, _ value: Bool, _ action: Selector) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: self, action: action)
        button.state = value ? .on : .off
        button.controlSize = .small
        return button
    }

    @objc private func closeAction() { dismiss() }
    @objc private func openSettings() {
        closePanel()
        delegate?.aiCapturePanelDidRequestOpenSettings(self)
    }
    @objc private func refreshPreview() { preview.image = imageProvider?() }
    @objc private func ocrChanged(_ button: NSButton) { settings.includeOCRContext = button.state == .on }
    @objc private func appContextChanged(_ button: NSButton) { settings.includeAppContext = button.state == .on }
    @objc private func autoCopyChanged(_ button: NSButton) { settings.autoCopyImageOnDispatch = button.state == .on }

    @objc private func insertChip(_ button: NSButton) {
        let starters = ["Zaproponuj poprawkę interfejsu w zaznaczonym miejscu.",
                        "Zmień kod odpowiedzialny za element widoczny na zrzucie.",
                        "Wyjaśnij, co widać na zrzucie i jak to działa.",
                        "Przepisz tekst ze zrzutu do Markdown, zachowując nagłówki i listy."]
        let suffix = prompt.string.isEmpty ? " " : "\n"
        prompt.insertText(starters[button.tag] + suffix, replacementRange: NSRange(location: 0, length: 0))
        panel?.makeFirstResponder(prompt)
    }

    @objc private func presetChanged() {
        settings.selectedPreset = AIAgentPreset.allCases[agents.indexOfSelectedItem]
        populateWorkspaces()
    }

    private func populateWorkspaces() {
        workspaces.removeAllItems()
        var paths = [String]()
        for path in [selectedPath, settings.suggestedWorkspace(forAppName: appName)].compactMap({ $0 }) + settings.recentWorkspaces
            where !path.isEmpty && !paths.contains(path) { paths.append(path) }
        workspaces.addItem(withTitle: "Folder roboczy")
        for path in paths {
            let item = NSMenuItem(title: URL(fileURLWithPath: path).lastPathComponent, action: nil, keyEquivalent: "")
            item.representedObject = path
            item.toolTip = path
            workspaces.menu?.addItem(item)
            if path == selectedPath { workspaces.select(item) }
        }
        workspaces.menu?.addItem(.separator())
        workspaces.addItem(withTitle: "Wybierz folder…")
        workspaces.isHidden = !settings.selectedPreset.needsWorkspace
        workspaces.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        workspaces.cell?.lineBreakMode = .byTruncatingMiddle
    }

    @objc private func workspaceChanged() {
        if workspaces.selectedItem === workspaces.lastItem {
            guard let window = panel else { return }
            populateWorkspaces()
            let picker = NSOpenPanel()
            picker.canChooseFiles = false
            picker.canChooseDirectories = true
            picker.level = window.level
            picker.beginSheetModal(for: window) { [weak self] response in
                guard let self, self.panel === window, response == .OK, let path = picker.url?.path else { return }
                self.selectWorkspace(path)
            }
        } else if let path = workspaces.selectedItem?.representedObject as? String {
            selectWorkspace(path)
        } else {
            selectedPath = nil
        }
    }

    private func selectWorkspace(_ path: String) {
        settings.recordRecentWorkspace(path)
        selectedPath = path
        populateWorkspaces()
    }

    private func setStatus(_ text: String) {
        status.stringValue = text
        status.toolTip = text
        status.setAccessibilityValue(text)
    }

    private func updateControls() {
        let recording = phase == .recording
        mic.isEnabled = phase == .ready || recording
        sendButton.isEnabled = phase == .ready
        copyButton.isEnabled = phase == .ready
        mic.title = recording ? "Stop 0:00" : "Nagraj głos (⌥Space)"
        mic.image = symbol(recording ? "stop.fill" : "mic.fill")
        mic.imagePosition = .imageLeading
        mic.bezelColor = recording ? .systemRed : nil
        mic.layer?.removeAnimation(forKey: "recordingPulse")
        if recording && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0.62
            pulse.duration = 0.75
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            mic.layer?.add(pulse, forKey: "recordingPulse")
        }
        if !recording { meter.level = 0 }
    }

    private func configureRecorder() {
        recorder.onLevelUpdate = { [weak self] in self?.meter.level = $0 }
        recorder.onDurationUpdate = { [weak self] elapsed in
            let seconds = Int(elapsed)
            self?.mic.title = String(format: "Stop %d:%02d", seconds / 60, seconds % 60)
        }
        recorder.onAutoStop = { [weak self] url in self?.startTranscription(url) }
        recorder.onError = { [weak self] error in
            self?.phase = .ready
            self?.setStatus(error.localizedDescription)
        }
    }

    @objc private func toggleMic() {
        guard let window = panel else { return }
        if phase == .recording {
            do { startTranscription(try recorder.stopRecording()) }
            catch { phase = .ready; setStatus(error.localizedDescription) }
            return
        }
        guard phase == .ready else { return }
        phase = .requestingMic
        setStatus("Oczekiwanie na mikrofon…")
        voiceTask = Task { [weak self] in
            guard let self else { return }
            let granted = await recorder.requestPermissionIfNeeded()
            guard !Task.isCancelled, panel === window else { return }
            guard granted else {
                phase = .ready
                setStatus("Brak dostępu do mikrofonu. Sprawdź ustawienia prywatności macOS.")
                return
            }
            do {
                try recorder.startRecording()
                phase = .recording
                setStatus("Nagrywanie…")
            } catch {
                phase = .ready
                setStatus(error.localizedDescription)
            }
        }
    }

    private func startTranscription(_ url: URL) {
        guard let window = panel, phase == .recording else { return }
        phase = .transcribing
        setStatus("Transkrypcja…")
        voiceTask = Task { [weak self] in
            defer { try? FileManager.default.removeItem(at: url) }
            guard let self else { return }
            do {
                let text: String
                do {
                    text = try await TranscriptionService.shared.transcribe(wavURL: url)
                } catch TranscriptionError.hostApprovalRequired(let host, let endpoint) {
                    guard !Task.isCancelled, panel === window else { return }
                    let alert = NSAlert()
                    alert.messageText = "Wysłać nagranie do hosta \(host)?"
                    alert.informativeText = "Zgoda pozwoli wysyłać kolejne nagrania do tego hosta."
                    alert.addButton(withTitle: "Zatwierdź")
                    alert.addButton(withTitle: "Anuluj")
                    let response = await alert.beginSheetModal(for: window)
                    guard !Task.isCancelled, panel === window else { return }
                    guard response == .alertFirstButtonReturn else {
                        phase = .ready
                        setStatus("Anulowano transkrypcję.")
                        return
                    }
                    settings.approveHost(for: endpoint)
                    text = try await TranscriptionService.shared.transcribe(wavURL: url)
                }
                guard !Task.isCancelled, panel === window else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let end = (prompt.string as NSString).length
                    prompt.insertText((end == 0 ? "" : "\n") + trimmed,
                                      replacementRange: NSRange(location: end, length: 0))
                }
                window.makeFirstResponder(prompt)
                setStatus(trimmed.isEmpty ? "Nie wykryto mowy." : "Gotowy")
            } catch {
                guard !Task.isCancelled, panel === window else { return }
                setStatus(error.localizedDescription)
            }
            phase = .ready
        }
    }

    @objc private func send() { submit(preset: settings.selectedPreset) }
    @objc private func copyBundle() { submit(preset: .clipboardBundle) }

    private func submit(preset: AIAgentPreset) {
        guard phase == .ready, let window = panel else { return }
        guard let image = imageProvider?() else { setStatus("Nie można pobrać zaznaczenia."); return }
        let path = preset.needsWorkspace ? selectedPath ?? "" : ""
        guard !preset.needsWorkspace || !path.isEmpty else { setStatus("Wybierz folder roboczy."); return }
        let text = prompt.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let app = settings.includeAppContext ? appName : nil
        let title = settings.includeAppContext ? windowTitle : nil
        phase = .dispatching
        let finish: (String?) -> Void = { [weak self] ocr in
            guard let self, self.panel === window, self.phase == .dispatching else { return }
            do {
                let context = AICaptureContext(appName: app, windowTitle: title, ocrText: ocr)
                let handle = try AgentDispatcher.shared.dispatch(image: image, prompt: text, preset: preset,
                                                                 workspacePath: path, context: context, settings: self.settings)
                self.closePanel()
                self.delegate?.aiCapturePanel(self, didStartJob: handle)
            } catch {
                self.phase = .ready
                self.setStatus(error.localizedDescription)
            }
        }
        let collectContext = { [weak self] in
            guard let self, self.panel === window else { return }
            if self.settings.includeOCRContext, let provider = self.ocrProvider {
                self.setStatus("Rozpoznawanie tekstu…")
                provider { ocr in DispatchQueue.main.async { finish(ocr) } }
            } else {
                finish(nil)
            }
        }
        #if !OFFLINE
        let endpoint = settings.webhookURL
        if preset == .webhook, !settings.isHostApprovedOrLocal(endpoint),
           let url = URLComponents(string: endpoint), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
           let host = url.host, !host.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Wysłać obraz i prompt do hosta \(host)?"
            alert.informativeText = "Zgoda pozwoli wysyłać kolejne zadania do tego hosta."
            alert.addButton(withTitle: "Zatwierdź")
            alert.addButton(withTitle: "Anuluj")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, self.panel === window else { return }
                guard response == .alertFirstButtonReturn, self.settings.webhookURL == endpoint else {
                    self.phase = .ready
                    self.setStatus("Anulowano wysyłanie.")
                    return
                }
                self.settings.approveHost(for: endpoint)
                collectContext()
            }
            return
        }
        #endif
        collectContext()
    }
}
