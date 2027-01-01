import Foundation
import OSLog
import SwiftData

@MainActor
final class AppRefreshStore: ObservableObject {
    typealias RefreshAction = (_ forceSync: Bool) async -> Void

    private var refreshAction: RefreshAction?

    func configure(refreshAction: @escaping RefreshAction) {
        self.refreshAction = refreshAction
    }

    func refreshCurrentBudget(forceSync: Bool = true) async {
        guard let refreshAction else { return }
        await refreshAction(forceSync)
    }
}

@MainActor
final class CloudSyncStore: ObservableObject {
    @Published private(set) var isSyncing = false
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var lastDiagnosticMessage: String?

    private let service: SupabaseBudgetSyncService
    private let logger = Logger(subsystem: "BudgetMate", category: "CloudSync")
    private let maxRetryAttempts = 3
    private let userDefaults: UserDefaults
    // Internal so the test foundation can verify the durable codec without
    // reaching into a live Supabase client or exposing a public API.
    static let pendingCloudDeletionsKey = "budgetmate.pendingCloudDeletions"
    static let pendingCloudDeletionSafetyVersionKey = "budgetmate.pendingCloudDeletions.safetyVersion"
    static let currentPendingCloudDeletionSafetyVersion = 2
    private var activeFullSync: ActiveFullSync?
    private var pendingMutationTask: Task<Void, Never>?
    private var pendingMutationToken: UUID?
    private let outbox: FinancialOutbox
    private var pendingCloudDeletions: [PendingCloudDeletion]
    private var lastStatusScopeKey: String?

    init(service: SupabaseBudgetSyncService? = nil, userDefaults: UserDefaults = .standard) {
        self.service = service ?? SupabaseBudgetSyncService()
        self.userDefaults = userDefaults
        outbox = FinancialOutbox(defaults: userDefaults)
        pendingCloudDeletions = Self.loadPendingCloudDeletions(
            from: userDefaults,
            key: Self.pendingCloudDeletionsKey
        )
        // Import only safety-checked v2 deletions. Persist first, then retire
        // the old copy. Repeating an interrupted import is idempotent.
        if !pendingCloudDeletions.isEmpty {
            do {
                try outbox.importDeletions(pendingCloudDeletions)
                pendingCloudDeletions.removeAll { $0.entity == .transaction || $0.entity == .settlement }
                persistPendingCloudDeletions()
            } catch {
                markFailed(error, context: "Restoring pending deletions")
            }
        }
    }

    var hasSyncIssue: Bool {
        userFacingLastErrorMessage != nil
    }

    var syncHelpText: String {
        if isSyncing {
            return "Saving your latest changes to the cloud."
        }

        if let userFacingLastErrorMessage {
            return userFacingLastErrorMessage
        }

        if lastSyncedAt == nil {
            return "Your data is saved on this device. Tap Sync Now to back it up."
        }

        return "Your latest changes are backed up."
    }

    var userFacingLastErrorMessage: String? {
        guard let lastErrorMessage else { return nil }
        return friendlyMessage(for: lastErrorMessage)
    }

    func statusText(referenceDate: Date = .now) -> String {
        if isSyncing {
            return "Syncing"
        }

        if hasSyncIssue {
            return "Needs attention"
        }

        guard let lastSyncedAt else {
            return "Ready to sync"
        }

        let elapsed = referenceDate.timeIntervalSince(lastSyncedAt)
        guard elapsed >= 60 else {
            return "Synced just now"
        }

        return "Synced " + Self.relativeDateFormatter.localizedString(for: lastSyncedAt, relativeTo: referenceDate)
    }

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    func userFacingMessage(for error: Error) -> String {
        friendlyMessage(for: error.localizedDescription)
    }

    func sync(
        settings: BudgetSettings,
        shouldPushSettings: Bool = false,
        members: [BudgetMember],
        shouldPushMembers: Bool = false,
        transactions: [Transaction],
        settlements: [Settlement],
        into context: ModelContext,
        userScopeId: String,
        userEmail: String? = nil,
        budgetScopeId: String? = nil
    ) async throws -> CloudBudgetSyncSummary {
        let request = FullSyncRequest(
            settings: settings,
            shouldPushSettings: shouldPushSettings,
            members: members,
            shouldPushMembers: shouldPushMembers,
            transactions: transactions,
            settlements: settlements,
            context: context,
            userScopeId: userScopeId,
            userEmail: userEmail,
            budgetScopeId: budgetScopeId
        )

        return try await coalescedFullSync(request)
    }

    private func coalescedFullSync(_ request: FullSyncRequest) async throws -> CloudBudgetSyncSummary {
        if let activeFullSync {
            if activeFullSync.scopeKey == request.scopeKey {
                let summary = try await activeFullSync.task.value
                try Task.checkCancellation()
                return summary
            }

            _ = try? await activeFullSync.task.value
            try Task.checkCancellation()
            return try await coalescedFullSync(request)
        }

        activateFullSyncScope(
            userScopeId: request.userScopeId,
            budgetScopeId: request.budgetScopeId
        )
        let token = UUID()
        let precedingMutation = pendingMutationTask
        let task = Task { @MainActor [weak self] () throws -> CloudBudgetSyncSummary in
            guard let self else { throw CancellationError() }
            await precedingMutation?.value
            try Task.checkCancellation()
            defer { self.finishFullSync(token: token) }
            return try await self.performFullSync(request)
        }
        activeFullSync = ActiveFullSync(token: token, scopeKey: request.scopeKey, task: task)
        let summary = try await task.value
        try Task.checkCancellation()
        return summary
    }

    private func finishFullSync(token: UUID) {
        guard activeFullSync?.token == token else { return }
        activeFullSync = nil
    }

