import SwiftUI
import TokenwatchCore

@MainActor
struct RulesView: View {
    private struct Edit: Identifiable { let id = UUID(); let rule: Rule? }

    let client: APIClient
    @State private var rules: [Rule] = []
    @State private var selection: Int?
    @State private var edit: Edit?
    @State private var confirming = false
    @State private var action = ActionState()

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            ToolbarRow(leading: {
                Button("New Rule…") { edit = Edit(rule: nil) }
                Button("Edit…") {
                    if let rule = rules.first(where: { $0.id == selection }) { edit = Edit(rule: rule) }
                }.disabled(selection == nil)
                Button("Delete…", role: .destructive) { confirming = true }.disabled(selection == nil)
            }, trailing: {
                RefreshButton(action: action) { action.run { rules = try await client.rules() } }
            }).disabled(action.busy)
            ActionNotice(action: action, showsProgress: false)
            Table(rules, selection: $selection) {
                TableColumn("Name", value: \.name)
                TableColumn("Source") { (rule: Rule) in Text(rule.source.rawValue) }
                TableColumn("Level") { (rule: Rule) in Text(rule.level.rawValue) }
                TableColumn("Enabled") { (rule: Rule) in Text(rule.enabled ? "Yes" : "No") }
                TableColumn("Push") { (rule: Rule) in Text(rule.push ? "Yes" : "No") }
                TableColumn("Cooldown (s)") { (rule: Rule) in Text(number(rule.cooldownSeconds)) }
            }
            .rowHover()
        }.pageLayout()
            .navigationTitle("Rules")
            .task { await action.load { rules = try await client.rules() } }
            .sheet(item: $edit) { record in
                RuleForm(client: client, rule: record.rule, preset: nil) { rule in
                    rules = (rules.filter { $0.id != rule.id } + [rule]).sorted { $0.id < $1.id }
                    selection = rule.id
                    edit = nil
                }
            }
            .confirmationDialog("Delete the selected rule?", isPresented: $confirming) {
                Button("Delete Rule", role: .destructive) {
                    guard let id = selection else { return }
                    action.run { try await client.deleteRule(id); rules.removeAll { $0.id == id }; selection = nil }
                }
            }
    }
}

/// Opens the rule editor prefilled for a new rule. Identity is per request, so each menu action presents a fresh sheet.
struct RulePresetRequest: Identifiable {
    let id = UUID()
    let preset: RulePreset
}

@MainActor
struct RuleForm: View {
    let client: APIClient
    let rule: Rule?
    let preset: RulePreset?
    let onSave: (Rule) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var enabled = false
    @State private var source: RuleSource?
    @State private var coinsInclude: [String] = []
    @State private var coinsExclude: [String] = []
    @State private var entitiesInclude: [String] = []
    @State private var entitiesExclude: [String] = []
    @State private var coins: [Coin] = []
    @State private var entities: [EntityRef] = []
    @State private var direction: RuleDirection?
    @State private var minUSD = ""
    @State private var minUnits = ""
    @State private var minBalanceChange = ""
    @State private var level: Level?
    @State private var push = false
    @State private var cooldown = ""
    @State private var merge = ""
    @State private var action = ActionState()
    @FocusState private var nameFocused: Bool

