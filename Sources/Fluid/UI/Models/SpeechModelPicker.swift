import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Keep the model list stable while the user tries different dictation languages.
struct SpeechModelPickerContent {
    let models: [SettingsStore.SpeechModel]
    let recommended: SettingsStore.SpeechModel?
    let languageID: String

    init(languageID: String, memoryBytes: UInt64?, availableModels: [SettingsStore.SpeechModel] = SettingsStore.SpeechModel.availableModels, activeModel: SettingsStore.SpeechModel? = nil) {
        let models = availableModels.filter { $0 == activeModel || !VoiceEngineLanguageCatalog.languages(supportedBy: $0, availableModels: availableModels).isEmpty }
        let recommended = memoryBytes.flatMap {
            DashboardModelRecommendationPolicy.speechModel(memoryBytes: $0, language: languageID, available: models)
        }
        self.languageID = languageID
        self.recommended = recommended
        self.models = models.filter { $0 == recommended } + models.filter { $0 != recommended }
    }
}

struct SpeechModelPicker: View {
    @Environment(\.theme) private var theme
    @ObservedObject var viewModel: VoiceEngineSettingsViewModel
    @ObservedObject var settings: SettingsStore
    let memoryBytes: UInt64?
    let close: () -> Void
    @State private var content: SpeechModelPickerContent?
    @State private var selectedModel: SettingsStore.SpeechModel
    @State private var drafts: [SettingsStore.SpeechModel: VoiceEngineLanguageRoute.LanguageBinding] = [:]
    @State private var choices: [SettingsStore.SpeechModel: [VoiceEngineLanguageRoute.LanguageBinding]] = [:]
    @State private var removalTarget: SettingsStore.SpeechModel?
    @State private var selectedCustomModelID: UUID?
    @State private var customRemovalTarget: CustomSpeechModel?
    @State private var isEnteringCustomLink = false
    @State private var customLinkText = ""
    @State private var sort = ModelPickerSort.suggested

    init(viewModel: VoiceEngineSettingsViewModel, settings: SettingsStore, memoryBytes: UInt64?, close: @escaping () -> Void) {
        self.viewModel = viewModel
        self.settings = settings
        self.memoryBytes = memoryBytes
        self.close = close
        self._selectedModel = State(initialValue: settings.selectedSpeechModel)
        self._selectedCustomModelID = State(initialValue: settings.selectedSpeechModel == .customGGUF ? settings.selectedCustomSpeechModel?.id : nil)
    }

    private var selectedCustomModel: CustomSpeechModel? {
        guard let id = self.selectedCustomModelID else { return nil }
        return self.viewModel.customModels.models.first(where: { $0.id == id })
    }

    private var language: VoiceEngineLanguageRoute.LanguageBinding {
        self.drafts[self.selectedModel] ?? VoiceEngineLanguageCatalog.binding(for: self.selectedModel, settings: self.settings)
    }

    private static let columns = ModelPickerColumns(first: "Speed", second: "Accuracy")

    private var rows: [ModelPickerRow] {
        let allowed = self.viewModel.providerFilter == .all ? nil : Set(self.viewModel.filteredSpeechModels)
        return (self.content?.models ?? []).filter { allowed?.contains($0) ?? true }.map { model in
            ModelPickerRow(
                id: model.id,
                name: model.humanReadableName,
                logo: .speech(model),
                firstValue: Int((model.speedPercent * 100).rounded()),
                secondValue: Int((model.accuracyPercent * 100).rounded()),
                badge: model.isNew ? "New" : nil,
                isInUse: model == self.settings.selectedSpeechModel && self.viewModel.isSpeechModelInstalled(model),
                tag: model == self.content?.recommended ? .recommended : nil
            )
        }
    }