    private func performFullSync(_ request: FullSyncRequest) async throws -> CloudBudgetSyncSummary {
        isSyncing = true
        defer { isSyncing = false }

        do {
            let summary = try await runWithRetry {
                try await self.flushPendingCloudDeletions(
                    for: request.userScopeId,
                    budgetScopeId: request.budgetScopeId ?? request.userScopeId
                )
                return try await self.service.sync(
                    settings: request.settings,
                    shouldPushSettings: request.shouldPushSettings,
                    members: request.members,
                    shouldPushMembers: request.shouldPushMembers,
                    transactions: request.transactions,
                    settlements: request.settlements,
                    into: request.context,
                    userScopeId: request.userScopeId,
                    userEmail: request.userEmail,
                    budgetScopeId: request.budgetScopeId,
                    outbox: self.outbox
                )
            }
            let scope = FinancialScope(request.userScopeId, request.budgetScopeId)
            if summary.hasFinancialConflicts {
                markFailed(SupabaseBudgetSyncError.sharedDataMutationConflict, context: "Financial changes need review")
            } else if summary.ambiguousFinancialRows {
                markFailed(FinancialQueueError.ambiguousLocalChanges, context: "Checking duplicate financial changes")
            } else if !service.financialWritesEnabled && (
                summary.deferredFinancialWrites || outbox.jobs.contains { $0.record.scope == scope }
            ) {
                markFailed(
                    SupabaseBudgetSyncError.sharedDataSafetyDisabled,
                    context: "Shared-data changes remain local while safety is disabled"
                )
            } else {
                markSynced()
            }
            return summary
        } catch {
            markFailed(error, context: "Full sync")
            throw error
        }
    }

    @discardableResult
    func syncIfPossible(
        settings: BudgetSettings,
        shouldPushSettings: Bool = false,
        members: [BudgetMember],
        shouldPushMembers: Bool = false,
        transactions: [Transaction],
        settlements: [Settlement],
        into context: ModelContext,
        userScopeId: String,
        userEmail: String? = nil,
        budgetScopeId: String? = nil
    ) async -> CloudBudgetSyncSummary? {
        let request = FullSyncRequest(
            settings: settings,
            shouldPushSettings: shouldPushSettings,
            members: members,
            shouldPushMembers: shouldPushMembers,
            transactions: transactions,
            settlements: settlements,
            context: context,
            userScopeId: userScopeId,
            userEmail: userEmail,
            budgetScopeId: budgetScopeId
        )

        do {
            return try await coalescedFullSync(request)
        } catch {
            markFailed(error, context: "Background sync")
            return nil
        }
    }

    func ensureSharedBudget(name: String, userScopeId: String) async throws -> BudgetSummary {
        guard GateDControlledBetaPolicy.allowsSharedBudgetInvites else {
            throw SupabaseBudgetSyncError.sharedBudgetInvitesUnavailable
        }

        // Keep ids stable across retry attempts so the atomic database function
        // is idempotent even if its response is lost after the commit.
        let budgetId = UUID()
        let ownerMemberId = UUID()
        do {
            let budget = try await runWithRetry {
                try await self.service.ensureSharedBudget(
                    name: name,
                    userScopeId: userScopeId,
                    budgetId: budgetId,
                    ownerMemberId: ownerMemberId
                )
            }
            markSynced()
            return budget
        } catch {
            markFailed(error, context: "Creating shared budget")
            throw error
        }
    }

    func fetchOwnedBudgets(userScopeId: String) async throws -> [BudgetSummary] {
        do {
            return try await runWithRetry {
                try await self.service.fetchOwnedBudgets(userScopeId: userScopeId)
            }
        } catch {
            markFailed(error, context: "Fetching households")
            throw error
        }
    }

    func inviteMember(displayName: String, email: String, userScopeId: String, budgetId: UUID) async throws {
        guard GateDControlledBetaPolicy.allowsSharedBudgetInvites else {
            throw SupabaseBudgetSyncError.sharedBudgetInvitesUnavailable
        }

        do {
            try await runWithRetry {
                try await self.service.createInvite(
                    displayName: displayName,
                    email: email,
                    userScopeId: userScopeId,
                    budgetId: budgetId
                )
            }
            markSynced()
        } catch {
            markFailed(error, context: "Inviting member")
            throw error
        }
    }

    func fetchPendingInvites(email: String) async throws -> [BudgetInvite] {
        do {
            return try await runWithRetry {
                try await self.service.fetchPendingInvites(email: email)
            }
        } catch {
            markFailed(error, context: "Fetching invites")
            throw error
        }
    }

    func fetchMemberships(userScopeId: String) async throws -> [BudgetMembership] {
        do {
            return try await runWithRetry {
                try await self.service.fetchMemberships(userScopeId: userScopeId)
            }
        } catch {
            markFailed(error, context: "Fetching memberships")
            throw error
        }
    }

    func repairMemberProfileIfNeeded(userScopeId: String, userEmail: String?, budgetScopeId: String? = nil) async {
        guard let userEmail else { return }

        do {
            try await service.repairMemberProfileIfNeeded(
                userScopeId: userScopeId,
                userEmail: userEmail,
                budgetScopeId: budgetScopeId
            )
        } catch {
            markFailed(error, context: "Repairing member profile")
        }
    }

    func acceptInvite(_ invite: BudgetInvite, userScopeId: String) async throws {
        do {
            try await runWithRetry {
                try await self.service.acceptInvite(invite, userScopeId: userScopeId)
            }
            markSynced()
        } catch {
            markFailed(error, context: "Accepting invite")
            throw error
        }
    }

    func leaveBudget(userScopeId: String, budgetScopeId: String) async throws {
        guard GateDControlledBetaPolicy.allowsSharedBudgetLeave else {
            throw SupabaseBudgetSyncError.sharedBudgetLeaveUnavailable
        }

        do {
            try await runWithRetry {
                try await self.service.leaveBudget(userScopeId: userScopeId, budgetScopeId: budgetScopeId)
            }
            markSynced()
        } catch {
            markFailed(error, context: "Leaving budget")
            throw error
        }
    }

    func markSynced() {
        if let lastStatusScopeKey, outbox.jobs.contains(where: {
            $0.conflict != nil && "\($0.record.scope.user)|\($0.record.scope.budget)" == lastStatusScopeKey
        }) {
            markFailed(SupabaseBudgetSyncError.sharedDataMutationConflict, context: "Financial changes need review")
            return
        }
        lastErrorMessage = nil
        lastDiagnosticMessage = nil
        lastSyncedAt = .now
    }

