import SwiftUI
import TokenwatchCore

@MainActor
struct CoinPicker: View {
    let coins: [Coin]
    @Binding var selection: String
    @State private var text = ""
    @State private var suggesting = false
    @FocusState private var focused: Bool

    private func label(_ coin: Coin) -> String { "\(coin.symbol) · \(coin.id)" }

    private func resolve(_ value: String) -> String {
        let query = value.trimmingCharacters(in: .whitespaces)
        if let coin = coins.first(where: { $0.id == query || label($0) == query }) { return coin.id }
        let bySymbol = coins.filter { $0.symbol.caseInsensitiveCompare(query) == .orderedSame }
        return bySymbol.count == 1 ? bySymbol[0].id : ""
    }

    private var matches: [Coin] {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        return Array(coins.filter {
            $0.symbol.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }.prefix(8))
    }

    var body: some View {
        TextField("Coin symbol or ID", text: $text)
            .focused($focused)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 220, maxWidth: .infinity)
            .onChange(of: text) { _, value in
                selection = resolve(value)
                suggesting = focused && !value.isEmpty && selection.isEmpty
            }
            .onChange(of: selection) { _, value in
                if value.isEmpty, !resolve(text).isEmpty { text = "" }
            }
            .onChange(of: focused) { _, isFocused in suggesting = isFocused && !text.isEmpty && selection.isEmpty }
            .popover(isPresented: $suggesting, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(matches) { coin in
                        Button(label(coin)) { text = label(coin); suggesting = false }
                            .buttonStyle(.plain).padding(.horizontal, 10).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if matches.isEmpty { Text("No matching coin").foregroundStyle(.secondary).padding(8) }
                }.padding(.vertical, 4).frame(minWidth: 260)
            }
    }
}

@MainActor
struct AccountPicker: View {
    let accounts: [Account]
    @Binding var selection: String
    var anyAccountLabel: String? = nil

    var body: some View {
        Picker("Account", selection: $selection) {
            Text(anyAccountLabel ?? "Choose…").tag("")
            if !selection.isEmpty, !accounts.contains(where: { $0.id == selection }) { Text(selection).tag(selection) }
            ForEach(accounts) { account in Text("\(account.id) · \(account.status.rawValue)").tag(account.id) }
        }
    }
}

@MainActor
struct SubscriptionsView: View {
    let client: APIClient
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds
    @State private var subscriptions: [TokenwatchCore.Subscription] = []
    @State private var coins: [Coin] = []
    @State private var jobs: [Job] = []
    @State private var coin = ""
    @State private var selection: String?
    @State private var gap: Event?
    @State private var checkedGap = false
    @State private var confirming = false
    @State private var action = ActionState()

    private var selected: TokenwatchCore.Subscription? { subscriptions.first(where: { $0.id == selection }) }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            ToolbarRow(leading: {
                CoinPicker(coins: coins.filter { coin in !subscriptions.contains(where: { $0.coinId == coin.id }) }, selection: $coin)
                Button("Add Subscription") {
                    let id = coin
                    action.run {
                        subscriptions.append(try await client.saveSubscription(id, enabled: true))
                        coin = ""
                        selection = id
                    }
                }.disabled(coin.isEmpty)
            }, trailing: {
                RefreshButton(action: action) { action.run { try await load() } }
            }).disabled(action.busy)
            ActionNotice(action: action, showsProgress: false)
            Table(subscriptions, selection: $selection) {
                TableColumn("Coin") { (row: TokenwatchCore.Subscription) in Text(coinLabel(row.coinId, coins)).help(row.coinId) }
                TableColumn("Subscription") { (row: TokenwatchCore.Subscription) in Text(row.enabled ? "Enabled" : "Disabled") }
                TableColumn("Next Run") { (row: TokenwatchCore.Subscription) in Text(nextRun(row.coinId)) }
                TableColumn("Wait") { (row: TokenwatchCore.Subscription) in Text(waiting(row.coinId)).lineLimit(1) }
            }
            .rowHover()
            if let selected {
                ToolbarRow(leading: { EmptyView() }, trailing: {
                    Button(selected.enabled ? "Disable" : "Enable") {
                        action.run {
                            let updated = try await client.saveSubscription(selected.id, enabled: !selected.enabled)
                            subscriptions = subscriptions.map { $0.id == updated.id ? updated : $0 }
                        }
                    }
                    Button("Remove…", role: .destructive) { confirming = true }
                    Button("Check Latest Gap Alert") { action.run { try await loadGap(selected.id) } }
                }).disabled(action.busy)
                if checkedGap {
                    if let gap {
                        Text("Latest recorded gap alert: \(gap.createdAt.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset)))")
                            .foregroundStyle(.orange)
                    } else {
                        Text("No gap alert found in retained events.").foregroundStyle(.secondary)
                    }
                }
            }
            Text("Each subscription runs its own transfers job automatically, on any eligible account, at an adaptive rate.")
                .font(.caption).foregroundStyle(.secondary)
        }.pageLayout()
            .navigationTitle("Subscriptions")
            .task { await action.load { try await load() } }
            .onChange(of: selection) { _, _ in gap = nil; checkedGap = false }
            .confirmationDialog("Remove this subscription?", isPresented: $confirming) {
                Button("Remove", role: .destructive) {
                    guard let selected else { return }
                    action.run {
                        try await client.deleteSubscription(selected.id)
                        subscriptions.removeAll { $0.id == selected.id }
                        selection = nil
                    }
                }
            }
    }

    private func load() async throws {
        async let subList = client.subscriptions()
        async let coinList = client.coins()
        async let jobList = client.jobs()
        (subscriptions, coins, jobs) = try await (subList, coinList, jobList)
    }

    private func job(_ id: String) -> Job? { jobs.first { $0.kind == .transfers && $0.coinId == id } }

    private func nextRun(_ id: String) -> String {
        guard let job = job(id), job.enabled, job.nextRun > 0 else { return "—" }
        return Date(timeIntervalSince1970: job.nextRun).formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset))
    }

    private func waiting(_ id: String) -> String { job(id)?.waitReason ?? "—" }

    private func loadGap(_ id: String) async throws {
        var filter = EventFilter()
        filter.coinId = id
        filter.kind = "transfer_gap"
        filter.page = Page(limit: 1)
        let event = try await client.events(filter).first
        guard selection == id else { return }
        gap = event
        checkedGap = true
    }
}

