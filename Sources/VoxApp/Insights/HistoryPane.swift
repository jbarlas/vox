import SwiftUI
import VoxKit

/// Vox window › History: the feed of what you dictated, with search, a
/// range, a category and an app filter. Read-only apart from per-row actions;
/// export, re-analyze and deletion live in Privacy & data.
struct HistoryPane: View {
    @ObservedObject var model: InsightsModel
    /// Width of the feed column, measured, for the rows' layout.
    @State private var contentWidth: CGFloat = 640
    /// Rows drawn; "Show more" adds a page, up to what the model holds.
    @State private var shown = RecentSessionsCard.shown

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    Text("History").font(VoxTheme.titleFont)
                    Spacer(minLength: 12)
                    SearchPill(prompt: contentWidth < 560 ? "Search" : "Search your dictations", text: $model.searchQuery)
                        .frame(maxWidth: 260)
                        .onChange(of: model.searchQuery) { _ in model.searchChanged() }
                }
                HStack(spacing: 10) {
                    RangePills(model: model)
                    categoryMenu
                    appMenu
                    Spacer(minLength: 8)
                    Text(InsightsFormat.count(model.listedCount, "dictation"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if model.showsHistoryBackupNotice {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VoxTheme.warningText)
                        Text("Vox couldn't read your session history, so it set the file aside and started a new one. Dictation and recordings work as usual. The old file still holds your earlier transcripts: delete it in Privacy & data › Session history.")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Dismiss") { model.dismissHistoryBackupNotice() }
                            .controlSize(.small)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.1)))
                }
                RecentSessionsCard(
                    model: model, width: contentWidth, shown: shown,
                    showsMore: true, onShowMore: { shown += RecentSessionsCard.shown }, showsHeader: false
                )
            }
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { contentWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { contentWidth = $0 }
            })
            .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary, size: .small))
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
    }

    /// "All categories ⌄": narrows the feed to one category of the list.
    private var categoryMenu: some View {
        Menu {
            Button("All categories") { model.categoryFilter = nil }
            Divider()
            ForEach(model.settings.categoryList, id: \.self) { category in
                Button {
                    model.categoryFilter = category
                } label: {
                    if model.categoryFilter == category {
                        Label(category, systemImage: "checkmark")
                    } else {
                        Text(category)
                    }
                }
            }
        } label: {
            Text(model.categoryFilter ?? "All categories")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.system(size: 12))
        .accessibilityLabel("Category filter")
        .accessibilityValue(model.categoryFilter ?? "All categories")
    }

    /// "All apps ⌄": narrows the feed to one app Vox has seen you dictate in.
    private var appMenu: some View {
        Menu {
            Button("All apps") { model.appFilter = nil }
            if !model.knownApps.isEmpty { Divider() }
            ForEach(model.knownApps.sorted { appName($0).localizedCaseInsensitiveCompare(appName($1)) == .orderedAscending }, id: \.self) { app in
                Button {
                    model.appFilter = app.bundleID
                } label: {
                    if let id = app.bundleID, model.appFilter?.caseInsensitiveCompare(id) == .orderedSame {
                        Label(appName(app), systemImage: "checkmark")
                    } else {
                        Text(appName(app))
                    }
                }
            }
        } label: {
            Text(selectedAppName ?? "All apps")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.system(size: 12))
        .accessibilityLabel("App filter")
        .accessibilityValue(selectedAppName ?? "All apps")
    }

    private var selectedAppName: String? {
        guard let id = model.appFilter else { return nil }
        return model.knownApps.first { $0.bundleID?.caseInsensitiveCompare(id) == .orderedSame }.map(appName) ?? id
    }

    private func appName(_ app: AppRef) -> String {
        app.name ?? app.bundleID ?? "Unknown app"
    }
}