    func activateFullSyncScope(userScopeId: String, budgetScopeId: String?) {
        let scopeKey = "\(userScopeId)|\(budgetScopeId ?? userScopeId)"
        guard lastStatusScopeKey != scopeKey else { return }

        lastStatusScopeKey = scopeKey
        lastErrorMessage = nil
        lastDiagnosticMessage = nil
        lastSyncedAt = nil
    }

    func fetchSettings(userScopeId: String, budgetScopeId: String? = nil) async throws -> BudgetSettings? {
        do {
            return try await runWithRetry {
                try await self.service.fetchSettings(userScopeId: userScopeId, budgetScopeId: budgetScopeId)
            }
        } catch {
            markFailed(error, context: "Fetching settings")
            throw error
        }
    }

    func fetchCurrencyBaseline(
        userScopeId: String,
        budgetScopeId: String? = nil
    ) async throws -> CloudCurrencyBaselineSnapshot {
        do {
            return try await runWithRetry {
                try await self.service.fetchCurrencyBaseline(
                    userScopeId: userScopeId,
                    budgetScopeId: budgetScopeId
                )
            }
        } catch {
            markFailed(error, context: "Fetching currency baseline")
            throw error
        }
    }

    func saveSettings(
        _ settings: BudgetSettings,
        userScopeId: String,
        budgetScopeId: String? = nil,
        onSuccess: (() -> Void)? = nil
    ) {
        enqueueSave(
            operation: {
                try await self.service.upsertSettings(settings, userScopeId: userScopeId, budgetScopeId: budgetScopeId)
            },
            onSuccess: onSuccess
        )
    }

    func fetchMembers(userScopeId: String, budgetScopeId: String? = nil) async throws -> [BudgetMember] {
        do {
            return try await runWithRetry {
                try await self.service.fetchMembers(userScopeId: userScopeId, budgetScopeId: budgetScopeId)
            }
        } catch {
            markFailed(error, context: "Fetching members")
            throw error
        }
    }

    func saveMembers(
        _ members: [BudgetMember],
        userScopeId: String,
        budgetScopeId: String? = nil,
        onSuccess: (() -> Void)? = nil
    ) {
        enqueueSave(
            operation: {
                try await self.service.upsertMembers(members, userScopeId: userScopeId, budgetScopeId: budgetScopeId)
            },
            onSuccess: onSuccess
        )
    }

    func saveProfile(
        _ member: BudgetMember,
        userScopeId: String,
        onSuccess: (() -> Void)? = nil
    ) {
        let request = ProfileCloudSyncRequest(member: member, userScopeId: userScopeId)
        saveMembers(
            request.members,
            userScopeId: request.userScopeId,
            budgetScopeId: request.budgetScopeId,
            onSuccess: onSuccess
        )
    }

    func deleteMember(_ member: BudgetMember, userScopeId: String, budgetScopeId: String? = nil) {
        let deletion = PendingCloudDeletion(
            entity: .member,
            recordId: member.id,
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId ?? userScopeId
        )
        recordPendingCloudDeletion(deletion)
        enqueueSave(
            operation: {
                try await self.service.deleteMember(
                    id: member.id,
                    userScopeId: userScopeId,
                    budgetScopeId: budgetScopeId
                )
            },
            onSuccess: { [weak self] in self?.clearPendingCloudDeletion(deletion) }
        )
    }

    func revokeMembership(memberUserId: UUID, userScopeId: String, budgetScopeId: String? = nil) {
        let deletion = PendingCloudDeletion(
            entity: .membership,
            recordId: memberUserId,
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId ?? userScopeId
        )
        recordPendingCloudDeletion(deletion)
        enqueueSave(
            operation: {
                try await self.service.revokeMembership(
                    memberUserId: memberUserId,
                    userScopeId: userScopeId,
                    budgetScopeId: budgetScopeId
                )
            },
            onSuccess: { [weak self] in self?.clearPendingCloudDeletion(deletion) }
        )
    }

    func deleteTransaction(_ transaction: Transaction, userScopeId: String, budgetScopeId: String? = nil) {
        deleteTransaction(
            id: transaction.id,
            expectedRowVersion: transaction.rowVersion,
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId
        )
    }

    func deleteTransaction(
        id transactionId: UUID,
        expectedRowVersion: Int64?,
        userScopeId: String,
        budgetScopeId: String? = nil
    ) {
        queueDeletion(
            FinancialRecord(scope: FinancialScope(userScopeId, budgetScopeId), entity: .transaction, id: transactionId),
            version: expectedRowVersion
        )
    }

    func saveTransaction(_ transaction: Transaction, userScopeId: String, budgetScopeId: String? = nil) {
        saveTransactions([transaction], userScopeId: userScopeId, budgetScopeId: budgetScopeId)
    }

    func saveTransactions(
        _ transactions: [Transaction],
        userScopeId: String,
        budgetScopeId: String? = nil
    ) {
        let scope = FinancialScope(userScopeId, budgetScopeId)
        let scoped = transactions.filter { $0.ownerUserId == scope.budget }
        let groups = Dictionary(grouping: scoped, by: \.id)
        var visited = Set<UUID>()
        for transaction in scoped where visited.insert(transaction.id).inserted {
            if let copies = groups[transaction.id], copies.contains(where: { $0 !== transaction }) {
                copies.forEach { $0.needsSync = true }
                markFailed(FinancialQueueError.ambiguousLocalChanges, context: "Checking duplicate transactions")
                continue
            }
            queueEdit(transaction, scope: scope)
        }
        if scoped.count != transactions.count {
            markFailed(FinancialQueueError.ambiguousLocalChanges, context: "Checking budget ownership")
        }
    }

    func saveSettlement(_ settlement: Settlement, userScopeId: String, budgetScopeId: String? = nil) {
        queueEdit(settlement, scope: FinancialScope(userScopeId, budgetScopeId))
    }

    func deleteSettlement(_ settlement: Settlement, userScopeId: String, budgetScopeId: String? = nil) {
        deleteSettlement(
            id: settlement.id,
            expectedRowVersion: settlement.rowVersion,
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId
        )
    }

