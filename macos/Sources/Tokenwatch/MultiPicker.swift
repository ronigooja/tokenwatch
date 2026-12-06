import SwiftUI

struct MultiPicker: View {
    struct Candidate: Identifiable {
        let id: String
        let label: String
        let chip: String
    }

    let title: String
    let candidates: [Candidate]
    @Binding var values: [String]
    @State private var text = ""
    @State private var suggesting = false
    @FocusState private var focused: Bool

    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matches: [Candidate] {
        guard !query.isEmpty else { return [] }
        return Array(candidates.filter {
            !values.contains($0.id) && ($0.id.localizedCaseInsensitiveContains(query) || $0.label.localizedCaseInsensitiveContains(query))
        }.prefix(8))
    }

    private func add(_ value: String) {
        guard !value.isEmpty else { return }
        if !values.contains(value) { values.append(value) }
        text = ""
        suggesting = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(values, id: \.self) { value in
                HStack(spacing: 4) {
                    Text(candidates.first(where: { $0.id == value })?.chip ?? value)
                        .help(value)
                    Button { values.removeAll { $0 == value } } label: {
                        Image(systemName: "xmark.circle.fill")
                    }.buttonStyle(.plain).help("Remove \(value)")
                }.padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
            TextField(title, text: $text)
                .focused($focused)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity, minHeight: Metrics.rowHeight)
                .onSubmit {
                    let exact = candidates.first { $0.id.caseInsensitiveCompare(query) == .orderedSame }
                    add(exact?.id ?? query)
                }
                .onChange(of: text) { _, _ in suggesting = focused && !query.isEmpty }
                .onChange(of: focused) { _, value in suggesting = value && !query.isEmpty }
                .popover(isPresented: $suggesting, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { candidate in
                            Button(candidate.label) { add(candidate.id) }
                                .buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !query.isEmpty && !candidates.contains(where: { $0.id.caseInsensitiveCompare(query) == .orderedSame }) {
                            Button("Add \"\(query)\"") { add(query) }
                                .buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding(.vertical, 4).frame(minWidth: 260)
                }
        }
    }
}