    var body: some View {
        Form {
            Section("Rule") {
                TextField("Name", text: $name).focused($nameFocused)
                Toggle("Enabled", isOn: $enabled)
                Picker("Source", selection: $source) {
                    Text("Choose…").tag(nil as RuleSource?)
                    ForEach(RuleSource.allCases, id: \.self) { item in Text(item.rawValue).tag(Optional(item)) }
                }
            }
            Section("Conditions") {
                MultiPicker(title: "Include coin IDs", candidates: coinCandidates, values: $coinsInclude)
                MultiPicker(title: "Exclude coin IDs", candidates: coinCandidates, values: $coinsExclude)
                MultiPicker(title: "Include entity IDs", candidates: entityCandidates, values: $entitiesInclude)
                MultiPicker(title: "Exclude entity IDs", candidates: entityCandidates, values: $entitiesExclude)
                if source != .balanceDiff { TextField("Minimum USD", text: $minUSD) }
                if let source {
                    Picker("Direction", selection: $direction) {
                        Text("Any").tag(nil as RuleDirection?)
                        ForEach(RuleDirection.allCases.filter { $0.isBalance == (source == .balanceDiff) }, id: \.self) { item in
                            Text(item.rawValue).tag(Optional(item))
                        }
                    }
                }
                if source == .balanceDiff {
                    TextField("Minimum units", text: $minUnits)
                    TextField("Minimum balance change (%)", text: $minBalanceChange)
                }
            }
            Section("Actions") {
                Picker("Level", selection: $level) {
                    Text("Choose…").tag(nil as Level?)
                    ForEach(Level.allCases, id: \.self) { item in Text(item.rawValue).tag(Optional(item)) }
                }
                Toggle("Push over WebSocket", isOn: $push)
                TextField("Cooldown (seconds)", text: $cooldown)
                TextField("Merge window (seconds)", text: $merge)
            }
            ActionNotice(action: action)
            ToolbarRow(leading: { EmptyView() }, trailing: {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Rule") { action.run { try await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.nonblank == nil || source == nil || level == nil)
            })
        }.formStyle(.grouped).frame(width: 490, height: 635)
            .disabled(action.busy).interactiveDismissDisabled(action.busy)
            .defaultFocus($nameFocused, true)
            .onChange(of: source) { _, newSource in
                if let direction, direction.isBalance != (newSource == .balanceDiff) { self.direction = nil }
            }
            .onAppear { populate() }
            .task {
                async let loadedCoins = try? client.coins()
                async let loadedEntities = try? client.entities(limit: 5000)
                coins = await loadedCoins ?? []
                entities = await loadedEntities ?? []
            }
    }

    private var coinCandidates: [MultiPicker.Candidate] {
        coins.map { .init(id: $0.id, label: "\($0.symbol) · \($0.id)", chip: $0.symbol) }
    }

    private var entityCandidates: [MultiPicker.Candidate] {
        entities.map { entity in
            .init(id: entity.id, label: entity.name.map { "\($0) · \(entity.id)" } ?? entity.id, chip: entity.name ?? entity.id)
        }
    }

    private func populate() {
        if let preset {
            name = preset.name; enabled = true; source = preset.source
            coinsInclude = preset.coinIds; entitiesInclude = preset.entityIds
            return
        }
        guard let rule else { return }
        name = rule.name; enabled = rule.enabled; source = rule.source; level = rule.level; push = rule.push
        let fields = rule.conditions
        coinsInclude = fields.coinsInclude ?? []
        coinsExclude = fields.coinsExclude ?? []
        entitiesInclude = fields.entitiesInclude ?? []
        entitiesExclude = fields.entitiesExclude ?? []
        direction = fields.direction
        minUSD = fields.minUsd.map { String($0) } ?? ""
        minUnits = fields.minUnits.map { String($0) } ?? ""
        minBalanceChange = fields.minBalanceChangePct.map { String($0) } ?? ""
        cooldown = rule.cooldownSeconds.map { String($0) } ?? ""
        merge = rule.mergeSeconds.map { String($0) } ?? ""
    }

    private func save() async throws {
        guard let name = name.nonblank, let source, let level else { return }
        let balance = source == .balanceDiff
        let usd = try (balance ? nil : minUSD.nonnegative("Minimum USD"))
        let units = try (balance ? minUnits.nonnegative("Minimum units") : nil)
        let threshold = try (balance ? minBalanceChange.nonnegative("Minimum balance change") : nil)
        let conditions = RuleConditions(coinsInclude: coinsInclude.isEmpty ? nil : coinsInclude, coinsExclude: coinsExclude.isEmpty ? nil : coinsExclude,
                                        entitiesInclude: entitiesInclude.isEmpty ? nil : entitiesInclude, entitiesExclude: entitiesExclude.isEmpty ? nil : entitiesExclude,
                                        direction: direction, minUsd: usd,
                                        minBalanceChangePct: threshold, minUnits: units)
        let input = RuleInput(name: name, enabled: enabled, source: source, conditions: conditions, level: level, push: push,
                              cooldownSeconds: try cooldown.nonnegative("Cooldown"), mergeSeconds: try merge.nonnegative("Merge window"))
        onSave(try await client.saveRule(input, id: rule?.id))
    }
}