    func deleteSettlement(
        id settlementId: UUID,
        expectedRowVersion: Int64?,
        userScopeId: String,
        budgetScopeId: String? = nil
    ) {
        queueDeletion(
            FinancialRecord(scope: FinancialScope(userScopeId, budgetScopeId), entity: .settlement, id: settlementId),
            version: expectedRowVersion
        )
    }

    private func queueDeletion(_ record: FinancialRecord, version: Int64?) {
        // A never-uploaded local row needs no cloud delete. A queued insert
        // can acquire a delete successor, but it cannot run before the receipt.
        if version == nil {
            guard let predecessor = outbox.jobs.last(where: { $0.record == record }),
                  predecessor.intent != .delete, predecessor.capturedVersion == 0 else { return }
        }
        queue(FinancialMutation(record: record, intent: .delete, version: version), model: nil)
    }

    private func queueEdit<Model: LocalFinancialModel>(_ model: Model, scope: FinancialScope) {
        guard model.ownerUserId == scope.budget else {
            markFailed(FinancialQueueError.ambiguousLocalChanges, context: "Checking budget ownership")
            return
        }
        model.needsSync = true
        do {
            try model.validateForSync()
            let record = FinancialRecord(scope: scope, entity: Model.financialEntity, id: model.financialID)
            let job = FinancialMutation(record: record, intent: model.intent(aliases: [:]), version: model.rowVersion)
            model.lastMutationId = job.mutationId
            queue(job, model: model)
        } catch {
            markFailed(error, context: "Validating financial change")
        }
    }

    private func queue(_ job: FinancialMutation, model: (any LocalFinancialModel)?) {
        if activeFullSync == nil {
            activateFullSyncScope(userScopeId: job.record.scope.user, budgetScopeId: job.record.scope.budget)
        }
        do {
            try outbox.append(job)
            try model?.modelContext?.save()
        } catch {
            markFailed(error, context: "Saving pending financial change")
            return
        }
        guard service.financialWritesEnabled else {
            markFailed(SupabaseBudgetSyncError.sharedDataSafetyDisabled, context: "Saving financial change")
            return
        }
        enqueueSave {
            guard let version = try await self.outbox.send(job, via: self.service),
                  let receipt = self.outbox.jobs.first(where: {
                      $0.record == job.record && $0.mutationId == job.mutationId
                  }) else { return }
            if let model {
                guard !model.isDeleted, job.owns(model) else { return }
                model.rowVersion = version
                model.needsSync = false
                try model.modelContext?.save()
            }
            try self.outbox.retire([receipt])
        }
    }

    func financialConflicts(userScopeId: String, budgetScopeId: String? = nil) -> [FinancialConflict] {
        outbox.conflicts(in: FinancialScope(userScopeId, budgetScopeId))
    }

    func resolveFinancialConflict(
        _ review: FinancialConflict,
        with resolution: FinancialConflictResolution,
        in context: ModelContext,
        userScopeId: String,
        budgetScopeId: String? = nil
    ) throws {
        let scope = FinancialScope(userScopeId, budgetScopeId)
        guard activeFullSync == nil, pendingMutationTask == nil,
              scope == review.record.scope,
              let current = outbox.conflicts(in: scope).first(where: { $0.record == review.record }),
              let remote = current.remote, current.observationID == review.observationID,
              current.pending == review.pending, let last = current.pending.last else {
            throw FinancialQueueError.staleReview
        }
        let rows = try ScopedFinancialRows(in: context, budget: scope.budget)
        let local = rows.models(for: review.record)
        let dirty = local.filter(\.needsSync)
        guard dirty.count <= 1, dirty.allSatisfy({ model in
            current.pending.contains { $0.owns(model) }
        }) else { throw FinancialQueueError.ambiguousLocalChanges }

        switch resolution {
        case .acceptRemote:
            service.acceptRemote(remote, record: review.record, rows: rows, in: context,
                                 aliases: current.aliases, validMemberIds: current.validMemberIds)
            try context.save()
            try outbox.resolve(current, replacement: nil)
        case .reapplyLocal(let expected):
            guard expected > 0, remote.rowVersion == expected else { throw FinancialQueueError.staleReview }
            var replacement = FinancialMutation(
                record: review.record, intent: last.intent, version: last.capturedVersion,
                aliases: last.aliases, previousLocalID: last.mutationId
            )
            replacement.expectedRowVersion = expected
            try outbox.resolve(current, replacement: replacement)
            if let model = dirty.first, last.intent != .delete {
                model.lastMutationId = replacement.mutationId
                try context.save()
            }
        }
    }

    func deleteAllBudgetData(userScopeId: String, budgetScopeId: String? = nil) {
        enqueueSave {
                try await self.service.deleteAllBudgetData(userScopeId: userScopeId, budgetScopeId: budgetScopeId)
        }
    }

    func deleteAllBudgetDataNow(userScopeId: String, budgetScopeId: String? = nil) async throws {
        do {
            try await performSerializedMutation {
                try await self.service.deleteAllBudgetData(userScopeId: userScopeId, budgetScopeId: budgetScopeId)
            }
        } catch {
            markFailed(error, context: "Clearing cloud budget data")
            throw error
        }
    }

