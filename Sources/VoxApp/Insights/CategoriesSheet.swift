import SwiftUI
import VoxKit

/// Edits `insights.categories`: the short list the analysis pass sorts each
/// session into. "Other" is always kept, last, as the fallback. Saving takes
/// effect at once: sessions whose category was removed or renamed fall back
/// to keyword rules over their stored topic and summary until they are
/// re-categorised.
struct CategoriesSheet: View {
    @ObservedObject var model: InsightsModel
    @Binding var isPresented: Bool
    @State private var names: [String] = []
    @State private var newName = ""

    private var editable: [String] { names.filter { $0 != InsightsCategories.other } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Categories").font(.title3.bold())
            Text("The LLM puts each session in one of these, and keeps a specific topic under it. Keep the list short (up to \(InsightsCategories.maxCount)): a small local model sorts more reliably into a few broad groups. \"\(InsightsCategories.other)\" is always last, for anything that fits nowhere.")
                .foregroundStyle(VoxTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            List {
                ForEach(Array(editable.enumerated()), id: \.offset) { index, _ in
                    HStack(spacing: 6) {
                        VoxTextField("Category", text: Binding(
                            get: { index < editable.count ? editable[index] : "" },
                            set: { rename(at: index, to: $0) }
                        ))
                        .voxField()
                        Button { move(index, by: -1) } label: { Image(systemName: "arrow.up") }
                            .disabled(index == 0)
                            .help("Move up")
                            .accessibilityLabel("Move up")
                        Button { move(index, by: 1) } label: { Image(systemName: "arrow.down") }
                            .disabled(index == editable.count - 1)
                            .help("Move down")
                            .accessibilityLabel("Move down")
                        Button { remove(at: index) } label: { Image(systemName: "minus.circle") }
                            .help("Remove")
                            .accessibilityLabel("Remove category")
                    }
                    .buttonStyle(VoxIconButtonStyle())
                }
                HStack {
                    Text(InsightsCategories.other).foregroundStyle(VoxTheme.secondaryText)
                    Spacer()
                    Text("always kept").font(.caption).foregroundStyle(VoxTheme.secondaryText)
                }
            }
            .frame(minHeight: 260)

            HStack {
                VoxTextField("New category", text: $newName)
                    .voxField()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty
                        || editable.count >= InsightsCategories.maxCount - 1)
            }

            HStack {
                Button("Restore defaults") { names = InsightsCategories.defaultList }
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.setCategories(names)
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .voxButton(.primary)
            }
        }
        .buttonStyle(VoxCapsuleButtonStyle(kind: .secondary))
        .tint(VoxTheme.accent)
        .padding(20)
        .frame(width: 440)
        .onAppear { names = model.settings.categoryList }
    }

    private func rename(at index: Int, to name: String) {
        var list = editable
        guard index < list.count else { return }
        list[index] = name
        names = list + [InsightsCategories.other]
    }

    private func move(_ index: Int, by offset: Int) {
        var list = editable
        let target = index + offset
        guard list.indices.contains(index), list.indices.contains(target) else { return }
        list.swapAt(index, target)
        names = list + [InsightsCategories.other]
    }

    private func remove(at index: Int) {
        var list = editable
        guard list.indices.contains(index) else { return }
        list.remove(at: index)
        names = list + [InsightsCategories.other]
    }

    private func add() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        names = InsightsCategories.normalize(editable + [name])
        newName = ""
    }
}
