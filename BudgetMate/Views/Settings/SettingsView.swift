import SwiftData
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var settingsStore: SettingsStore
    @EnvironmentObject private var memberViewModel: MemberViewModel
    @EnvironmentObject private var authStore: AuthSessionStore
    @EnvironmentObject private var cloudSyncStore: CloudSyncStore
    @EnvironmentObject private var appRefreshStore: AppRefreshStore
    @Environment(\.modelContext) private var modelContext
    let budgetScopeId: String
    private let syncScrollRequest: Int
    @Query private var transactions: [Transaction]
    @Query private var settlementRecords: [Settlement]
    @Query private var transactionSplits: [TransactionSplit]

    init(budgetScopeId: String, syncScrollRequest: Int = 0) {
        self.budgetScopeId = budgetScopeId
        self.syncScrollRequest = syncScrollRequest
    }

    @State private var isShowingProfileEditor = false
    @State private var clearFeedbackMessage: String?
    @State private var pendingInvites: [BudgetInvite] = []
    @State private var memberships: [BudgetMembership] = []
    @State private var isLoadingInvites = false
    @State private var currencyHistoryValidatedBudgetScopeId: String?
    @State private var isAdvancedSupportExpanded = false
    @State private var localSyncScrollRequest = 0
    @State private var isShowingSignOutConfirmation = false
    @State private var isShowingResetConfirmation = false

    private var scopedTransactions: [Transaction] {
        transactions.filter { $0.ownerUserId == budgetScopeId }
    }

    private var currencyFinancialHistory: CurrencyFinancialHistorySnapshot {
        CurrencyFinancialHistorySnapshot(
            budgetScopeId: budgetScopeId,
            transactionOwnerScopeIds: transactions.map(\.ownerUserId),
            splitTransactionOwnerScopeIds: transactionSplits.map { $0.transaction?.ownerUserId },
            settlementOwnerScopeIds: settlementRecords.map(\.ownerUserId),
            categoryBudgetKeys: Array(settingsStore.settings.categoryBudgets.keys),
            hasPreviouslyObservedFinancialHistory: settingsStore.hasObservedFinancialHistory
        )
    }

    private var currencyChangeDecision: CurrencyChangeDecision {
        CurrencyChangeGuardrail.decision(
            activeBudgetScopeId: authStore.currentBudgetScopeId,
            presentedBudgetScopeId: budgetScopeId,
            isHistoryValidated:
                currencyHistoryValidatedBudgetScopeId == budgetScopeId &&
                !cloudSyncStore.hasSyncIssue &&
                settingsStore.pendingCloudSyncToken == nil &&
                settingsStore.hasObservedCloudSettingsBaseline,
            isSyncing: cloudSyncStore.isSyncing,
            history: currencyFinancialHistory
        )
    }

    private var recurringExpenses: [Transaction] {
        scopedTransactions
            .filter { transaction in
                guard transaction.type == .expense,
                      transaction.isMonthlyRecurring else {
                    return false
                }

                if let endDate = transaction.recurrenceEndDate {
                    return Calendar.current.startOfDay(for: endDate) >= Calendar.current.startOfDay(for: .now)
                }

                return true
            }
            .sorted { lhs, rhs in
                if lhs.date == rhs.date {
                    return lhs.title < rhs.title
                }
                return lhs.date < rhs.date
            }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 18) {
                    AppTopBar(
                        member: memberViewModel.activeMember,
                        onSyncIssueTap: { localSyncScrollRequest += 1 }
                    )
                        .padding(.horizontal, -16)

                    settingsSection("Currency") {
                        settingsRow("Household Currency") {
                            Menu {
                                ForEach(CurrencyOption.allCases) { option in
                                    Button {
                                        updateCurrencyCode(option.code)
                                    } label: {
                                        if option.code == settingsStore.settings.currencyCode {
                                            Label(option.pickerLabel, systemImage: "checkmark")
                                        } else {
                                            Text(option.pickerLabel)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    settingsValue(settingsStore.settings.currencyCode)
                                    if !currencyChangeDecision.isAllowed {
                                        Image(systemName: "lock.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                }
                            }
                            .disabled(!currencyChangeDecision.isAllowed)
                            .accessibilityIdentifier("settings.householdCurrency")
                            .accessibilityHint(currencyHelperText)
                        }

                        Divider()

                        Text(currencyHelperText)
                            .font(settingsHelperFont)
                            .foregroundStyle(
                                currencyChangeDecision.isAllowed
                                    ? BudgetBeaverPalette.wood
                                    : AppTheme.warningText
                            )
                            .accessibilityIdentifier("settings.currencyGuardrailMessage")
                    }

                    settingsSection("Appearance") {
                        Picker("Mode", selection: appearanceSelection) {
                            ForEach(AppearanceOption.allCases) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .tint(AppTheme.brandForeground)
                    }

                    settingsSection("Account") {
                        settingsRow("Signed in as") {
                            settingsLongValue(
                                authStore.userEmail ?? "Unknown",
                                font: settingsCompactValueFont
                            )
                        }

                        Divider()

                        settingsRow("Profile name") {
                            settingsLongValue(
                                profileDisplayName,
                                font: settingsRowValueFont,
                                color: BudgetBeaverPalette.ink
                            )
                        }

                        Divider()

                        rowButton("Update Profile Name", tint: AppTheme.brandForeground) {
                            isShowingProfileEditor = true
                        }

                        Divider()

                        rowButton("Sign Out", tint: AppTheme.danger) {
                            isShowingSignOutConfirmation = true
                        }
                        .accessibilityIdentifier("settings.signOut")
                        .accessibilityHint("Attempts to sign out of BudgetMate.")
                        .disabled(authStore.isLoading)

                        if let message = authStore.errorMessage {
                            Text("Couldn’t finish signing out: \(message) Tap Sign Out to retry.")
                                .font(settingsHelperFont)
                                .foregroundStyle(AppTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings.signOutError")
                        }
                    }

                    settingsSection("Shared Budget") {
                        if !memberships.isEmpty {
                            settingsRow("Viewing") {
                                if memberships.count > 1 {
                                    Menu {
                                        ForEach(memberships) { membership in
                                            let displayName = membership.displayName(currentUserId: authStore.currentUserScopeId)
                                            Button {
                                                switchActiveBudget(to: membership.budgetId.uuidString)
                                            } label: {
                                                if membership.budgetId.uuidString == authStore.currentBudgetScopeId {
                                                    Label(displayName, systemImage: "checkmark")
                                                } else {
                                                    Text(displayName)
                                                }
                                            }
                                        }
                                    } label: {
                                        settingsValue(activeBudgetDisplayName)
                                    }
                                } else {
                                    settingsStaticValue(activeBudgetDisplayName)
                                }
                            }
                            Divider()
                        }

                        NavigationLink {
                            BudgetMembersView()
                        } label: {
                            HStack(spacing: 14) {
                                MemberAvatarCluster(members: memberViewModel.members, size: 32, maxVisible: 4)
                                Text("\(memberViewModel.members.count) member\(memberViewModel.members.count == 1 ? "" : "s")")
                                    .font(settingsRowValueFont)
                                    .foregroundStyle(BudgetBeaverPalette.ink)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(settingsRowValueFont)
                                    .foregroundStyle(BudgetBeaverPalette.wood)
                            }
                        }
                        .buttonStyle(.plain)

                        if isLoadingInvites {
                            Divider()
                            HStack {
                                Text("Checking invites")
                                    .font(settingsRowLabelFont)
                                    .foregroundStyle(BudgetBeaverPalette.ink)
                                Spacer()
                                ProgressView()
                            }
                        } else if pendingInvites.isEmpty {
                            Divider()
                            Text("No pending invites.")
                                .font(settingsHelperFont)
                                .foregroundStyle(BudgetBeaverPalette.wood)
                        } else if !pendingInvites.isEmpty {
                            Divider()
                            ForEach(pendingInvites) { invite in
                                pendingInviteRow(invite)
                            }
                        }
                    }

                    settingsSection("Sync") {
                        settingsRow("Device data") {
                            Text(memberViewModel.syncMode.displayName)
                                .font(settingsBadgeFont)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(syncBadgeColor.opacity(0.20), in: Capsule())
                                .foregroundStyle(syncBadgeColor)
                        }

                        Divider()

                        settingsRow("Cloud backup") {
                            Text(cloudSyncStore.statusText())
                                .font(settingsCompactValueFont)
                                .foregroundStyle(cloudSyncStore.hasSyncIssue ? AppTheme.danger : BudgetBeaverPalette.wood)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 180, alignment: .trailing)
                                .accessibilityLabel(cloudSyncStore.statusText())
                        }

                        Text(cloudSyncStore.syncHelpText)
                            .font(settingsHelperFont)
                            .foregroundStyle(cloudSyncStore.hasSyncIssue ? AppTheme.danger : BudgetBeaverPalette.wood)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.syncExplanation")

                        if SharedDataSafetyGate.isEnabled {
                            ForEach(cloudSyncStore.financialConflicts(
                                userScopeId: authStore.currentUserScopeId,
                                budgetScopeId: budgetScopeId
                            ), id: \.record) { conflict in
                                FinancialConflictReview(
                                    conflict: conflict,
                                    members: memberViewModel.members,
                                    currency: settingsStore.settings.currencyCode
                                ) { review, decision in
                                    do {
                                        try cloudSyncStore.resolveFinancialConflict(
                                            review, with: decision, in: modelContext,
                                            userScopeId: authStore.currentUserScopeId,
                                            budgetScopeId: budgetScopeId
                                        )
                                        Task { await refreshAllData(showFeedback: false, forceSync: true) }
                                    } catch {
                                        clearFeedbackMessage = "This change could not be resolved. Sync again and review the latest values."
                                    }
                                }
                                .disabled(cloudSyncStore.isSyncing)
                            }
                        }

                        Button {
                            Task {
                                await refreshAllData(showFeedback: true, forceSync: true)
                            }
                        } label: {
                            Label(syncButtonTitle, systemImage: "icloud.and.arrow.up")
                                .font(settingsActionFont)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .background(AppTheme.brand, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                        .buttonStyle(PressableButtonStyle(scale: 0.98))
                        .disabled(cloudSyncStore.isSyncing)
                        .accessibilityIdentifier("settings.syncRetry")
                    }
                    .id("settings.sync")
                    .accessibilityIdentifier("settings.syncSection")

                    settingsSection("Recurring Expenses") {
                        if recurringExpenses.isEmpty {
                            Text("No recurring expenses right now.")
                                .font(settingsRowLabelFont)
                                .foregroundStyle(BudgetBeaverPalette.wood)
                        } else {
                            ForEach(recurringExpenses) { transaction in
                                recurringExpenseRow(transaction)
                            }
                        }
                    }

                    DisclosureGroup(isExpanded: $isAdvancedSupportExpanded) {
                        VStack(spacing: 18) {
                            settingsSection("Privacy & Support") {
                                Text("BudgetMate keeps local budget data on this device. Shared-budget data syncs only when cloud sync is configured. Support archives can contain budget data; review an archive before sharing it.")
                                    .font(settingsHelperFont)
                                    .foregroundStyle(BudgetBeaverPalette.wood)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("settings.privacySupportDisclosure")

                                Link(destination: URL(string: "https://budgetmate.pages.dev/privacy.html")!) {
                                    Label("Privacy Policy", systemImage: "hand.raised")
                                        .font(settingsRowLabelFont)
                                        .foregroundStyle(AppTheme.brandForeground)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .accessibilityIdentifier("settings.privacyPolicy")

                                Divider()

                                Link(destination: URL(string: "https://budgetmate.pages.dev/support.html")!) {
                                    Label("Support", systemImage: "questionmark.circle")
                                        .font(settingsRowLabelFont)
                                        .foregroundStyle(AppTheme.brandForeground)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .accessibilityIdentifier("settings.support")

                                Text("Do not include financial details, credentials, or an unreviewed support archive in a public support request.")
                                    .font(settingsHelperFont)
                                    .foregroundStyle(AppTheme.warningText)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("settings.supportPrivacyWarning")
                            }

                            settingsSection("Data") {
                                rowButton("Reset Settings", tint: AppTheme.brandForeground) {
                                    isShowingResetConfirmation = true
                                }

                                Divider()

                                unavailableActionRow(DestructiveActionGuardrails.clearAll)

                                Divider()

                                unavailableActionRow(DestructiveActionGuardrails.leaveSharedBudget)
                            }
                        }
                        .padding(.top, 12)
                    } label: {
                        Text("Advanced & Support")
                            .font(settingsSectionTitleFont)
                            .foregroundStyle(BudgetBeaverPalette.wood)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                            .stroke(AppTheme.surfaceStroke, lineWidth: 1)
                    )
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 24)
                }
                .refreshable {
                    await refreshAllData(showFeedback: false, forceSync: true)
                }
                .background(AppTheme.background)
                .statusBarScrim()
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
                .onAppear {
                    syncFieldsFromStore()
                    if cloudSyncStore.hasSyncIssue {
                        scrollToSync(using: proxy, animated: false)
                    }
                }
                .onChange(of: syncScrollRequest) { _, _ in
                    scrollToSync(using: proxy, animated: true)
                }
                .onChange(of: localSyncScrollRequest) { _, _ in
                    scrollToSync(using: proxy, animated: true)
                }
                .onChange(of: cloudSyncStore.hasSyncIssue) { _, hasSyncIssue in
                    if hasSyncIssue {
                        scrollToSync(using: proxy, animated: true)
                    }
                }
                .task(id: "\(authStore.userEmail ?? "")-\(authStore.currentBudgetScopeId)") {
                    await prepareSettingsScreen()
                }
                .sheet(isPresented: $isShowingProfileEditor) {
                    EditProfileNameView(
                        currentName: profileDisplayName,
                        onCancel: {
                            isShowingProfileEditor = false
                        },
                        onSave: { name in
                            updateProfileName(name)
                        }
                    )
                }
                .alert("BudgetMate", isPresented: clearFeedbackAlertBinding) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text(clearFeedbackMessage ?? "")
                }
                .confirmationDialog("Sign Out", isPresented: $isShowingSignOutConfirmation) {
                    Button("Sign Out", role: .destructive) {
                        Task { await authStore.signOut() }
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("You’ll be signed out of this device. Changes that have not synced may not be available after you sign in elsewhere.")
                }
                .confirmationDialog("Reset Settings", isPresented: $isShowingResetConfirmation) {
                    Button("Reset Settings", role: .destructive) {
                        let currentDecision = freshCurrencyChangeDecision()
                        settingsStore.resetSettings(
                            preservingCurrencyCode: !currentDecision.isAllowed
                        )
                        syncFieldsFromStore()
                        saveCurrentSettingsToCloud()
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text("This restores appearance and budget settings—including monthly and category budgets—to defaults. Currency may be preserved when transaction history requires it. Transactions and members are not deleted.")
                }
            }
        }
    }

    private var syncButtonTitle: String {
        if cloudSyncStore.isSyncing {
            return "Syncing…"
        }
        return cloudSyncStore.hasSyncIssue ? "Retry Sync" : "Sync Now"
    }

    private func scrollToSync(using proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo("settings.sync", anchor: .top)
            }
        } else {
            proxy.scrollTo("settings.sync", anchor: .top)
        }
    }

    private var settingsSectionTitleFont: Font {
        .title3.weight(.bold)
    }

    private var settingsRowLabelFont: Font {
        .body.weight(.semibold)
    }

    private var settingsRowValueFont: Font {
        .body.weight(.semibold)
    }

    private var settingsCompactValueFont: Font {
        .callout.weight(.bold)
    }

    private var settingsHelperFont: Font {
        .footnote.weight(.medium)
    }

    private var settingsBadgeFont: Font {
        .caption.weight(.black)
    }

    private var settingsActionFont: Font {
        .body.weight(.semibold)
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(settingsSectionTitleFont)
                .foregroundStyle(BudgetBeaverPalette.wood)

            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AppTheme.cardRadius, style: .continuous)
                    .stroke(AppTheme.surfaceStroke, lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func settingsRow<Trailing: View>(
        _ title: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(settingsRowLabelFont)
                .foregroundStyle(BudgetBeaverPalette.wood)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing()
        }
    }

    private func settingsLongValue(
        _ value: String,
        font: Font,
        color: Color = BudgetBeaverPalette.wood
    ) -> some View {
        Text(value)
            .font(font)
            .foregroundStyle(color)
            .multilineTextAlignment(.trailing)
            .lineLimit(2)
            .truncationMode(.middle)
            .frame(maxWidth: 180, alignment: .trailing)
            .accessibilityLabel(value)
    }

    private func settingsValue(_ value: String) -> some View {
        HStack(spacing: 6) {
            Text(value)
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption.weight(.black))
        }
        .font(settingsRowValueFont)
        .foregroundStyle(BudgetBeaverPalette.ink)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func settingsStaticValue(_ value: String) -> some View {
        settingsLongValue(
            value,
            font: settingsRowValueFont,
            color: BudgetBeaverPalette.ink
        )
    }

    private func rowButton(
        _ title: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(settingsActionFont)
                    .foregroundStyle(tint)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle(scale: 0.985))
    }

    private func unavailableActionRow(_ restriction: RestrictedDestructiveAction) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(settingsActionFont)
                .foregroundStyle(BudgetBeaverPalette.wood)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 5) {
                Text(restriction.title)
                    .font(settingsActionFont)
                    .foregroundStyle(BudgetBeaverPalette.wood)

                Text(restriction.message)
                    .font(settingsHelperFont)
                    .foregroundStyle(BudgetBeaverPalette.wood)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(restriction.title). \(restriction.message)")
        .accessibilityIdentifier(restriction.accessibilityIdentifier)
    }

    private func syncFieldsFromStore() {
    }

    private var profileDisplayName: String {
        memberViewModel.profileMember(
            userScopeId: authStore.currentUserScopeId,
            email: authStore.userEmail
        )?.displayName ?? memberViewModel.activeMember.displayName
    }

    private var currentMembership: BudgetMembership? {
        memberships.first { $0.budgetId.uuidString == authStore.currentBudgetScopeId }
    }

    private var activeBudgetDisplayName: String {
        currentMembership?.displayName(currentUserId: authStore.currentUserScopeId) ?? "Personal Budget"
    }

    private func updateProfileName(_ name: String) {
        guard memberViewModel.updateProfileName(name, userScopeId: authStore.currentUserScopeId) else {
            clearFeedbackMessage = "Enter a profile name to save."
            return
        }

        saveCurrentMembersToCloud()
        isShowingProfileEditor = false
        clearFeedbackMessage = "Profile name updated."
    }

    /// Settings is a local-first view. App bootstrap and the background loop
    /// already own cloud synchronization, so entering this tab must not start
    /// another forced full sync. Only request a passive refresh when the app
    /// has not observed its initial cloud baseline yet.
    private func prepareSettingsScreen() async {
#if DEBUG
        // The synthetic UI fixture is intentionally offline. Keep its local
        // capability surface deterministic and prevent invite/membership
        // preparation from reaching the Supabase service.
        guard !SyntheticUITestScenario.isRequested else { return }
#endif
        let userScopeId = authStore.currentUserScopeId
        let activeBudgetScopeId = authStore.currentBudgetScopeId
        guard activeBudgetScopeId == budgetScopeId else { return }

        currencyHistoryValidatedBudgetScopeId = nil
        syncFieldsFromStore()

        if !settingsStore.hasObservedCloudSettingsBaseline {
            await appRefreshStore.refreshCurrentBudget(forceSync: false)
            guard authStore.currentUserScopeId == userScopeId,
                  authStore.currentBudgetScopeId == activeBudgetScopeId,
                  activeBudgetScopeId == budgetScopeId else { return }
            syncFieldsFromStore()
        }

        await refreshSharedBudgetSection()
        guard authStore.currentUserScopeId == userScopeId,
              authStore.currentBudgetScopeId == activeBudgetScopeId,
              activeBudgetScopeId == budgetScopeId else { return }

        recordFinancialHistoryIfPresent()
        if settingsStore.hasObservedCloudSettingsBaseline,
           settingsStore.pendingCloudSyncToken == nil,
           !cloudSyncStore.hasSyncIssue {
            currencyHistoryValidatedBudgetScopeId = budgetScopeId
        }
    }

    @discardableResult
    private func refreshAllData(showFeedback: Bool, forceSync: Bool) async -> Bool {
        let userScopeId = authStore.currentUserScopeId
        let budgetScopeId = authStore.currentBudgetScopeId

        guard budgetScopeId == self.budgetScopeId else {
            return false
        }
        currencyHistoryValidatedBudgetScopeId = nil

        do {
            if !settingsStore.hasObservedCloudSettingsBaseline {
                let baseline = try await cloudSyncStore.fetchCurrencyBaseline(
                    userScopeId: userScopeId,
                    budgetScopeId: budgetScopeId
                )
                guard authStore.currentUserScopeId == userScopeId,
                      authStore.currentBudgetScopeId == budgetScopeId,
                      budgetScopeId == self.budgetScopeId else {
                    return false
                }
                settingsStore.recordCloudSettingsBaseline(
                    baseline.settings,
                    hasRemoteFinancialRecords:
                        baseline.hasTransactionOrSplit ||
                        baseline.hasSettlement
                )
            }

            if forceSync {
                let transactionDescriptor = FetchDescriptor<Transaction>(
                    predicate: #Predicate { $0.ownerUserId == budgetScopeId }
                )
                let settlementDescriptor = FetchDescriptor<Settlement>(
                    predicate: #Predicate { $0.ownerUserId == budgetScopeId }
                )
                let syncTransactions = try modelContext.fetch(transactionDescriptor)
                let syncSettlements = try modelContext.fetch(settlementDescriptor)
                let settingsSyncToken = settingsStore.pendingCloudSyncToken
                let memberSyncToken = memberViewModel.pendingCloudSyncToken
                let summary = try await cloudSyncStore.sync(
                    settings: settingsStore.settings,
                    shouldPushSettings: settingsSyncToken != nil,
                    members: memberViewModel.members,
                    shouldPushMembers: memberSyncToken != nil,
                    transactions: syncTransactions,
                    settlements: syncSettlements,
                    into: modelContext,
                    userScopeId: userScopeId,
                    userEmail: authStore.userEmail,
                    budgetScopeId: budgetScopeId
                )

                // The sync already observed cloud settings and members;
                // reuse them instead of two extra fetches.
                if summary.pushedSettings, let settingsSyncToken {
                    settingsStore.markCloudSyncSucceeded(settingsSyncToken)
                }
                if summary.pushedMembers > 0, let memberSyncToken {
                    memberViewModel.markCloudSyncSucceeded(memberSyncToken)
                }

                guard authStore.currentUserScopeId == userScopeId,
                      authStore.currentBudgetScopeId == budgetScopeId else {
                    return false
                }

                if showFeedback {
                    clearFeedbackMessage = summary.message
                }
                if settingsStore.pendingCloudSyncToken == nil,
                   let cloudSettings = summary.settings {
                    settingsStore.replaceSettings(
                        cloudSettings,
                        preservingEstablishedCurrency: currencyProtectionRequired(
                            including: cloudSettings
                        )
                    )
                    syncFieldsFromStore()
                }
                if memberViewModel.pendingCloudSyncToken == nil {
                    memberViewModel.replaceMembers(with: summary.members)
                }
            } else {
                await appRefreshStore.refreshCurrentBudget(forceSync: false)

                guard authStore.currentUserScopeId == userScopeId,
                      authStore.currentBudgetScopeId == budgetScopeId else {
                    return false
                }

                if settingsStore.pendingCloudSyncToken == nil,
                   let cloudSettings = try await cloudSyncStore.fetchSettings(
                    userScopeId: userScopeId,
                    budgetScopeId: budgetScopeId
                ) {
                    guard authStore.currentUserScopeId == userScopeId,
                          authStore.currentBudgetScopeId == budgetScopeId else {
                        return false
                    }
                    settingsStore.replaceSettings(
                        cloudSettings,
                        preservingEstablishedCurrency: currencyProtectionRequired(
                            including: cloudSettings
                        )
                    )
                    syncFieldsFromStore()
                }
                if memberViewModel.pendingCloudSyncToken == nil {
                    let cloudMembers = try await cloudSyncStore.fetchMembers(
                        userScopeId: userScopeId,
                        budgetScopeId: budgetScopeId
                    )
                    guard authStore.currentUserScopeId == userScopeId,
                          authStore.currentBudgetScopeId == budgetScopeId else {
                        return false
                    }
                    memberViewModel.replaceMembers(with: cloudMembers)
                }
            }
            await refreshSharedBudgetSection()
            guard authStore.currentUserScopeId == userScopeId,
                  authStore.currentBudgetScopeId == budgetScopeId,
                  budgetScopeId == self.budgetScopeId else {
                return false
            }
            recordFinancialHistoryIfPresent()
            if budgetScopeId == self.budgetScopeId,
               settingsStore.hasObservedCloudSettingsBaseline,
               settingsStore.pendingCloudSyncToken == nil,
               !cloudSyncStore.hasSyncIssue {
                currencyHistoryValidatedBudgetScopeId = budgetScopeId
            }
            return true
        } catch {
            if showFeedback {
                clearFeedbackMessage = cloudSyncErrorMessage(for: error)
            }
            return false
        }
    }

    private func loadPendingInvites() async {
        guard let email = authStore.userEmail else {
            pendingInvites = []
            return
        }

        isLoadingInvites = true
        defer { isLoadingInvites = false }

        do {
            pendingInvites = try await cloudSyncStore.fetchPendingInvites(email: email)
        } catch {
            pendingInvites = []
        }
    }

    private func loadMemberships() async {
        do {
            memberships = try await cloudSyncStore.fetchMemberships(userScopeId: authStore.currentUserScopeId)
        } catch {
            memberships = []
        }
    }

    private func refreshSharedBudgetSection() async {
        await loadPendingInvites()
        await loadMemberships()
    }

    private func switchActiveBudget(to budgetScopeId: String) {
        authStore.switchBudgetScope(to: budgetScopeId)
        settingsStore.switchUser(to: budgetScopeId)
        memberViewModel.switchUser(
            to: authStore.currentUserScopeId,
            budgetScopeId: budgetScopeId,
            email: authStore.userEmail
        )
        clearFeedbackMessage = "Switched budget. Syncing now."
        Task {
            await refreshAllData(showFeedback: false, forceSync: true)
        }
    }

    private func acceptInvite(_ invite: BudgetInvite) {
        Task {
            do {
                try await cloudSyncStore.acceptInvite(invite, userScopeId: authStore.currentUserScopeId)
                authStore.switchBudgetScope(to: invite.budgetId.uuidString)
                settingsStore.switchUser(to: invite.budgetId.uuidString)
                memberViewModel.switchUser(
                    to: authStore.currentUserScopeId,
                    budgetScopeId: invite.budgetId.uuidString,
                    email: authStore.userEmail
                )
                pendingInvites.removeAll { $0.id == invite.id }
                await refreshAllData(showFeedback: false, forceSync: true)
                clearFeedbackMessage = "Invite accepted. You are now viewing the shared budget."
            } catch {
                clearFeedbackMessage = "Could not accept invite: \(error.localizedDescription)"
            }
        }
    }

    private var syncBadgeColor: Color {
        switch memberViewModel.syncMode {
        case .local:
            return AppTheme.warningText
        case .cloudPlaceholder:
            return AppTheme.brandForeground
        }
    }

    private func cloudSyncErrorMessage(for error: Error) -> String {
        cloudSyncStore.userFacingMessage(for: error)
    }

    private func recurringExpenseRow(_ transaction: Transaction) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(settingsBadgeFont)
                .foregroundStyle(AppTheme.brandForeground)
                .frame(width: 30, height: 30)
                .background(Circle().fill(AppTheme.brandSoft))

            VStack(alignment: .leading, spacing: 4) {
                Text(transaction.title)
                    .font(settingsRowLabelFont)
                    .foregroundStyle(AppTheme.textPrimary)

                Text(recurringExpenseSubtitle(for: transaction))
                    .font(settingsHelperFont)
                    .foregroundStyle(AppTheme.textSecondary)
            }

            Spacer(minLength: 8)

            Text(formattedAmount(transaction.amount))
                .font(settingsCompactValueFont)
                .foregroundStyle(AppTheme.textPrimary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 4)
    }

    private func pendingInviteRow(_ invite: BudgetInvite) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "person.2.badge.plus")
                    .font(settingsBadgeFont)
                    .foregroundStyle(AppTheme.brandForeground)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(AppTheme.brandSoft))

                VStack(alignment: .leading, spacing: 3) {
                    Text("Budget invite for \(invite.displayName)")
                        .font(settingsRowLabelFont)
                        .foregroundStyle(AppTheme.textPrimary)

                    Text(invite.email)
                        .font(settingsHelperFont)
                        .foregroundStyle(AppTheme.textSecondary)
                }

                Spacer()
            }

            Button("Accept Invite") {
                acceptInvite(invite)
            }
            .font(settingsActionFont)
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.brand)
        }
        .padding(.vertical, 4)
    }

    private func recurringExpenseSubtitle(for transaction: Transaction) -> String {
        let start = transaction.date.formatted(.dateTime.month(.abbreviated).day().year())
        let stop = transaction.recurrenceEndDate?
            .formatted(.dateTime.month(.abbreviated).day().year()) ?? "No stop date"
        return "\(transaction.category.displayName) · Started \(start) · \(stop)"
    }

    private func formattedAmount(_ amount: Double) -> String {
        CurrencyFormatter.amountString(amount, symbol: settingsStore.settings.currencySymbol)
    }

    private var clearFeedbackAlertBinding: Binding<Bool> {
        Binding(
            get: { clearFeedbackMessage != nil },
            set: { isPresented in
                if !isPresented {
                    clearFeedbackMessage = nil
                }
            }
        )
    }

    private var currencySelection: Binding<String> {
        Binding(
            get: { settingsStore.settings.currencyCode },
            set: {
                updateCurrencyCode($0)
            }
        )
    }

    private func updateCurrencyCode(_ code: String) {
        let normalizedCode = CurrencyOption.normalizedCode(code)
        guard normalizedCode != settingsStore.settings.currencyCode else {
            return
        }
        let currentDecision = freshCurrencyChangeDecision()
        guard currentDecision.isAllowed else {
            clearFeedbackMessage = currentDecision.restrictionMessage
            return
        }

        settingsStore.updateCurrencyCode(normalizedCode)
        saveCurrentSettingsToCloud()
    }

    private var currencyHelperText: String {
        currencyChangeDecision.restrictionMessage ??
            "Choose the household currency before adding financial activity. Saved amounts are not converted later."
    }

    private func currencyProtectionRequired(
        including incomingSettings: BudgetSettings
    ) -> Bool {
        guard settingsStore.hasEstablishedCurrencyConflict(with: incomingSettings) else {
            return false
        }

        do {
            return try CurrencyChangeGuardrail.snapshot(
                in: modelContext,
                budgetScopeId: budgetScopeId,
                categoryBudgetKeys: Array(
                    Set(settingsStore.settings.categoryBudgets.keys)
                        .union(incomingSettings.categoryBudgets.keys)
                ),
                hasPreviouslyObservedFinancialHistory: settingsStore.hasObservedFinancialHistory
            ).state != .knownEmpty
        } catch {
            // A failed local read cannot prove that the household is empty.
            return true
        }
    }

    private func freshCurrencyChangeDecision() -> CurrencyChangeDecision {
        let history: CurrencyFinancialHistorySnapshot
        do {
            history = try CurrencyChangeGuardrail.snapshot(
                in: modelContext,
                budgetScopeId: budgetScopeId,
                categoryBudgetKeys: Array(settingsStore.settings.categoryBudgets.keys),
                hasPreviouslyObservedFinancialHistory: settingsStore.hasObservedFinancialHistory
            )
        } catch {
            return CurrencyChangeDecision(reason: .unverifiedHistory)
        }

        if history.state == .populated,
           authStore.currentBudgetScopeId == budgetScopeId {
            settingsStore.recordFinancialHistoryObserved()
        }

        return CurrencyChangeGuardrail.decision(
            activeBudgetScopeId: authStore.currentBudgetScopeId,
            presentedBudgetScopeId: budgetScopeId,
            isHistoryValidated:
                currencyHistoryValidatedBudgetScopeId == budgetScopeId &&
                !cloudSyncStore.hasSyncIssue &&
                settingsStore.pendingCloudSyncToken == nil &&
                settingsStore.hasObservedCloudSettingsBaseline,
            isSyncing: cloudSyncStore.isSyncing,
            history: history
        )
    }

    private var appearanceSelection: Binding<AppearanceOption> {
        Binding(
            get: { settingsStore.settings.appearance },
            set: {
                settingsStore.updateAppearance($0)
                saveCurrentSettingsToCloud()
            }
        )
    }

    private func saveCurrentSettingsToCloud() {
        guard settingsStore.hasObservedCloudSettingsBaseline else {
            return
        }

        let syncToken = settingsStore.pendingCloudSyncToken
        cloudSyncStore.saveSettings(
            settingsStore.settings,
            userScopeId: authStore.currentUserScopeId,
            budgetScopeId: authStore.currentBudgetScopeId,
            onSuccess: {
                if let syncToken {
                    settingsStore.markCloudSyncSucceeded(syncToken)
                }
            }
        )
    }

    private func recordFinancialHistoryIfPresent() {
        guard !settingsStore.hasObservedFinancialHistory,
              let history = try? CurrencyChangeGuardrail.snapshot(
                in: modelContext,
                budgetScopeId: budgetScopeId,
                categoryBudgetKeys: Array(settingsStore.settings.categoryBudgets.keys)
              ),
              history.state == .populated else {
            return
        }
        settingsStore.recordFinancialHistoryObserved()
    }

    private func saveCurrentMembersToCloud() {
        let syncToken = memberViewModel.pendingCloudSyncToken
        cloudSyncStore.saveMembers(
            memberViewModel.members,
            userScopeId: authStore.currentUserScopeId,
            budgetScopeId: authStore.currentBudgetScopeId,
            onSuccess: {
                if let syncToken {
                    memberViewModel.markCloudSyncSucceeded(syncToken)
                }
            }
        )
    }
}