    private func enqueueSave(
        operation: @escaping () async throws -> Void,
        onSuccess: (() -> Void)? = nil
    ) {
#if DEBUG
        if SyntheticUITestScenario.isRequested {
            onSuccess?()
            return
        }
#endif
        let precedingMutation = pendingMutationTask
        let activeSync = activeFullSync?.task
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            if let activeSync {
                _ = try? await activeSync.value
            }
            await precedingMutation?.value
            guard let self else { return }
            defer { self.finishMutation(token: token) }
            if await self.runSave(operation) {
                onSuccess?()
            }
        }
        pendingMutationToken = token
        pendingMutationTask = task
    }

    private func finishMutation(token: UUID) {
        guard pendingMutationToken == token else { return }
        pendingMutationToken = nil
        pendingMutationTask = nil
    }

    private func performSerializedMutation<T>(
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        let precedingMutation = pendingMutationTask
        let activeSync = activeFullSync?.task

        return try await withCheckedThrowingContinuation { continuation in
            let token = UUID()
            let task = Task { @MainActor [weak self] in
                if let activeSync {
                    _ = try? await activeSync.value
                }
                await precedingMutation?.value
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                defer { self.finishMutation(token: token) }

                do {
                    let value = try await self.runWithRetry(operation)
                    self.markSynced()
                    continuation.resume(returning: value)
                } catch {
                    self.markFailed(error, context: "Saving cloud change")
                    continuation.resume(throwing: error)
                }
            }
            pendingMutationToken = token
            pendingMutationTask = task
        }
    }

    private func flushPendingCloudDeletions(for userScopeId: String, budgetScopeId: String) async throws {
        guard SharedDataSafetyGate.isEnabled else { return }
        let deletions = pendingCloudDeletions.filter {
            $0.userScopeId == userScopeId && $0.budgetScopeId == budgetScopeId
        }
        for deletion in deletions {
            switch deletion.entity {
            case .member:
                try await service.deleteMember(
                    id: deletion.recordId,
                    userScopeId: deletion.userScopeId,
                    budgetScopeId: deletion.budgetScopeId
                )
            case .membership:
                try await service.revokeMembership(
                    memberUserId: deletion.recordId,
                    userScopeId: deletion.userScopeId,
                    budgetScopeId: deletion.budgetScopeId
                )
            case .transaction, .settlement:
                throw SupabaseBudgetSyncError.unsafePendingDeletion
            }
            clearPendingCloudDeletion(deletion)
        }
    }

    static func resolvedPendingCloudDeletion(
        _ deletion: PendingCloudDeletion,
        acknowledgedRowVersion: Int64?
    ) -> PendingCloudDeletion? {
        switch deletion.entity {
        case .member, .membership:
            return deletion
        case .transaction, .settlement:
            guard let expectedRowVersion = acknowledgedRowVersion ?? deletion.expectedRowVersion,
                  let mutationId = deletion.mutationId else {
                return nil
            }
            return PendingCloudDeletion(
                entity: deletion.entity,
                recordId: deletion.recordId,
                userScopeId: deletion.userScopeId,
                budgetScopeId: deletion.budgetScopeId,
                expectedRowVersion: expectedRowVersion,
                mutationId: mutationId
            )
        }
    }

    private func recordPendingCloudDeletion(_ deletion: PendingCloudDeletion) {
        guard Self.resolvedPendingCloudDeletion(deletion, acknowledgedRowVersion: nil) != nil else {
            return
        }
        guard !pendingCloudDeletions.contains(deletion) else { return }
        pendingCloudDeletions.append(deletion)
        persistPendingCloudDeletions()
    }

    private func clearPendingCloudDeletion(_ deletion: PendingCloudDeletion) {
        pendingCloudDeletions.removeAll { $0 == deletion }
        persistPendingCloudDeletions()
    }

    private func persistPendingCloudDeletions() {
        guard let data = try? JSONEncoder().encode(pendingCloudDeletions) else { return }
        userDefaults.set(data, forKey: Self.pendingCloudDeletionsKey)
    }

    static func loadPendingCloudDeletions(
        from userDefaults: UserDefaults,
        key: String
    ) -> [PendingCloudDeletion] {
        let safetyVersionKey = key == Self.pendingCloudDeletionsKey
            ? Self.pendingCloudDeletionSafetyVersionKey
            : "\(key).safetyVersion"
        let storedSafetyVersion = userDefaults.integer(forKey: safetyVersionKey)

        // The pre-00B queue did not record why a transaction was deleted. The
        // old member-removal flow could therefore persist a transaction-only
        // prefix before it reached its member marker. Clear every pre-00B job
        // once on upgrade; a recoverable remote row may reappear, but unknown
        // legacy work can no longer permanently erase history.
        guard storedSafetyVersion >= Self.currentPendingCloudDeletionSafetyVersion else {
            userDefaults.removeObject(forKey: key)
            userDefaults.set(
                Self.currentPendingCloudDeletionSafetyVersion,
                forKey: safetyVersionKey
            )
            return []
        }

        guard let data = userDefaults.data(forKey: key),
              let deletions = try? JSONDecoder().decode([PendingCloudDeletion].self, from: data) else {
            return []
        }

        // PR 00B removes the legacy UI that queued member, membership, and
        // member-linked transaction deletions as one non-atomic batch. Those
        // legacy records have no origin metadata, so preserve data on upgrade:
        // if a scope contains either lifecycle deletion, discard the entire
        // pending batch for that scope instead of replaying a partial history
        // deletion. Standalone record deletions in other scopes stay queued.
        let unsafeScopeKeys = Set(
            deletions.compactMap { deletion -> String? in
                switch deletion.entity {
                case .member, .membership:
                    return deletion.scopeKey
                case .transaction, .settlement:
                    return nil
                }
            }
        )
        let sanitized = deletions.filter {
            !unsafeScopeKeys.contains($0.scopeKey) &&
                Self.resolvedPendingCloudDeletion($0, acknowledgedRowVersion: nil) != nil
        }
        if sanitized != deletions {
            if let sanitizedData = try? JSONEncoder().encode(sanitized) {
                userDefaults.set(sanitizedData, forKey: key)
            } else {
                userDefaults.removeObject(forKey: key)
            }
        }
        return sanitized
    }

    @discardableResult
    private func runSave(_ operation: @escaping () async throws -> Void) async -> Bool {
        do {
            try await runWithRetry(operation)
            markSynced()
            return true
        } catch {
            markFailed(error, context: "Saving cloud change")
            return false
        }
    }

    func recordSyncIssue(_ error: Error, context: String) {
        markFailed(error, context: context)
    }

    private func runWithRetry<T>(_ operation: @escaping () async throws -> T) async throws -> T {
        var attempt = 1

        while true {
            do {
                return try await operation()
            } catch {
                if error is CancellationError || !Self.isRetryable(error) || attempt >= maxRetryAttempts {
                    throw error
                }

                let delayNanoseconds = UInt64(pow(2.0, Double(attempt - 1)) * 500_000_000)
                try await Task.sleep(nanoseconds: delayNanoseconds)
                attempt += 1
            }
        }
    }

    static func isRetryable(_ error: Error) -> Bool {
        if error is FinancialQueueError { return false }
        guard let error = error as? SupabaseBudgetSyncError else { return true }
        switch error {
        case .idempotencyMismatch,
             .remoteDeleted,
             .mutationRecordNotFound,
             .invalidMemberReference,
             .memberReferenceForbidden,
             .financialWriteForbidden,
             .invalidLocalMoneyAmount,
             .sharedDataMutationConflict,
             .sharedDataSafetyDisabled,
             .unsafePendingDeletion,
             .sharedBudgetInvitesUnavailable,
             .sharedBudgetLeaveUnavailable:
            return false
        case .missingUser,
             .notBudgetOwner,
             .invalidCloudDate,
             .invalidCloudMoneyContract:
            return false
        case .incompleteCloudPage:
            return true
        }
    }

    private func markFailed(_ error: Error, context: String) {
        if error is CancellationError {
            return
        }

        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        guard !message.localizedCaseInsensitiveContains("cancelled"),
              !message.localizedCaseInsensitiveContains("canceled") else {
            return
        }

        let diagnostic = "\(context): \(message)"
        logger.error("\(diagnostic, privacy: .private)")
        lastDiagnosticMessage = diagnostic
        lastErrorMessage = message
    }

    private func friendlyMessage(for message: String) -> String {
        if message.localizedCaseInsensitiveContains("cancelled") ||
            message.localizedCaseInsensitiveContains("canceled") {
            return "Sync was stopped before it finished. Try again when you are ready."
        }

        if message.localizedCaseInsensitiveContains("changed on another device") {
            return "This shared record changed on another device. Refresh before trying again."
        }

        if message.localizedCaseInsensitiveContains("remote_deleted") ||
            message.localizedCaseInsensitiveContains("already deleted on another device") {
            return "This record was already deleted on another device. It was not recreated."
        }

        if message.localizedCaseInsensitiveContains("idempotency_mismatch") {
            return "This cloud retry did not match the original change and was not applied. Refresh before trying again."
        }

        if message.localizedCaseInsensitiveContains("shared-data safety writes") {
            return SharedDataSafetyGate.readOnlyMessage
        }

        if message.localizedCaseInsensitiveContains("pending deletion") {
            return "A pending deletion was held until its conflict metadata can be verified."
        }

        if message.localizedCaseInsensitiveContains("row-level security") {
            return "We couldn't save to this shared budget yet. Check your access or try syncing again."
        }

        if message.localizedCaseInsensitiveContains("ON CONFLICT DO UPDATE") ||
            message.localizedCaseInsensitiveContains("cannot affect row a second time") {
            return "We found duplicate local rows while syncing. Tap Retry Sync to clean them up and try again."
        }

        if Self.isMissingCloudTableMessage(message) {
            return "Cloud tables are not ready yet. Finish the Supabase setup, then sync again."
        }

        if message.localizedCaseInsensitiveContains("internet connection") ||
            message.localizedCaseInsensitiveContains("network") {
            return "We couldn't reach the cloud right now. Check your connection and try again."
        }

        return message
    }

    private static func isMissingCloudTableMessage(_ message: String) -> Bool {
        let normalized = message.lowercased()
        let knownCloudTableMention = [
            "budget_transactions",
            "budget_settlements",
            "budget_memberships",
            "budget_members",
            "budget_settings",
            "budgets",
            "budget_invites"
        ].contains { normalized.contains($0) }

        if normalized.contains("pgrst205") {
            return true
        }

        let explicitMissingTablePhrase = normalized.contains("could not find the table") ||
            normalized.contains("table") && normalized.contains("does not exist")
        let explicitMissingRelationPhrase = normalized.contains("relation") &&
            normalized.contains("does not exist")

        return knownCloudTableMention && (explicitMissingTablePhrase || explicitMissingRelationPhrase)
    }
}

