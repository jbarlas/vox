import AppKit
import SwiftUI
import VoxKit

/// Meetings › Speaker detection › Download…: what the download is for, its
/// size, and the models' CC BY 4.0 credits (title, creator, source and
/// license links, and that the files are modified). The names in the
/// credits are links for the pointer; Details repeats them as buttons, so
/// Tab (with keyboard navigation on) and VoiceOver reach each one, and holds
/// where the files come from, how they're checked and where they're kept.
struct SpeakerDetectionDownloadSheet: View {
    /// Where the models go (`DiarizationModels.directory`).
    let folder: URL
    let download: () -> Void
    let cancel: () -> Void

    @State private var detailsExpanded: Bool
    @Environment(\.openURL) private var openURL

    /// `showsDetails` opens Details from the start (for renders).
    init(folder: URL, showsDetails: Bool = false, download: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.folder = folder
        self.download = download
        self.cancel = cancel
        _detailsExpanded = State(initialValue: showsDetails)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "person.2.wave.2")
                    .foregroundStyle(VoxTheme.accentText)
                    .accessibilityHidden(true)
                Text("Download speaker detection? (\(DiarizationModels.sizeDescription))")
                    .font(.title3.bold())
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Lets Vox tell who's speaking in a meeting. It runs entirely on this Mac, and no audio leaves it.")
                .fixedSize(horizontal: false, vertical: true)
            Text(Self.credits)
                .font(.callout)
                .foregroundStyle(VoxTheme.secondaryText)
                .tint(VoxTheme.accentText) // contrast-ok: link runs draw in the tint, set to the tested link colour
                .fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Details", isExpanded: $detailsExpanded) {
                details.padding(.top, 6)
            }
            .font(.callout)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Download", action: download)
                    .voxButton(.primary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("""
                From Hugging Face (\(DiarizationModels.repository), revision \
                \(DiarizationModels.revision.prefix(7))). Vox checks every file's SHA-256 before \
                using it and keeps the models in:
                """)
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(Self.shortPath(folder))
                    .foregroundStyle(VoxTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(folder.path)
                    .textSelection(.enabled)
                Button("Show in Finder") { Self.showInFinder(folder) }
                    .voxLink()
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                link("Fluid Inference's Core ML models", DiarizationModels.repositoryURL)
                link("pyannote speaker-diarization-community-1", DiarizationModels.upstreamURL)
                link("CC BY 4.0 license", DiarizationModels.licenseURL)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func link(_ title: String, _ url: URL) -> some View {
        Button {
            openURL(url)
        } label: {
            Label(title, systemImage: "arrow.up.right.square")
        }
        .voxLink()
        .help(url.absoluteString)
        .accessibilityAddTraits(.isLink)
        .accessibilityHint(url.host ?? "")
    }

    /// The folder with the home folder as `~` and everything below Vox's
    /// support folder elided: "~/Library/Application Support/Vox/…". The
    /// full path is the tooltip; Show in Finder opens it.
    static func shortPath(_ folder: URL) -> String {
        let parts = (folder.path as NSString).abbreviatingWithTildeInPath.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 5 else { return parts.joined(separator: "/") }
        return (parts.prefix(4) + ["…"]).joined(separator: "/")
    }

    /// Selects the folder in Finder, or its nearest existing parent before
    /// the download has made it.
    static func showInFinder(_ folder: URL) {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// The credits line, with the work, its converter and the license as
    /// links (opened by SwiftUI's `openURL`: the default browser).
    static var credits: AttributedString {
        func linked(_ text: String, _ url: URL) -> AttributedString {
            var run = AttributedString(text)
            run.link = url
            run.underlineStyle = .single
            return run
        }
        var text = AttributedString("Models: ")
        text += linked("pyannote speaker-diarization-community-1", DiarizationModels.upstreamURL)
        text += AttributedString(" (WeSpeaker embeddings, BUT Speech@FIT PLDA), converted to Core ML by ")
        text += linked("Fluid Inference", DiarizationModels.repositoryURL)
        text += AttributedString(". Licensed ")
        text += linked("CC BY 4.0", DiarizationModels.licenseURL)
        text += AttributedString("; modified (Core ML conversion).")
        return text
    }
}