#Preview {
    SettingsView(budgetScopeId: "local")
        .environmentObject(SettingsStore())
        .environmentObject(MemberViewModel())
        .environmentObject(AuthSessionStore())
        .environmentObject(CloudSyncStore())
        .environmentObject(AppRefreshStore())
        .modelContainer(PreviewContainer.seeded)
}

private struct FinancialConflictReview: View {
    let conflict: FinancialConflict
    let members: [BudgetMember]
    let currency: String
    let resolve: (FinancialConflict, FinancialConflictResolution) -> Void
    @State private var reviewing: FinancialConflict?

    var body: some View {
        DisclosureGroup("Change needs review") {
            VStack(alignment: .leading, spacing: 10) {
                if conflict.reason == .permissionDenied {
                    Text("This account cannot change this shared record.")
                } else if conflict.reason == .memberUnavailable {
                    Text("A member in this change is no longer available.")
                }
                Text("Local changes").font(.headline)
                ForEach(conflict.pending, id: \.mutationId) { change in
                    Text(describe(change.intent))
                }
                Text("Cloud version").font(.headline)
                Text(cloudSummary)
                if conflict.remote != nil {
                    Button("Review options") { reviewing = conflict }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .confirmationDialog(
            "Choose which version to keep",
            isPresented: Binding(get: { reviewing != nil }, set: { if !$0 { reviewing = nil } }),
            titleVisibility: .visible,
            presenting: reviewing
        ) { review in
            Button("Discard local changes and use cloud", role: .destructive) {
                resolve(review, .acceptRemote)
            }
            if let version = review.remote?.rowVersion, review.reason != .permissionDenied,
               review.reason != .memberUnavailable {
                Button(review.pending.last?.intent == .delete ? "Delete cloud record" : "Apply latest local change",
                       role: .destructive) {
                    resolve(review, .reapplyLocal(expectedRowVersion: version))
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This choice applies to all pending changes for this record.")
        }
    }

    private func member(_ id: UUID) -> String {
        members.first(where: { $0.id == id })?.displayName ?? "Unknown member"
    }

    private func describe(_ intent: FinancialIntent) -> String {
        switch intent {
        case .delete: return "Delete this record"
        case .transaction(let row):
            let amount = row.amount.formatted(.currency(code: row.currencyCode ?? currency))
            let summary = "\(row.title) · \(row.type) · \(amount) · \(row.occurredOn) · \(row.category) · \(member(row.createdByMemberId))"
            let shares = row.splits.map { split in
                "\(member(split.memberId)) · \(split.amount.formatted(.currency(code: row.currencyCode ?? currency)))"
            }
            return ([summary, row.paymentMethod, row.recurrenceRule].compactMap { $0 } + shares).joined(separator: "\n")
        case .settlement(let row):
            let amount = row.amount.formatted(.currency(code: row.currencyCode ?? currency))
            return "\(member(row.fromMemberId)) → \(member(row.toMemberId)) · \(amount) · \(row.occurredOn)"
        }
    }

    private var cloudSummary: String {
        switch conflict.remote {
        case nil: return "Sync to check the current cloud version."
        case .missing: return "This record is no longer in the cloud."
        case .transaction(let row):
            let amount = row.amount.formatted(.currency(code: row.currencyCode ?? currency))
            let summary = "\(row.title) · \(row.type) · \(amount) · \(row.occurredOn ?? String(row.date.prefix(10))) · \(row.category) · \(member(row.createdByMemberId))"
            let shares = row.splits.map { split in
                "\(member(split.memberId)) · \(split.amount.formatted(.currency(code: row.currencyCode ?? currency)))"
            }
            return ([summary, row.paymentMethod, row.recurrenceRule].compactMap { $0 } + shares).joined(separator: "\n")
        case .settlement(let row):
            let amount = row.amount.formatted(.currency(code: row.currencyCode ?? currency))
            return "\(member(row.fromMemberId)) → \(member(row.toMemberId)) · \(amount) · \(row.occurredOn ?? String(row.date.prefix(10)))"
        }
    }
}