private struct FullSyncRequest {
    let settings: BudgetSettings
    let shouldPushSettings: Bool
    let members: [BudgetMember]
    let shouldPushMembers: Bool
    let transactions: [Transaction]
    let settlements: [Settlement]
    let context: ModelContext
    let userScopeId: String
    let userEmail: String?
    let budgetScopeId: String?

    var scopeKey: String {
        "\(userScopeId)|\(budgetScopeId ?? userScopeId)"
    }
}

private struct ActiveFullSync {
    let token: UUID
    let scopeKey: String
    let task: Task<CloudBudgetSyncSummary, Error>
}

struct PendingCloudDeletion: Codable, Hashable {
    enum Entity: String, Codable {
        case member
        case membership
        case transaction
        case settlement
    }

    let entity: Entity
    let recordId: UUID
    let userScopeId: String
    let budgetScopeId: String
    let expectedRowVersion: Int64?
    let mutationId: UUID?

    init(
        entity: Entity,
        recordId: UUID,
        userScopeId: String,
        budgetScopeId: String,
        expectedRowVersion: Int64? = nil,
        mutationId: UUID? = nil
    ) {
        self.entity = entity
        self.recordId = recordId
        self.userScopeId = userScopeId
        self.budgetScopeId = budgetScopeId
        self.expectedRowVersion = expectedRowVersion
        self.mutationId = mutationId
    }

    fileprivate var scopeKey: String {
        "\(userScopeId)|\(budgetScopeId)"
    }
}

// SwiftData scopes financial rows by budget. RPCs and receipts additionally
// belong to the signed-in user, and transaction and settlement IDs may overlap.
struct FinancialScope: Codable, Hashable {
    let user: String
    let budget: String

    init(_ user: String, _ budget: String?) {
        self.user = UUID(uuidString: user)?.uuidString ?? user
        self.budget = UUID(uuidString: budget ?? user)?.uuidString ?? budget ?? user
    }
}

struct FinancialRecord: Codable, Hashable {
    enum Entity: String, Codable { case transaction, settlement }

    let scope: FinancialScope
    let entity: Entity
    let id: UUID
}

enum FinancialIntent: Codable, Equatable {
    case transaction(TransactionMutationPayload)
    case settlement(SettlementMutationPayload)
    case delete
}

enum FinancialConflictReason: String, Codable {
    case version, deleted, missing, idempotencyMismatch, memberUnavailable, permissionDenied

