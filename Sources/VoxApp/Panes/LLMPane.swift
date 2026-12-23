import AppKit
import ServiceManagement
import SwiftUI
import VoxCore
import VoxKit

struct LLMPane: View {
    @ObservedObject var state: AppState
    @State private var baseURL = ""
    @State private var model = ""
    @State private var apiKeyEnvVar = ""
    @State private var error: String?
    /// What `GET {baseURL}/models` returned for the local endpoint being
    /// edited; only the latest probe's answer is applied.
    @State private var modelList = ModelListState()
    private var installedModels: [String]? { modelList.installed }
    private var modelListError: String? { modelList.error }
    private var isLoadingModels: Bool { modelList.isLoading }

    /// Tag for "none of the presets" — an endpoint the catalog doesn't know.
    private static let customProvider = ""

    var body: some View {
        VoxPane(title: "LLM", subtitle: "The endpoint every LLM mode uses unless it overrides it. A single mode can run somewhere else entirely — see Modes.") {
            SettingsCard("Endpoint") {
                LabeledContent("Provider") {
                    Picker("Provider", selection: providerBinding) {
                        ForEach(LLMProviderCatalog.all) { provider in
                            Text(provider.displayName).tag(provider.id)
                        }
                        Text("Custom endpoint").tag(Self.customProvider)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                LabeledContent("URL") {
                    VoxTextField("URL", text: $baseURL, prompt: "https://…/v1").fieldStyle()
                }
                LabeledContent("Default model") {
                    VoxTextField("Default model", text: $model).fieldStyle()
                }
                LabeledContent("API key variable") {
                    VoxTextField("API key variable", text: $apiKeyEnvVar, prompt: "none").fieldStyle()
                }
                keyStatus
                HStack {
                    if let error {
                        Text(error).font(.caption).foregroundStyle(VoxTheme.warningText)
                    }
                    Spacer()
                    Button("Apply") { apply() }
                        .voxButton(.primary)
                        .disabled(!hasEdits)
                }
            }

            modelsSection
        }
        .onAppear { load() }
        .task(id: state.config.llm) { load() }
        // Runs on appear and whenever the endpoint changes, and is cancelled
        // when the pane goes away — so the probe never polls. The short sleep
        // coalesces keystrokes while a custom URL is being typed.
        .task(id: baseURL) {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await refreshModelList()
        }
    }

    private var provider: LLMProvider? {
        LLMProviderCatalog.provider(id: providerBinding.wrappedValue)
    }

    private var isLocalEndpoint: Bool {
        ModelListClient.shouldQuery(edited())
    }

    /// Live list for a local endpoint, the catalog's examples otherwise, with
    /// the applied model marked in either case.
    @ViewBuilder private var modelsSection: some View {
        let source: ModelListSource = installedModels == nil ? .examples : .installed
        let listed = installedModels ?? provider?.exampleModels ?? []
        let active = state.config.llm.model
        let host = URL(string: baseURL)?.host ?? baseURL
        if provider != nil || isLocalEndpoint {
            SettingsCard(nil) {
                HStack {
                    Text("Models on \(provider?.displayName ?? host)").font(VoxTheme.sectionFont)
                    Spacer()
                    if isLocalEndpoint {
                        if isLoadingModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Refresh") { Task { await refreshModelList() } }
                                .voxLink()
                                .font(.caption)
                        }
                    }
                }
                // Providers share no model ids, so switching provider leaves
                // the old model behind; these fill the field in one click.
                ForEach(ModelListSource.rows(models: listed, active: active), id: \.self) { name in
                    modelRow(name, isActive: name == active, isListed: listed.contains(name))
                }
                if listed.isEmpty && active.isEmpty {
                    Text("No models reported.").font(.caption).foregroundStyle(VoxTheme.secondaryText)
                }
                Text(modelListFooter(source: source, host: host))
                    .font(.caption)
                    .foregroundStyle(source == .examples && isLocalEndpoint ? VoxTheme.warningText : VoxTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func modelRow(_ name: String, isActive: Bool, isListed: Bool) -> some View {
        HStack {
            Button(name) { model = name }
                .voxLink()
                .fontWeight(isActive ? .semibold : .regular)
            if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(VoxTheme.accentText)
                    .accessibilityLabel("Active model")
                Text(isListed ? "active" : "active — not in this list")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
            }
            Spacer()
        }
    }

    private func modelListFooter(source: ModelListSource, host: String) -> String {
        let note = provider?.note.map { $0 + " " } ?? ""
        switch source {
        case .installed:
            return note + "Installed — as reported by \(host) via /models."
        case .examples where isLocalEndpoint:
            let reason = modelListError.map { " (\($0))" } ?? ""
            return note + "Examples only — \(host) didn't report its models\(reason). "
                + "Any model the endpoint serves works."
        case .examples:
            return note + "Examples only — any model the endpoint serves works."
        }
    }

    @MainActor
    private func refreshModelList() async {
        let config = edited()
        // A render never asks a real endpoint for its models.
        guard ModelListClient.shouldQuery(config), !VoxTheme.isRenderProcess else {
            modelList.reset()
            return
        }
        // Refresh runs in an unstructured task that isn't cancelled when the
        // endpoint changes, so results are matched to the request that asked.
        let request = modelList.begin(endpoint: config.modelsURL?.absoluteString ?? config.baseURL)
        do {
            let models = try await ModelListClient(config: config).listModels()
            guard !Task.isCancelled else { return modelList.abandon(request) }
            modelList.finish(request, models: models)
        } catch {
            guard !Task.isCancelled else { return modelList.abandon(request) }
            modelList.finish(request, error: (error as? VoxError)?.message ?? error.localizedDescription)
        }
    }

    /// Whether the key is visible to *this* process, which for an app launched
    /// from Finder is not the same as being exported in a shell.
    @ViewBuilder private var keyStatus: some View {
        let envVar = apiKeyEnvVar.trimmingCharacters(in: .whitespaces)
        if envVar.isEmpty {
            Text("No key is sent. Local endpoints accept that; hosted providers won't.")
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
        } else if ProcessInfo.processInfo.environment[envVar]?.isEmpty == false {
            Text("\(envVar) is set for this app. Vox reads it per request and never stores it.")
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
        } else {
            Text(
                "\(envVar) is not set for this app. Opened from Finder, Vox doesn't inherit "
                    + "your shell — run `launchctl setenv \(envVar) <key>` and relaunch, or "
                    + "start Vox from a shell that exports it."
            )
            .font(.caption)
            .foregroundStyle(VoxTheme.warningText)
        }
    }

    private var hasEdits: Bool {
        edited() != state.config.llm
    }

    private var providerBinding: Binding<String> {
        Binding(
            get: { LLMProviderCatalog.provider(forBaseURL: baseURL)?.id ?? Self.customProvider },
            set: { id in
                guard let provider = LLMProviderCatalog.provider(id: id) else { return }
                baseURL = provider.baseURL
                apiKeyEnvVar = provider.apiKeyEnvVar ?? ""
            }
        )
    }

    private func load() {
        baseURL = state.config.llm.baseURL
        model = state.config.llm.model
        apiKeyEnvVar = state.config.llm.apiKeyEnvVar ?? ""
    }

    private func edited() -> LLMConfig {
        var updated = state.config.llm
        updated.baseURL = baseURL.trimmingCharacters(in: .whitespaces)
        updated.model = model.trimmingCharacters(in: .whitespaces)
        let envVar = apiKeyEnvVar.trimmingCharacters(in: .whitespaces)
        updated.apiKeyEnvVar = envVar.isEmpty ? nil : envVar
        return updated
    }

    private func apply() {
        let edits = edited()
        error = state.save { config in
            // Only the three fields this pane edits go onto the freshly read
            // config: copying the cached `llm` whole would undo a CLI edit
            // made since, such as removing an `on_device_endpoints` entry.
            let updated = config.llm.withEndpointFields(of: edits)
            // Rejects a cleartext remote endpoint here, where it can be
            // corrected, rather than at the first dictation that uses it.
            try updated.validateEndpointSecurity()
            config.llm = updated
        }
    }
}
