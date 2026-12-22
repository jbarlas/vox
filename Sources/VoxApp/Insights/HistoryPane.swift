import SwiftUI
import VoxKit

/// Vox window › History: the feed of what you dictated, with search, a
/// range and a category filter. Read-only apart from per-row actions;
/// export, re-analyze and deletion live in Privacy & data.
struct HistoryPane: View {
    @ObservedObject var model: InsightsModel
    /// Width of the feed column, measured, for the rows' layout.
    @State private var contentWidth: CGFloat = 640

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
                    if let filter = model.categoryFilter {
                        FilterChip(label: filter) { model.categoryFilter = nil }
                    }
                    Spacer(minLength: 8)
                    Text(InsightsFormat.count(model.recent.count, "dictation"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                RecentSessionsCard(model: model, width: contentWidth, showsHeader: false)
            }
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { contentWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { contentWidth = $0 }
            })
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
    }
}