    init?(_ error: Error) {
        guard let error = error as? SupabaseBudgetSyncError else { return nil }
        switch error {
        case .sharedDataMutationConflict: self = .version
        case .remoteDeleted: self = .deleted
        case .mutationRecordNotFound: self = .missing
        case .idempotencyMismatch: self = .idempotencyMismatch
        case .memberReferenceForbidden, .invalidMemberReference: self = .memberUnavailable
        case .financialWriteForbidden: self = .permissionDenied
        default: return nil
        }
    }
}

struct FinancialMutation: Codable, Equatable {
    let record: FinancialRecord
    let mutationId: UUID
    let intent: FinancialIntent
    let capturedVersion: Int64
    let aliases: [UUID: UUID]?
    let previousLocalID: UUID?
    var expectedRowVersion: Int64
    var conflict: FinancialConflictReason?
    var acknowledgedVersion: Int64?

    init(
        record: FinancialRecord, mutationId: UUID = UUID(), intent: FinancialIntent, version: Int64?,
        aliases: [UUID: UUID]? = nil, previousLocalID: UUID? = nil
    ) {
        self.record = record
        self.mutationId = mutationId
        self.intent = intent
        self.aliases = aliases
        self.previousLocalID = previousLocalID
        capturedVersion = version ?? 0
        expectedRowVersion = version ?? 0
    }

    func owns(_ model: any LocalFinancialModel) -> Bool {
        guard model.financialID == record.id, model.ownerUserId == record.scope.budget,
              model.lastMutationId == mutationId || model.lastMutationId == nil ||
              model.lastMutationId == previousLocalID else { return false }
        let local = model.intent(aliases: aliases ?? [:])
        if case .transaction(let sent) = intent, case .transaction(let current) = local {
            return sent.comparable == current.comparable
        }
        return local == intent
    }
}

enum ReviewedRemoteState {
    case transaction(CloudTransactionRow)
    case settlement(CloudSettlementRow)
    case missing

    var rowVersion: Int64? {
        switch self {
        case .transaction(let row): return row.rowVersion
        case .settlement(let row): return row.rowVersion
        case .missing: return nil
        }
    }
}

struct FinancialConflict {
    let record: FinancialRecord
    let reason: FinancialConflictReason
    let pending: [FinancialMutation]
    // A fresh complete pull is required after launch before resolving.
    let remote: ReviewedRemoteState?
    fileprivate let observationID: UUID?
    fileprivate let aliases: [UUID: UUID]
    fileprivate let validMemberIds: Set<UUID>
}

enum FinancialConflictResolution {
    case acceptRemote
    // Explicitly replace the reviewed chain with its final local intent.
    case reapplyLocal(expectedRowVersion: Int64)
}

enum FinancialQueueError: LocalizedError {
    case unreadable, staleReview, ambiguousLocalChanges, invalidReceipt

    var errorDescription: String? {
        switch self {
        case .unreadable: return "Pending cloud changes could not be read. They have been kept on this device."
        case .staleReview: return "Refresh and review the latest changes before resolving this conflict."
        case .ambiguousLocalChanges: return "Multiple local changes need review before this record can sync."
        case .invalidReceipt: return "The cloud acknowledgement did not match the pending change."
        }
    }
}

protocol LocalFinancialModel: PersistentModel {
    static var financialEntity: FinancialRecord.Entity { get }
    var financialID: UUID { get }
    var ownerUserId: String { get }
    var rowVersion: Int64? { get set }
    var lastMutationId: UUID? { get set }
    var needsSync: Bool { get set }
    func validateForSync() throws
    func intent(aliases: [UUID: UUID]) -> FinancialIntent
}

extension Transaction: LocalFinancialModel {
    static var financialEntity: FinancialRecord.Entity { .transaction }
    var financialID: UUID { id }
    func intent(aliases: [UUID: UUID]) -> FinancialIntent {
        .transaction(TransactionMutationPayload(transaction: self, memberAliases: aliases))
    }
}

extension Settlement: LocalFinancialModel {
    static var financialEntity: FinancialRecord.Entity { .settlement }
    var financialID: UUID { id }
    func intent(aliases: [UUID: UUID]) -> FinancialIntent {
        .settlement(SettlementMutationPayload(settlement: self, memberAliases: aliases))
    }
}

@MainActor
struct ScopedFinancialRows {
    let transactions: [Transaction]
    let settlements: [Settlement]

    init(in context: ModelContext, budget: String) throws {
        transactions = try context.fetch(FetchDescriptor<Transaction>(
            predicate: #Predicate { $0.ownerUserId == budget }
        ))
        settlements = try context.fetch(FetchDescriptor<Settlement>(
            predicate: #Predicate { $0.ownerUserId == budget }
        ))
    }

    func models(for record: FinancialRecord) -> [any LocalFinancialModel] {
        switch record.entity {
        case .transaction: return transactions.filter { $0.id == record.id }
        case .settlement: return settlements.filter { $0.id == record.id }
        }
    }
}

