import AppKit

@MainActor final class AISettingsViewBuilder: NSObject {
    func makeView() -> NSView { AISettingsForm() }
}

private final class SettingsStack: NSStackView {
    override var isFlipped: Bool { true }
}

@MainActor private final class AISettingsForm: NSScrollView, NSTextFieldDelegate {
    private let settings = AICaptureSettings.shared
    private let form = SettingsStack()
    private let connectionStatus = NSTextField(wrappingLabelWithString: "")
    private let binaryStatus = NSTextField(wrappingLabelWithString: "")
    private let privacyStatus = NSTextField(wrappingLabelWithString: "")
    private var endpoint: NSTextField!
    private var workspace: NSTextField!
    private let mode = NSPopUpButton()
    private let agents = NSPopUpButton()
    private var fieldKeys: [NSTextField: ReferenceWritableKeyPath<AICaptureSettings, String>] = [:]
    private var toggleKeys: [NSButton: ReferenceWritableKeyPath<AICaptureSettings, Bool>] = [:]
    private let cliPresets: [AIAgentPreset] = [.hermes, .codex, .claude]

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 540, height: 420))
        hasVerticalScroller = true
        autohidesScrollers = true
        drawsBackground = false
        borderType = .noBorder
        autoresizingMask = [.width, .height]
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 9
        form.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 20, right: 20)
        form.translatesAutoresizingMaskIntoConstraints = false
        documentView = form
        NSLayoutConstraint.activate([
            form.topAnchor.constraint(equalTo: contentView.topAnchor),
            form.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])
        buildTranscription()
        buildAgents()
        buildPrivacy()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        for (field, key) in fieldKeys { field.stringValue = settings[keyPath: key] }
        for (toggle, key) in toggleKeys { toggle.state = settings[keyPath: key] ? .on : .off }
        agents.selectItem(at: AIAgentPreset.allCases.firstIndex(of: settings.selectedPreset) ?? 0)
        mode.selectItem(at: AITranscriptionMode.allCases.firstIndex(of: settings.transcriptionMode) ?? 0)
    }

    private func section(_ title: String) {
        if let prior = form.arrangedSubviews.last { form.setCustomSpacing(20, after: prior) }
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        form.addArrangedSubview(label)
    }

    private func row(_ title: String?, _ controls: [NSView]) {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        if let title {
            let label = NSTextField(labelWithString: title)
            label.widthAnchor.constraint(equalToConstant: 114).isActive = true
            stack.addArrangedSubview(label)
        }
        controls.forEach { stack.addArrangedSubview($0) }
        form.addArrangedSubview(stack)
        stack.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -40).isActive = true
    }

    private func field(_ key: ReferenceWritableKeyPath<AICaptureSettings, String>, _ label: String,
                       _ placeholder: String, secure: Bool = false) -> NSTextField {
        let input: NSTextField = secure ? NSSecureTextField() : NSTextField()
        input.placeholderString = placeholder
        if !secure { input.stringValue = settings[keyPath: key] }
        input.delegate = self
        input.setAccessibilityLabel(label)
        input.setContentHuggingPriority(.defaultLow, for: .horizontal)
        input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        input.cell?.usesSingleLineMode = true
        input.cell?.isScrollable = true
        fieldKeys[input] = key
        return input
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let input = notification.object as? NSTextField,
              let key = fieldKeys[input], settings[keyPath: key] != input.stringValue else { return }
        settings[keyPath: key] = input.stringValue
    }

    private func action(_ title: String, _ selector: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: selector)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }

    private func addToggle(_ title: String, _ key: ReferenceWritableKeyPath<AICaptureSettings, Bool>) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggle(_:)))
        toggleKeys[button] = key
        button.state = settings[keyPath: key] ? .on : .off
        form.addArrangedSubview(button)
        return button
    }

    @objc private func toggle(_ button: NSButton) {
        guard let key = toggleKeys[button] else { return }
        settings[keyPath: key] = button.state == .on
    }

    private func addStatus(_ label: NSTextField) {
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.isHidden = true
        form.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: form.widthAnchor, constant: -40).isActive = true
    }

    private func report(_ text: String, in label: NSTextField) {
        label.stringValue = text
        label.isHidden = text.isEmpty
    }

    private func buildTranscription() {
        section("Transkrypcja głosu")
        for option in AITranscriptionMode.allCases {
            switch option {
            case .auto: mode.addItem(withTitle: "Auto (endpoint → Apple Speech)")
            case .openAICompatible: mode.addItem(withTitle: "OpenAI-compatible / VoiceCraft / Whisper")
            case .appleSpeech: mode.addItem(withTitle: "Apple Speech (offline)")
            }
        }
        mode.selectItem(at: AITranscriptionMode.allCases.firstIndex(of: settings.transcriptionMode) ?? 0)
        mode.target = self
        mode.action = #selector(modeChanged(_:))
        row("Tryb", [mode, NSView()])
        endpoint = field(\.transcriptionEndpointURL, "Adres transkrypcji", "http://127.0.0.1:8893/v1/audio/transcriptions")
        row("Endpoint", [endpoint])
        let helpers = ["OpenAI", "Local :8893", "Local :8892"].enumerated().map { index, title -> NSButton in
            let button = action(title, #selector(fillEndpoint(_:)))
            button.tag = index
            return button
        }
        row("", helpers + [NSView()])
        row("Model", [field(\.transcriptionModel, "Model transkrypcji", "whisper-1")])
        row("Język", [field(\.transcriptionLanguage, "Język transkrypcji", "pl lub auto")])
        row("Klucz API", [field(\.transcriptionAPIKey, "Klucz API transkrypcji", "", secure: true)])
        row("", [action("Testuj połączenie", #selector(testConnection(_:))), NSView()])
        addStatus(connectionStatus)
    }

    @objc private func modeChanged(_ sender: NSPopUpButton) {
        settings.transcriptionMode = AITranscriptionMode.allCases[sender.indexOfSelectedItem]
        report("", in: connectionStatus)
    }

    @objc private func fillEndpoint(_ sender: NSButton) {
        window?.makeFirstResponder(nil)
        let urls = ["https://api.openai.com/v1/audio/transcriptions",
                    "http://127.0.0.1:8893/v1/audio/transcriptions",
                    "http://127.0.0.1:8892/v1/audio/transcriptions"]
        settings.transcriptionEndpointURL = urls[sender.tag]
        endpoint.stringValue = settings.transcriptionEndpointURL
        report("", in: connectionStatus)
    }

    @objc private func testConnection(_ button: NSButton) {
        window?.makeFirstResponder(nil)
        button.isEnabled = false
        report("Sprawdzanie połączenia…", in: connectionStatus)
        Task { [weak self] in
            guard let self else { return }
            defer { button.isEnabled = true }
            var result = await TranscriptionService.shared.testConnection()
            if case let .failure(error) = result,
               case let TranscriptionError.hostApprovalRequired(host, url) = error, let window {
                let alert = NSAlert()
                alert.messageText = "Zezwolić na połączenie z hostem \(host)?"
                alert.informativeText = "Zgoda obejmie również wysyłanie nagrań do tego hosta."
                alert.addButton(withTitle: "Zatwierdź")
                alert.addButton(withTitle: "Anuluj")
                let response = await alert.beginSheetModal(for: window)
                guard response == .alertFirstButtonReturn, settings.transcriptionEndpointURL == url else {
                    report("Anulowano test.", in: connectionStatus)
                    return
                }
                settings.approveHost(for: url)
                result = await TranscriptionService.shared.testConnection()
            }
            switch result {
            case .success(let message): report(message, in: connectionStatus)
            case .failure(let error): report(error.localizedDescription, in: connectionStatus)
            }
        }
    }

    private func buildAgents() {
        section("Agenci AI (CLI i webhook)")
        for preset in AIAgentPreset.allCases {
            agents.addItem(withTitle: preset.displayName)
            agents.lastItem?.image = NSImage(systemSymbolName: preset.symbolName, accessibilityDescription: nil)
        }
        agents.selectItem(at: AIAgentPreset.allCases.firstIndex(of: settings.selectedPreset) ?? 0)
        agents.target = self
        agents.action = #selector(defaultAgentChanged(_:))
        row("Domyślny agent", [agents, NSView()])
        workspace = field(\.selectedWorkspace, "Domyślny folder roboczy", "~/Projects")
        row("Folder roboczy", [workspace, action("Wybierz…", #selector(chooseWorkspace))])

        let binaries: [(String, ReferenceWritableKeyPath<AICaptureSettings, String>,
                       ReferenceWritableKeyPath<AICaptureSettings, String>)] = [
            ("Hermes", \.hermesBinaryPath, \.hermesExtraArgs),
            ("Codex", \.codexBinaryPath, \.codexExtraArgs),
            ("Claude", \.claudeBinaryPath, \.claudeExtraArgs)
        ]
        for (name, binary, args) in binaries {
            row(name, [field(binary, "Ścieżka do \(name)", "auto"),
                       field(args, "Argumenty \(name)", "Dodatkowe argumenty")])
        }
        row("", [action("Wykryj ścieżki", #selector(detectBinaries(_:))), NSView()])
        addStatus(binaryStatus)
        row("Polecenie własne", [field(\.customCommandTemplate, "Szablon polecenia", "{image} {prompt_file} {cwd}")])
        let shell = addToggle("Użyj powłoki (zsh -lc)", \.customCommandUseShell)
        shell.toolTip = "Powłoka interpretuje składnię polecenia. Używaj wyłącznie zaufanych szablonów."
        row("Adres webhooka", [field(\.webhookURL, "Adres webhooka", "https://…")])
        row("Klucz webhooka", [field(\.webhookAPIKey, "Klucz API webhooka", "", secure: true)])
    }

    @objc private func defaultAgentChanged(_ button: NSPopUpButton) {
        settings.selectedPreset = AIAgentPreset.allCases[button.indexOfSelectedItem]
    }

    @objc private func chooseWorkspace() {
        guard let window else { return }
        window.makeFirstResponder(nil)
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let path = picker.url?.path else { return }
            self.settings.recordRecentWorkspace(path)
            self.workspace.stringValue = path
        }
    }

    @objc private func detectBinaries(_ button: NSButton) {
        window?.makeFirstResponder(nil)
        button.isEnabled = false
        report("Wyszukiwanie…", in: binaryStatus)
        Task { [settings, cliPresets] in
            let lines = await Task.detached(priority: .userInitiated) {
                settings.clearBinaryCache()
                return cliPresets.map { "\($0.displayName): \(settings.resolveBinaryPath(for: $0) ?? "nie znaleziono")" }
            }.value
            report(lines.joined(separator: "\n"), in: binaryStatus)
            button.isEnabled = true
        }
    }

    private func buildPrivacy() {
        section("Kontekst i prywatność")
        _ = addToggle("Dołącz OCR domyślnie", \.includeOCRContext)
        _ = addToggle("Dołącz nazwę aplikacji i okna", \.includeAppContext)
        _ = addToggle("Kopiuj obraz do schowka przy wysyłaniu", \.autoCopyImageOnDispatch)
        form.addArrangedSubview(action("Wyczyść zatwierdzone hosty zewnętrzne", #selector(clearHosts)))
        form.addArrangedSubview(action("Otwórz folder zadań AI", #selector(openJobs)))
        addStatus(privacyStatus)
    }

    @objc private func clearHosts() {
        settings.approvedExternalHosts = []
        report("Usunięto zapisane zgody.", in: privacyStatus)
    }

    @objc private func openJobs() {
        let folder = AgentDispatcher.jobsRootDirectory
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !NSWorkspace.shared.open(folder) { report("Nie można otworzyć folderu zadań.", in: privacyStatus) }
        } catch { report(error.localizedDescription, in: privacyStatus) }
    }
}
