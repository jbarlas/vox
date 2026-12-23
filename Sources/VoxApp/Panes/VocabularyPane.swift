import AppKit
import ServiceManagement
import SwiftUI
import VoxCore
import VoxKit

struct VocabularyPane: View {
    @State private var seeded: CorpusVocabulary?
    @ObservedObject var state: AppState
    @State private var text: String = ""

    var body: some View {
        VoxPane(
            title: "Vocabulary",
            subtitle: "Names and terms Vox should spell your way. They steer the transcription itself rather than replacing text afterwards.",
            trailing: {
                Button("Save") { save() }
                    .voxButton(.primary)
                    .disabled(text == state.config.vocabulary.joined(separator: "\n"))
            }
        ) {
            SettingsCard("Your terms") {
                Text("One term per line.").font(.caption).foregroundStyle(VoxTheme.secondaryText)
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 150, maxHeight: 220)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                Text(promptPreview).font(.caption).foregroundStyle(VoxTheme.secondaryText).lineLimit(2)
            }
            SettingsCard("Seeded from your notes") {
                CorpusVocabularySection(corpus: $seeded)
            }
            SettingsCard("LLM modes") {
                llmDisclosure
            }
        }
        .onAppear {
            text = state.config.vocabulary.joined(separator: "\n")
            seeded = CorpusVocabularyStore().loadForInference()
        }
    }

    /// Seeded terms are part of what whisper.cpp receives, so the preview
    /// includes them rather than showing user terms alone.
    private var promptPreview: String {
        let entries = VocabularyEntry.merge(user: text.split(separator: "\n").map(String.init), corpus: seeded)
        return VocabInjector.initialPrompt(entries: entries) ?? "No prompt will be sent."
    }

    private func save() {
        let normalized = VocabInjector.normalize(text.split(separator: "\n").map(String.init))
        state.save { $0.vocabulary = normalized }
        text = state.config.vocabulary.joined(separator: "\n")
    }
}

/// Everything here mirrors `vox vocab sources`/`seed`/`refresh`: the app
/// calls the same `CorpusVocabularyStore` methods the CLI does, so either
/// one can add/remove a folder and the other sees it next time it loads.
/// `VoxPaths()` resolves the same $VOX_HOME/default location both use.
extension VocabularyPane {
    /// LLM modes whose endpoint isn't on this Mac, by host.
    private var remoteHosts: [String] {
        let config = state.config
        let hosts = config.modes.filter { $0.kind == .llm }
            .map { config.llm.effective(for: $0) }
            .filter { !$0.isLoopbackEndpoint }
            .compactMap { URL(string: $0.baseURL)?.host }
        return Array(Set(hosts)).sorted()
    }

    /// Where the terms go: seeded terms come from private notes, so they're
    /// sent only to a localhost endpoint unless the user opts in. A localhost
    /// proxy can still forward them, so never promise they stay on the Mac.
    @ViewBuilder var llmDisclosure: some View {
        let hosts = remoteHosts
        if hosts.isEmpty {
            Label(
                "LLM modes get only the few terms a dictation sounds like, sent to your LLM endpoint on this Mac (localhost). If that endpoint forwards to a cloud model, they go there too.",
                systemImage: "lock.fill"
            )
            .font(.caption)
            .foregroundStyle(VoxTheme.secondaryText)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    "LLM modes use \(hosts.joined(separator: ", ")), which isn't on this Mac. Hand-added terms a dictation sounds like are sent with it. Seeded terms are sent only to an endpoint on this Mac (localhost).",
                    systemImage: "network"
                )
                .font(.caption)
                .foregroundStyle(VoxTheme.warningText)
                .fixedSize(horizontal: false, vertical: true)
                Toggle(isOn: Binding(
                    get: { state.config.sendsSeededVocabToRemoteLLM },
                    set: { on in state.save { $0.sendSeededVocabToRemoteLlm = on ? true : nil } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Also send seeded terms to that endpoint")
                        Text("They come from your notes: names, projects and other private words.")
                            .font(.caption)
                            .foregroundStyle(VoxTheme.secondaryText)
                    }
                }
            }
        }
    }
}

private struct CorpusVocabularySection: View {
    @Binding var corpus: CorpusVocabulary?
    @State private var isSyncing = false
    @State private var error: String?