    var body: some View {
        let rows = self.sort.apply(self.rows)
        let best = ModelPickerColumns.bestValues(rows)
        ModelPickerSheet(title: "Speech model", close: self.close) {
            if let memory = self.memoryText { Text("This Mac: \(memory) ·") }
            FluidDropdownPicker("Provider", selectedTitle: self.viewModel.providerFilter == .all ? "All providers" : self.viewModel.providerFilter.displayName, selection: self.$viewModel.providerFilter) {
                ForEach(SpeechProviderFilter.allCases) { Text($0.displayName).tag($0) }
            }
            .fluidDropdownStyle(appearance: .text)
            Text("Sort by:")
            ModelPickerSortMenu(columns: Self.columns, sort: self.$sort, offersProvider: true)
        } notice: {
            EmptyView()
        } list: {
            ModelPickerListHeader(columns: Self.columns)
            ForEach(rows) { row in
                ModelPickerRowView(row: row, columns: Self.columns, best: best, isSelected: self.selectedCustomModelID == nil && row.id == self.selectedModel.id, isFirst: row.id == rows.first?.id) {
                    if let model = SettingsStore.SpeechModel(rawValue: row.id) {
                        self.selectedCustomModelID = nil
                        self.selectedModel = model
                    }
                }
            }
            self.customModelsListSection
        } detail: {
            if let custom = self.selectedCustomModel {
                self.customDetail(custom)
            } else if rows.isEmpty, self.content != nil {
                Text("No models match this provider.").fluidText(.body)
            } else if !rows.isEmpty {
                self.detail(self.selectedModel)
            }
        } footer: {
            if let custom = self.selectedCustomModel {
                self.customFooter(custom)
            } else if rows.isEmpty {
                Spacer()
                Button("Done", action: self.close).fluidAction(size: .large)
            } else {
                self.footer(self.selectedModel)
            }
        }
        .onChange(of: rows.map(\.id)) { _, ids in
            if !ids.contains(self.selectedModel.id), let id = ids.first, let model = SettingsStore.SpeechModel(rawValue: id) {
                self.selectedModel = model
            }
        }
        .alert("Remove downloaded model?", isPresented: Binding(get: { self.removalTarget != nil }, set: { if !$0 { self.removalTarget = nil } }), presenting: self.removalTarget) { model in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { self.viewModel.deleteSpeechModel(model) }
        } message: { model in
            Text("This removes the files for \(model.humanReadableName) from this Mac.")
        }
        .alert("Remove custom model?", isPresented: Binding(get: { self.customRemovalTarget != nil }, set: { if !$0 { self.customRemovalTarget = nil } }), presenting: self.customRemovalTarget) { model in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                self.viewModel.customModels.remove(model.id)
                if self.selectedCustomModelID == model.id {
                    self.selectedCustomModelID = self.viewModel.customModels.models.first?.id
                }
            }
        } message: { model in
            Text("This deletes \(model.displayName) from this Mac.")
        }
        .onAppear { self.viewModel.refreshCatalog() }
        .task(id: self.memoryBytes) {
            let active = self.settings.selectedSpeechModel
            let language = VoiceEngineLanguageCatalog.boundLanguageID(settings: self.settings) ?? self.settings.onboardingSelectedLanguageID
            let memory = self.memoryBytes
            _ = await VoiceEngineLanguageCatalog.loadLegacyAppleLocaleIDs()
            guard !Task.isCancelled else { return }
            self.content = SpeechModelPickerContent(languageID: language, memoryBytes: memory, activeModel: active)
        }
        .task(id: self.selectedModel) {
            let model = self.selectedModel
            guard self.choices[model] == nil else { return }
            let choices = await VoiceEngineLanguageCatalog.dictationChoices(for: model)
            guard !Task.isCancelled else { return }
            self.choices[model] = choices
        }
    }

    private var memoryText: String? {
        ModelPickerFormat.memory(self.memoryBytes)
    }

    @ViewBuilder
    private func languageRow(_ model: SettingsStore.SpeechModel) -> some View {
        if self.language == .automatic, self.content != nil {
            let supported = VoiceEngineLanguageCatalog.languages(supportedBy: model)
            FluidFactRow(label: "Dictation language", value: supported.count == 1 ? supported[0].displayName : "Detected automatically")
            if let first = supported.first, supported.count > 1 {
                ModelPickerLanguagesRow(yourLanguage: first.displayName, supportsYourLanguage: true, otherLanguages: supported.dropFirst().map(\.displayName).sorted())
            }
        } else if self.language != .automatic {
            let options = self.choices[model] ?? []
            FluidFactRow(label: "Dictation language") {
                FluidDropdownPicker("Dictation language", selectedTitle: self.language.title, selection: Binding(
                    get: { self.language },
                    set: { self.drafts[model] = $0 }
                )) {
                    ForEach(options) { Text($0.title).tag($0) }
                }
                .fluidDropdownStyle()
                .disabled(options.isEmpty || self.viewModel.areSpeechModelActionsBlocked)
            }
        }
    }

    @ViewBuilder
    private func detail(_ model: SettingsStore.SpeechModel) -> some View {
        let isRecommended = model == self.content?.recommended
        ModelPickerDetailHeader(
            title: model.humanReadableName,
            logo: .speech(model),
            summary: isRecommended ? self.recommendationReason : model.cardDescription
        )
        self.languageRow(model)
        FluidFactRow(label: "Words while you talk", value: model.supportsStreaming ? "Yes" : "No, they appear when you stop")
        if let minimum = DashboardModelRecommendationPolicy.minimumMemoryGB(for: model) {
            FluidFactRow(label: "Good for", value: "\(minimum) GB Macs and up")
        }
        FluidFactRow(label: "Size", value: self.sizeText(model))
        if self.viewModel.installations.canUseModelActions {
            let installed = self.viewModel.isSpeechModelInstalled(model)
            if installed && model.canRemoveDownloadedFiles {
                FluidFactRow(label: "Downloaded files") {
                    if self.viewModel.isSpeechModelUpdateAvailable(model) {
                        Button("Update") { self.viewModel.downloadSpeechModel(model, updateWeights: true) }.fluidAction()
                    }
                    Button("Remove…") { self.removalTarget = model }.fluidAction()
                }
                .disabled(self.viewModel.areSpeechModelActionsBlocked)
            } else if !installed, model.cohereV2Descriptor?.hasPinnedArchive != false {
                FluidFactRow(label: "Keep current model") {
                    Button("Download only") { self.viewModel.downloadSpeechModel(model) }.fluidAction()
                }
                .disabled(self.viewModel.areSpeechModelActionsBlocked)
            }
        }
        if let source = model.externalCoreMLSpec?.sourceURL {
            Link("Model source", destination: source).fluidAction()
        }
    }

    /// The header already shows this Mac's memory, so the reason does not repeat it.
    private var recommendationReason: String {
        guard let id = self.content?.languageID else { return "" }
        return "Recommended because it works with \(VoiceEngineLanguageCatalog.displayName(forLanguageID: id)) and fits your Mac."
    }

    private func sizeText(_ model: SettingsStore.SpeechModel) -> String {
        self.viewModel.speechModelDownloadSize(model)
            .replacingOccurrences(of: "~", with: "")
            .replacingOccurrences(of: "-", with: " ")
    }

    private var downloadStatus: String {
        switch self.viewModel.downloadStep {
        case .starting: "Starting download…"
        case let .downloading(percent): percent.map { "Downloading… \($0)%" } ?? "Downloading…"
        case let .settingUp(percent): percent.map { "Setting up… \($0)%" } ?? "Setting up… This can take a minute."
        case .cancelling: "Cancelling…"
        }
    }

    @ViewBuilder
    private func footer(_ model: SettingsStore.SpeechModel) -> some View {
        let active = model == self.settings.selectedSpeechModel
        let installed = self.viewModel.isSpeechModelInstalled(model)
        let sameLanguage = self.language == VoiceEngineLanguageCatalog.binding(for: model, settings: self.settings)
        if self.viewModel.downloadingModel == model {
            Text(self.downloadStatus)
                .fluidText(.label)
                .foregroundStyle(self.theme.look.secondaryText)
                .fluidMonospacedDigit()
            Spacer(minLength: 0)
            Button("Cancel download", action: self.viewModel.cancelSpeechModelDownload)
                .fluidAction(size: .large)
                .disabled(self.viewModel.isCancellingModelDownload)
        } else if self.viewModel.asr.deletingModelID == model.id {
            Text("Removing files…").fluidText(.label)
        } else if active && self.viewModel.isPreparingSelectedModel {
            Text(self.viewModel.asr.modelPreparationStatusText).fluidText(.label)
            Spacer()
            Button("Cancel preparation", action: self.viewModel.cancelActiveModelPreparation)
                .fluidAction(size: .large)
                .disabled(self.viewModel.asr.isCancellingModelPreparation)
        } else if !self.viewModel.installations.canUseModelActions {
            Text(self.viewModel.installations.isChecking ? "Checking downloads…" : "Couldn’t check downloaded models.").fluidText(.label)
            Spacer()
            if !self.viewModel.installations.isChecking {
                Button("Retry check") { self.viewModel.installations.refresh() }.fluidAction(size: .large)
            }
        } else if model.cohereV2Descriptor?.hasPinnedArchive == false, !installed {
            Text("This model needs to be installed locally.")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.secondaryText)
            Spacer(minLength: 0)
            Button("Done", action: self.close)
                .fluidAction(size: .large)
                .keyboardShortcut(.cancelAction)
        } else if active && installed && sameLanguage && self.viewModel.asr.isAsrReady {
            Spacer(minLength: 0)
            Button("Done", action: self.close)
                .fluidAction(.primary, size: .large)
                .keyboardShortcut(.cancelAction)
        } else {
            if self.viewModel.areSpeechModelActionsBlocked {
                Text("Another model is busy. Try again in a moment.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Cancel", action: self.close)
                .fluidAction(size: .large)
                .keyboardShortcut(.cancelAction)
            Button(installed ? (active && !sameLanguage ? "Apply language" : "Use this model") : "Download and use") {
                if installed {
                    self.viewModel.activateSpeechModel(model, language: self.language)
                    self.close()
                } else {
                    self.viewModel.downloadAndActivateSpeechModel(model, language: self.language)
                }
            }
            .fluidAction(.primary, size: .large)
            .keyboardShortcut(.defaultAction)
            .disabled(self.viewModel.areSpeechModelActionsBlocked)
        }
    }

    @ViewBuilder
    private var customModelsListSection: some View {
        FluidHairline()
            .padding(.top, 8)
            .padding(.bottom, 6)

        HStack(spacing: 6) {
            Text("Custom Models")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.tertiaryText)
            Spacer(minLength: 4)
            Menu {
                Button("Choose GGUF file…") {
                    self.chooseCustomGGUFFile()
                }
                Button("Download from Hugging Face…") {
                    self.isEnteringCustomLink = true
                }
            } label: {
                Label("Add", systemImage: "plus")
            }
            .fluidDropdownStyle(appearance: .text)
            .disabled(self.viewModel.customModels.isBusy)
        }
        .padding(.horizontal, self.theme.metrics.spacing.md)
        .padding(.bottom, 4)

        if self.isEnteringCustomLink {
            VStack(alignment: .leading, spacing: 6) {
                TextField("owner/repo or .gguf URL", text: self.$customLinkText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { self.submitCustomLink() }
                HStack(spacing: 6) {
                    Button("Download") { self.submitCustomLink() }
                        .fluidAction(.primary)
                        .disabled(self.customLinkText.trimmingCharacters(in: .whitespaces).isEmpty || self.viewModel.customModels.isBusy)
                    Button("Cancel") {
                        self.isEnteringCustomLink = false
                        self.customLinkText = ""
                    }
                    .fluidAction()
                }
            }
            .padding(.horizontal, self.theme.metrics.spacing.md)
            .padding(.bottom, 6)
        }

        if case let .failed(error) = self.viewModel.customModels.operation {
            Text(error)
                .fluidText(.label)
                .foregroundStyle(.red)
                .padding(.horizontal, self.theme.metrics.spacing.md)
                .padding(.bottom, 4)
        }

        if self.viewModel.customModels.models.isEmpty {
            Text("No custom GGUF models yet.")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.tertiaryText)
                .padding(.horizontal, self.theme.metrics.spacing.md)
                .padding(.vertical, 6)
        } else {
            ForEach(self.viewModel.customModels.models) { model in
                let isSelected = self.selectedCustomModelID == model.id
                let isInUse = self.viewModel.customModels.isActive(model)
                Button {
                    self.selectedCustomModelID = model.id
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "cpu")
                            .font(.system(size: 13))
                            .foregroundStyle(isSelected ? self.theme.look.text : self.theme.look.secondaryText)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.displayName)
                                .fluidText(.body)
                                .foregroundStyle(self.theme.look.text)
                                .lineLimit(1)
                            Text(model.architecture)
                                .fluidText(.label)
                                .foregroundStyle(self.theme.look.tertiaryText)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if isInUse {
                            Text("In use")
                                .fluidText(.label)
                                .foregroundStyle(self.theme.look.secondaryText)
                        }
                    }
                    .padding(.horizontal, self.theme.metrics.spacing.md)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isSelected ? self.theme.look.text.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
            }
        }
    }

    @ViewBuilder
    private func customDetail(_ model: CustomSpeechModel) -> some View {
        let langs = model.languageCodes.isEmpty
            ? "Auto-detected"
            : model.languageCodes.map { VoiceEngineLanguageCatalog.displayName(forLanguageID: $0) }.joined(separator: ", ")
        let size = ByteCountFormatter.string(fromByteCount: model.byteCount, countStyle: .file)

        ModelPickerDetailHeader(
            title: model.displayName,
            logo: .speech(.customGGUF),
            summary: "Local GGUF speech model run by transcribe.cpp on this Mac."
        )
        FluidFactRow(label: "Languages", value: langs)
        FluidFactRow(label: "Engine", value: model.architecture)
        FluidFactRow(label: "Size", value: size)
        FluidFactRow(label: "Meetings", value: model.providesWordTimings ? "Supported (word timings)" : "Dictation only")
        FluidFactRow(label: "Downloaded files") {
            Button("Remove…") { self.customRemovalTarget = model }.fluidAction()
        }
        .disabled(self.viewModel.areSpeechModelActionsBlocked)
    }

    @ViewBuilder
    private func customFooter(_ model: CustomSpeechModel) -> some View {
        let active = self.viewModel.customModels.isActive(model)
        if active {
            Spacer(minLength: 0)
            Button("Done", action: self.close)
                .fluidAction(.primary, size: .large)
                .keyboardShortcut(.cancelAction)
        } else {
            Spacer(minLength: 0)
            Button("Cancel", action: self.close)
                .fluidAction(size: .large)
                .keyboardShortcut(.cancelAction)
            Button("Use this model") {
                self.viewModel.customModels.use(model.id)
                self.close()
            }
            .fluidAction(.primary, size: .large)
            .keyboardShortcut(.defaultAction)
            .disabled(self.viewModel.areSpeechModelActionsBlocked)
        }
    }

    private func chooseCustomGGUFFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let ggufType = UTType(filenameExtension: "gguf") {
            panel.allowedContentTypes = [ggufType]
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await self.viewModel.customModels.addLocalFile(url)
                if let activeID = self.settings.selectedCustomSpeechModel?.id {
                    self.selectedCustomModelID = activeID
                }
            }
        }
    }

    private func submitCustomLink() {
        let trimmed = self.customLinkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        self.isEnteringCustomLink = false
        self.customLinkText = ""
        Task { @MainActor in
            await self.viewModel.customModels.resolveHuggingFaceInput(trimmed)
        }
    }
}