// One ordered journal for both direct saves and full-sync recovery. Never
// reconstruct an attempted RPC from a pull or from a subsequently edited model.
@MainActor
final class FinancialOutbox {
    static let storageKey = "budgetmate.financialMutations.v1"
    private let defaults: UserDefaults
    private(set) var jobs: [FinancialMutation] = []
    private(set) var unreadable = false
    private struct Observation {
        let id = UUID()
        let remote: ReviewedRemoteState
        let aliases: [UUID: UUID]
        let validMemberIds: Set<UUID>
    }
    private var observations: [FinancialRecord: Observation] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            do {
                jobs = try JSONDecoder().decode([FinancialMutation].self, from: data)
            } catch {
                // Leave an unrecognized journal intact. Recreating requests
                // from SwiftData here could bypass a held conflict.
                unreadable = true
            }
        }
    }

    private func commit(_ updated: [FinancialMutation]) throws {
        guard !unreadable else { throw FinancialQueueError.unreadable }
        let data = try JSONEncoder().encode(updated)
        defaults.set(data, forKey: Self.storageKey)
        jobs = updated
    }

    func importDeletions(_ deletions: [PendingCloudDeletion]) throws {
        var updated = jobs
        for deletion in deletions {
            let entity: FinancialRecord.Entity
            switch deletion.entity {
            case .transaction: entity = .transaction
            case .settlement: entity = .settlement
            case .member, .membership: continue
            }
            guard let id = deletion.mutationId, let version = deletion.expectedRowVersion else {
                throw SupabaseBudgetSyncError.unsafePendingDeletion
            }
            let record = FinancialRecord(
                scope: FinancialScope(deletion.userScopeId, deletion.budgetScopeId),
                entity: entity, id: deletion.recordId
            )
            if !updated.contains(where: { $0.record == record && $0.mutationId == id }) {
                updated.append(FinancialMutation(record: record, mutationId: id, intent: .delete, version: version))
            }
        }
        if updated != jobs { try commit(updated) }
    }

    func conflicts(in scope: FinancialScope) -> [FinancialConflict] {
        jobs.compactMap { job in
            guard job.record.scope == scope, let reason = job.conflict else { return nil }
            let observation = observations[job.record]
            return FinancialConflict(
                record: job.record, reason: reason,
                pending: jobs.filter { $0.record == job.record },
                remote: observation?.remote, observationID: observation?.id,
                aliases: observation?.aliases ?? [:], validMemberIds: observation?.validMemberIds ?? []
            )
        }
    }

    func observe(
        scope: FinancialScope,
        transactions: [CloudTransactionRow],
        settlements: [CloudSettlementRow],
        aliases: [UUID: UUID],
        validMemberIds: Set<UUID>
    ) {
        for job in jobs where job.record.scope == scope && job.conflict != nil {
            let remote: ReviewedRemoteState
            switch job.record.entity {
            case .transaction:
                remote = transactions.first { $0.id == job.record.id }.map(ReviewedRemoteState.transaction) ?? .missing
            case .settlement:
                remote = settlements.first { $0.id == job.record.id }.map(ReviewedRemoteState.settlement) ?? .missing
            }
            observations[job.record] = Observation(remote: remote, aliases: aliases, validMemberIds: validMemberIds)
        }
    }

    func resolve(_ review: FinancialConflict, replacement: FinancialMutation?) throws {
        var updated = jobs.filter { $0.record != review.record }
        if let replacement { updated.append(replacement) }
        try commit(updated)
        observations.removeValue(forKey: review.record)
    }

    func append(_ job: FinancialMutation) throws {
        var updated = jobs
        var next = job
        if let index = updated.lastIndex(where: { $0.record == job.record }),
           let version = updated[index].acknowledgedVersion {
            Self.advance(&next, after: updated[index], version: version)
            updated.remove(at: index)
        }
        updated.append(next)
        try commit(updated)
    }

    // Only the immediate, still-unsent successor can inherit a receipt.
    // capturedVersion stays fixed through a chain of edits made offline.
    private static func advance(_ next: inout FinancialMutation, after previous: FinancialMutation, version: Int64) {
        guard previous.intent != .delete,
              next.capturedVersion == previous.capturedVersion ||
              next.capturedVersion == previous.expectedRowVersion else { return }
        next.expectedRowVersion = version
    }

    func stage<Model: LocalFinancialModel>(
        _ rows: [Model], scope: FinancialScope, aliases: [UUID: UUID], excluding excluded: Set<UUID>
    ) throws -> Set<UUID> {
        guard !unreadable else { throw FinancialQueueError.unreadable }
        let groups = Dictionary(grouping: rows.filter(\.needsSync), by: \.financialID)
        var held = excluded
        var updated = jobs
        for (id, models) in groups {
            let record = FinancialRecord(scope: scope, entity: Model.financialEntity, id: id)
            guard models.count == 1, let model = models.first else {
                held.insert(id)
                continue
            }
            // SwiftData has no user column within a shared budget. Don't
            // adopt a different account's queued edit on account switch.
            guard !held.contains(id), !jobs.contains(where: {
                $0.record.scope.budget == scope.budget && $0.record.entity == record.entity && $0.record.id == id
            }) else { continue }
            try model.validateForSync()
            updated.append(FinancialMutation(
                record: record, mutationId: model.lastMutationId ?? UUID(),
                intent: model.intent(aliases: aliases), version: model.rowVersion,
                aliases: aliases.isEmpty ? nil : aliases
            ))
        }
        if updated != jobs { try commit(updated) }
        return held
    }

    @discardableResult
    func send(_ job: FinancialMutation, via service: SupabaseBudgetSyncService) async throws -> Int64? {
        guard service.financialWritesEnabled else { return nil }
        guard let head = jobs.first(where: { $0.record == job.record }),
              head.mutationId == job.mutationId, head.conflict == nil else { return nil }
        if let version = head.acknowledgedVersion { return version }
        guard head.intent != .delete || head.expectedRowVersion > 0 else {
            throw SupabaseBudgetSyncError.unsafePendingDeletion
        }

        let receipt: SharedDataSafetyMutationResult
        do {
            receipt = try await service.submit(head)
        } catch {
            guard let reason = FinancialConflictReason(error) else { throw error }
            if let index = jobs.firstIndex(of: head) {
                var updated = jobs
                updated[index].conflict = reason
                try commit(updated)
            }
            return nil
        }

        guard receipt.recordId == head.record.id, receipt.deleted == (head.intent == .delete),
              head.expectedRowVersion >= 0, head.expectedRowVersion < Int64.max,
              receipt.rowVersion == head.expectedRowVersion + 1 else {
            throw FinancialQueueError.invalidReceipt
        }
        guard let index = jobs.firstIndex(of: head) else { return nil }
        var updated = jobs
        if let successor = updated.indices.first(where: { $0 > index && updated[$0].record == head.record }) {
            Self.advance(&updated[successor], after: head, version: receipt.rowVersion)
            updated.remove(at: index)
            try commit(updated)
            return nil
        }
        // Keep the receipt until SwiftData has saved. After a crash or a
        // failed final read we can finish locally without issuing another RPC.
        updated[index].acknowledgedVersion = receipt.rowVersion
        try commit(updated)
        return receipt.rowVersion
    }

    func retire(_ receipts: [FinancialMutation]) throws {
        guard !receipts.isEmpty else { return }
        try commit(jobs.filter { !receipts.contains($0) })
    }
}