    private let store = CorpusVocabularyStore()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Folders of notes whose project names and jargon Vox should know.")
                    .font(.caption)
                    .foregroundStyle(VoxTheme.secondaryText)
                Spacer()
                if isSyncing {
                    ProgressView().controlSize(.small)
                } else {
                    if corpus?.sources.isEmpty == false {
                        Button("Sync Now") { sync() }.voxButton(size: .small)
                    }
                    Button("Add Folder…") { addFolder() }.voxButton(size: .small)
                }
            }

            if let corpus, !corpus.sources.isEmpty {
                DisclosureGroup {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(corpus.sources, id: \.path) { source in
                                HStack {
                                    Text(source.path)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help("\(source.path)\nAdded \(source.addedAt.formatted(date: .abbreviated, time: .shortened))")
                                    if corpus.missingSources.contains(source.path) {
                                        Image(systemName: "exclamationmark.triangle")
                                            .foregroundStyle(VoxTheme.warningText)
                                            .help("Not found at last sync; skipped")
                                            .accessibilityLabel("Missing source")
                                    }
                                    Spacer()
                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: source.path)])
                                    } label: {
                                        Image(systemName: "folder")
                                    }
                                    .buttonStyle(VoxIconButtonStyle())
                                    .help("Show in Finder")
                                    .accessibilityLabel("Show in Finder")
                                    Button {
                                        removeSource(source.path)
                                    } label: {
                                        Image(systemName: "minus.circle")
                                    }
                                    .buttonStyle(VoxIconButtonStyle())
                                    .accessibilityLabel("Stop tracking folder")
                                    .help("Stop tracking this folder")
                                    .disabled(isSyncing)
                                }
                                .padding(.vertical, 2)
                                Divider()
                            }
                        }
                    }
                    .frame(maxHeight: 112)

                    Text(
                        "\(corpus.activeTerms.count) terms from \(corpus.filesScanned) files, last synced "
                            + corpus.generatedAt.formatted(date: .abbreviated, time: .shortened)
                    )
                    .font(.caption2)
                    .foregroundStyle(VoxTheme.secondaryText)

                    if corpus.activeTerms.isEmpty {
                        Text("No distinctive terms found in these folders yet.")
                            .font(.caption)
                            .foregroundStyle(VoxTheme.secondaryText)
                    } else {
                        List(corpus.activeTerms, id: \.term) { term in
                            HStack {
                                Text(term.term)
                                Spacer()
                                Text(String(format: "%.1f", term.score))
                                    .font(.caption)
                                    .foregroundStyle(VoxTheme.secondaryText)
                            }
                        }
                        .frame(minHeight: 60, maxHeight: 100)
                    }
                } label: {
                    HStack {
                        Text("\(corpus.sources.count) \(corpus.sources.count == 1 ? "folder" : "folders") · \(corpus.activeTerms.count) terms")
                        if !corpus.missingSources.isEmpty {
                            Label("\(corpus.missingSources.count) missing", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(VoxTheme.warningText)
                                .help("Expand to see which folders were missing at the last sync.")
                        }
                    }
                    .font(.caption)
                }
            } else {
                Text(
                    "No folders tracked yet. Add one of your notes folders to bias Vox's transcription "
                        + "and LLM modes toward its project names and jargon."
                )
                .font(.caption)
                .foregroundStyle(VoxTheme.secondaryText)
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(VoxTheme.warningText)
            }
        }
        .onAppear { corpus = try? store.load() }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        guard !paths.isEmpty else { return }
        run { try store.addSources(paths) }
    }

    private func removeSource(_ path: String) {
        run { try store.removeSources([path]) }
    }

    /// Reads sources and exclusions from disk rather than this view's copy,
    /// which goes stale if the CLI changes them while Settings is open.
    private func sync() {
        run { try store.resync() }
    }

    /// Extraction reads and tokenizes files on disk, so it runs detached from
    /// the main actor; only the resulting state update hops back to it.
    private func run(_ operation: @escaping () throws -> CorpusVocabulary?) {
        error = nil
        isSyncing = true
        Task.detached {
            do {
                let result = try operation()
                await MainActor.run {
                    corpus = result
                    isSyncing = false
                }
            } catch {
                let message = (error as? VoxError)?.message ?? error.localizedDescription
                await MainActor.run {
                    self.error = message
                    isSyncing = false
                }
            }
        }
    }
}