@MainActor
struct JobsView: View {
    private struct Edit: Identifiable { let id = UUID(); let job: Job? }

    let client: APIClient
    @AppStorage(DisplayTimeZone.storageKey) private var displayOffset = DisplayTimeZone.defaultOffsetSeconds
    @State private var jobs: [Job] = []
    @State private var accounts: [Account] = []
    @State private var coins: [Coin] = []
    @State private var exclusions: [Exclusion] = []
    @State private var selectedJob: Int?
    @State private var selectedExclusion: String?
    @State private var excludeCoin = ""
    @State private var reason = ""
    @State private var edit: Edit?
    @State private var confirmingJob = false
    @State private var confirmingExclusion = false
    @State private var action = ActionState()

    private var selected: Job? { jobs.first { $0.id == selectedJob } }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.gap) {
            ToolbarRow(leading: {
                Button("New Job…") { edit = Edit(job: nil) }
                Button("Edit…") { if let selected { edit = Edit(job: selected) } }.disabled(selected == nil)
                Button("Delete…", role: .destructive) { confirmingJob = true }.disabled(selected == nil)
            }, trailing: {
                RefreshButton(action: action) { action.run { try await load() } }
            }).disabled(action.busy)
            ActionNotice(action: action, showsProgress: false)
            VSplitView {
                jobsTable.frame(minHeight: 145)
                exclusionPanel.frame(minHeight: 155)
            }
        }.pageLayout()
            .navigationTitle("Jobs")
            .task { await action.load { try await load() } }
            .sheet(item: $edit) { record in
                JobForm(client: client, job: record.job, accounts: accounts, coins: coins) { job in
                    jobs = (jobs.filter { $0.id != job.id } + [job]).sorted { $0.id < $1.id }
                    selectedJob = job.id
                    edit = nil
                }
            }
            .confirmationDialog("Delete the selected job?", isPresented: $confirmingJob) {
                Button("Delete Job", role: .destructive) {
                    guard let job = selected else { return }
                    action.run {
                        try await client.deleteJob(job.id)
                        jobs.removeAll { $0.id == job.id }
                        selectedJob = nil
                    }
                }
            }
    }

    private var jobsTable: some View {
        Table(jobs, selection: $selectedJob) {
            TableColumn("Job") { (job: Job) in Text(job.kind.rawValue) }
            TableColumn("Account") { (job: Job) in Text(job.accountId ?? "Any account") }
            TableColumn("Coin") { (job: Job) in Text(job.coinId.map { coinLabel($0, coins) } ?? "—") }
            TableColumn("Frequency (s)") { (job: Job) in Text(number(job.intervalSeconds)) }
            TableColumn("Minimum USD") { (job: Job) in Text(usd(job.kind == .snapshots ? job.options.balanceMin : nil)) }
            TableColumn("Enabled") { (job: Job) in Text(job.enabled ? "Yes" : "No") }
            TableColumn("Next Run") { (job: Job) in
                Text(job.nextRun > 0
                     ? Date(timeIntervalSince1970: job.nextRun).formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: displayOffset))
                     : "—")
            }
            TableColumn("Wait") { (job: Job) in Text(job.waitReason ?? "—").lineLimit(1).help(job.waitReason ?? "") }
            TableColumn("Last Error") { (job: Job) in Text(job.lastError ?? "").lineLimit(1).help(job.lastError ?? "") }
        }
        .rowHover()
    }

    private var exclusionPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Global Coin Exclusions").font(.headline)
            Text("Coins listed here are skipped by every collector: snapshots and transfers.")
                .font(.caption).foregroundStyle(.secondary)
            ToolbarRow(leading: {
                CoinPicker(coins: coins, selection: $excludeCoin)
                TextField("Reason", text: $reason)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: .infinity)
            }, trailing: {
                Button("Remove…", role: .destructive) { confirmingExclusion = true }.disabled(selectedExclusion == nil)
                Button("Save Exclusion") {
                    guard let reason = reason.nonblank else { return }
                    let id = excludeCoin
                    action.run {
                        let saved = try await client.saveExclusion(id, reason: reason)
                        exclusions = (exclusions.filter { $0.id != id } + [saved]).sorted { $0.id < $1.id }
                        selectedExclusion = id
                    }
                }.disabled(excludeCoin.isEmpty || reason.nonblank == nil)
            }).disabled(action.busy)
            Table(exclusions, selection: $selectedExclusion) {
                TableColumn("Coin") { (row: Exclusion) in Text(coinLabel(row.coinId, coins)).help(row.coinId) }
                TableColumn("Reason", value: \.reason)
            }
            .rowHover()
        }.padding(Metrics.gap)
            .confirmationDialog("Remove the selected global exclusion?", isPresented: $confirmingExclusion) {
                Button("Remove Exclusion", role: .destructive) {
                    guard let id = selectedExclusion else { return }
                    action.run { try await client.deleteExclusion(id); exclusions.removeAll { $0.id == id }; selectedExclusion = nil }
                }
            }
    }

    private func load() async throws {
        async let jobList = client.jobs()
        async let accountList = client.accounts()
        async let coinList = client.coins()
        async let exclusionList = client.exclusions()
        (jobs, accounts, coins, exclusions) = try await (jobList, accountList, coinList, exclusionList)
    }
}

@MainActor
private struct JobForm: View {
    let client: APIClient
    let job: Job?
    let accounts: [Account]
    let coins: [Coin]
    let onSave: (Job) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var kind: JobKind = .coinCatalog
    @State private var account = ""
    @State private var frequency = ""
    @State private var minimum = ""
    @State private var enabled = false
    @State private var action = ActionState()

    private var isSnapshotJob: Bool { job?.kind == .snapshots }
    private var isTransferJob: Bool { job?.kind == .transfers }

    var body: some View {
        Form {
            if isSnapshotJob {
                LabeledContent("Job type", value: JobKind.snapshots.rawValue)
                LabeledContent("Account", value: "Any account")
                TextField("Minimum USD", text: $minimum)
                Text("Snapshots are collected automatically. Set how long each cycle lasts.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if job?.kind == .prices {
                LabeledContent("Job type", value: JobKind.prices.rawValue)
            } else if isTransferJob {
                LabeledContent("Job type", value: JobKind.transfers.rawValue)
                LabeledContent("Coin", value: job?.coinId.map { coinLabel($0, coins) } ?? "—")
                AccountPicker(accounts: accounts, selection: $account, anyAccountLabel: "Any account")
            } else {
                Picker("Job type", selection: $kind) {
                    ForEach(JobKind.editable, id: \.self) { item in Text(item.rawValue).tag(item) }
                }
                AccountPicker(accounts: accounts, selection: $account, anyAccountLabel: "Any account")
            }
            TextField(isSnapshotJob ? "Cycle (seconds)" : "Frequency (seconds)", text: $frequency)
            Toggle("Enabled", isOn: $enabled)
            ActionNotice(action: action)
            ToolbarRow(leading: { EmptyView() }, trailing: {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Job") { action.run { try await save() } }.keyboardShortcut(.defaultAction)
            })
        }.formStyle(.grouped).frame(width: 420).disabled(action.busy).interactiveDismissDisabled(action.busy)
            .onAppear {
                guard let job else { return }
                kind = job.kind; account = job.accountId ?? ""
                frequency = String(job.intervalSeconds); minimum = job.options.balanceMin.map { String($0) } ?? ""
                enabled = job.enabled
            }
    }

    private func save() async throws {
        if isSnapshotJob {
            guard let cycle = try frequency.nonnegative("Cycle"), cycle > 0 else {
                throw InputError("Enter a cycle greater than zero.")
            }
            guard let balanceMin = try minimum.nonnegative("Minimum USD") else {
                throw InputError("Enter the snapshots job's minimum USD.")
            }
            onSave(try await client.saveJob(.snapshotCycle(seconds: cycle, minimum: balanceMin, enabled: enabled), id: job?.id))
            return
        }
        guard let interval = try frequency.nonnegative("Frequency"), interval > 0 else {
            throw InputError("Enter a frequency greater than zero.")
        }
        let coinId = isTransferJob ? job?.coinId : nil
        if isTransferJob, coinId == nil { throw InputError("This transfers job has no coin.") }
        let body = JobInput(kind: isTransferJob ? .transfers : kind, accountId: job?.kind == .prices ? nil : account.nonblank,
                            coinId: coinId, options: JobOptions(balanceMin: nil),
                            intervalSeconds: interval, enabled: enabled)
        onSave(try await client.saveJob(body, id: job?.id))
    }
}
