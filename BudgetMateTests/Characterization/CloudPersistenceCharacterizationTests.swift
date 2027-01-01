import Foundation
import SwiftData
import XCTest
@testable import BudgetMate

@MainActor
final class CloudPersistenceCharacterizationTests: XCTestCase {
    func testCloudSettingsAndMemberRowsRoundTripWithoutABackend() throws {
        let settingsData = try JSONEncoder().encode(BudgetMateTestFixtures.cloudSettingsRow)
        let decodedSettings = try JSONDecoder().decode(CloudBudgetSettingsRow.self, from: settingsData)
        let settings = decodedSettings.makeSettings()

        XCTAssertEqual(decodedSettings.userId, BudgetMateTestFixtures.aliceUserID)
        XCTAssertEqual(decodedSettings.budgetId, BudgetMateTestFixtures.sharedBudgetID)
        XCTAssertEqual(settings.currencyCode, BudgetMateTestFixtures.settings.currencyCode)
        XCTAssertEqual(settings.categoryBudgets, BudgetMateTestFixtures.settings.categoryBudgets)

        let memberData = try JSONEncoder().encode(BudgetMateTestFixtures.cloudMemberRow)
        let decodedMember = try JSONDecoder().decode(CloudBudgetMemberRow.self, from: memberData)
        try decodedMember.validateDates()
        let member = decodedMember.makeMember()

        XCTAssertEqual(member.id, BudgetMateTestFixtures.bob.id)
        XCTAssertEqual(member.email, "bob@example.com")
        XCTAssertEqual(member.inviteStatus, .active)
    }

    func testCloudTransactionRowPreservesSplitPayloadAndCanBeAppliedIdempotently() throws {
        let row = BudgetMateTestFixtures.cloudTransactionRow
        let data = try JSONEncoder().encode(row)
        let decoded = try JSONDecoder().decode(CloudTransactionRow.self, from: data)
        try decoded.validateDates(rolloutEnabled: false)

        let local = decoded.makeTransaction(
            ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            validMemberIds: [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID],
            rolloutEnabled: false
        )
        local.splits = decoded.splits.map {
            TransactionSplit(
                id: $0.id,
                memberId: $0.memberId,
                amount: $0.amount,
                transaction: local
            )
        }

        XCTAssertEqual(decoded.splits.count, 2)
        XCTAssertEqual(decoded.splits.map(\.amount).reduce(0, +), decoded.amount, accuracy: 0.001)
        XCTAssertTrue(
            decoded.matches(
                local,
                ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
                memberAliases: [:],
                validMemberIds: [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID],
                rolloutEnabled: false
            )
        )
        XCTAssertTrue(decoded.splitsMatch(local, memberAliases: [:], rolloutEnabled: false))
    }

    func testCloudSettlementRowRoundTripsAndKeepsBusinessDateCompatibilityField() throws {
        let row = BudgetMateTestFixtures.cloudSettlementRow
        let data = try JSONEncoder().encode(row)
        let decoded = try JSONDecoder().decode(CloudSettlementRow.self, from: data)
        try decoded.validateDate()

        let local = decoded.makeSettlement(ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString)

        XCTAssertEqual(decoded.id, BudgetMateTestFixtures.settlementID)
        XCTAssertEqual(decoded.occurredOn?.count, 10)
        XCTAssertTrue(
            decoded.matches(
                local,
                ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
                memberAliases: [:]
            )
        )
    }

    func testGateOffCloudAmountEditsClearStaleExactMoney() throws {
        let transaction = BudgetMateTestFixtures.expense(amount: 100)
        transaction.amountMinorUnits = 10_000
        transaction.currencyCode = "USD"
        let transactionRow = CloudTransactionRow(
            transaction: BudgetMateTestFixtures.expense(amount: 101),
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: false
        )

        transactionRow.apply(
            to: transaction,
            ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            rolloutEnabled: false
        )

        XCTAssertEqual(transaction.amount, 101)
        XCTAssertNil(transaction.amountMinorUnits)
        XCTAssertNil(transaction.currencyCode)

        let settlement = BudgetMateTestFixtures.settlement(amount: 20)
        settlement.amountMinorUnits = 2_000
        settlement.currencyCode = "USD"
        let settlementRow = CloudSettlementRow(
            settlement: BudgetMateTestFixtures.settlement(amount: 21),
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: false
        )

        settlementRow.apply(
            to: settlement,
            ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            rolloutEnabled: false
        )

        XCTAssertEqual(settlement.amount, 21)
        XCTAssertNil(settlement.amountMinorUnits)
        XCTAssertNil(settlement.currencyCode)
    }

    func testCloudPaginationUsesReturnedCountWhenServerCapsPagesBelowRequestedSize() async throws {
        let rows = (0..<1_001).map { _ in UUID() }
        let fetched = try await SupabaseBudgetSyncService.fetchAllPages { afterID in
            let start = afterID.flatMap { rows.firstIndex(of: $0).map { $0 + 1 } } ?? 0
            let page = Array(rows[start..<min(start + 100, rows.count)])
            return (page, rows.count - start, page.last)
        }

        XCTAssertEqual(fetched, rows)
    }

    func testCloudKeysetPaginationSurvivesAnEqualCountInsertAndDelete() async throws {
        var rows = (0..<1_002).map { _ in UUID() }
        let deletedID = rows[50]
        let insertedID = UUID()
        var firstPage = true

        let fetched = try await SupabaseBudgetSyncService.fetchAllPages { afterID in
            if firstPage {
                firstPage = false
            } else if rows.contains(deletedID) {
                rows.removeAll { $0 == deletedID }
                rows.insert(insertedID, at: rows.count - 1)
            }
            let start = afterID.flatMap { rows.firstIndex(of: $0).map { $0 + 1 } } ?? 0
            let page = Array(rows[start..<min(start + 100, rows.count)])
            return (page, rows.count - start, page.last)
        }

        // The already-consumed deleted row may remain in this non-atomic pass;
        // every untouched row and the tail insertion must still be present.
        XCTAssertEqual(fetched.count, 1_003)
        for id in rows {
            XCTAssertTrue(fetched.contains(id))
        }
        XCTAssertTrue(fetched.contains(deletedID))
        XCTAssertTrue(fetched.contains(insertedID))
        XCTAssertEqual(Set(fetched).count, 1_003)
    }

    func testCloudPaginationFailsClosedWhenALaterPageErrors() async {
        do {
            let rows = (0..<1_001).map { _ in UUID() }
            _ = try await SupabaseBudgetSyncService.fetchAllPages { afterID in
                if afterID == nil {
                    return (Array(rows[0..<100]), 1_001, rows[99])
                }
                throw SupabaseBudgetSyncError.invalidCloudDate("page unavailable")
            }
            XCTFail("Expected the partial cloud read to fail")
        } catch {
            guard let syncError = error as? SupabaseBudgetSyncError,
                  case .invalidCloudDate("page unavailable") = syncError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testCloudPaginationFailsClosedWhenCountIsSmallerThanReturnedRowsOrMissing() async {
        do {
            _ = try await SupabaseBudgetSyncService.fetchAllPages { afterID in
                let page = Array((0..<100).map { _ in UUID() })
                return (page, afterID == nil ? 99 : 99, page.last)
            }
            XCTFail("Expected a short count to fail")
        } catch {
            guard let syncError = error as? SupabaseBudgetSyncError,
                  case .incompleteCloudPage = syncError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        do {
            _ = try await SupabaseBudgetSyncService.fetchAllPages { _ in
                (Array((0..<100).map { _ in UUID() }), nil, nil)
            }
            XCTFail("Expected missing counts to fail")
        } catch {
            guard let syncError = error as? SupabaseBudgetSyncError,
                  case .incompleteCloudPage = syncError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testPendingCloudDeletionEncodingAndRestorationAreStable() throws {
        let expected = PendingCloudDeletion(
            entity: .transaction,
            recordId: BudgetMateTestFixtures.equalSplitTransactionID,
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            expectedRowVersion: 4,
            mutationId: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaa0001")!
        )
        let encoded = try JSONEncoder().encode([expected])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        let first = try XCTUnwrap(object.first)

        XCTAssertEqual(first["entity"] as? String, "transaction")
        XCTAssertEqual(first["recordId"] as? String, expected.recordId.uuidString)
        XCTAssertEqual(first["userScopeId"] as? String, expected.userScopeId)
        XCTAssertEqual(first["budgetScopeId"] as? String, expected.budgetScopeId)

        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        defaults.set(encoded, forKey: CloudSyncStore.pendingCloudDeletionsKey)
        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )

        XCTAssertEqual(restored, [expected])
    }

    func testLegacyFinancialPendingDeletionsWithoutRowVersionsAreSanitized() throws {
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        let invalidTransaction = PendingCloudDeletion(
            entity: .transaction,
            recordId: BudgetMateTestFixtures.expenseTransactionID,
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            mutationId: UUID()
        )
        let validSettlement = PendingCloudDeletion(
            entity: .settlement,
            recordId: BudgetMateTestFixtures.settlementID,
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            expectedRowVersion: 3,
            mutationId: UUID()
        )
        defaults.set(
            try JSONEncoder().encode([invalidTransaction, validSettlement]),
            forKey: CloudSyncStore.pendingCloudDeletionsKey
        )

        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )

        XCTAssertEqual(restored, [validSettlement])
        let persistedData = try XCTUnwrap(
            defaults.data(forKey: CloudSyncStore.pendingCloudDeletionsKey)
        )
        XCTAssertEqual(
            try JSONDecoder().decode([PendingCloudDeletion].self, from: persistedData),
            [validSettlement]
        )
    }

    func testFinancialDeletionWaitsForFirstAcknowledgementBeforeBecomingDurable() {
        let deletion = PendingCloudDeletion(
            entity: .transaction,
            recordId: BudgetMateTestFixtures.expenseTransactionID,
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            mutationId: UUID()
        )

        XCTAssertNil(
            CloudSyncStore.resolvedPendingCloudDeletion(
                deletion,
                acknowledgedRowVersion: nil
            )
        )

        let resolved = CloudSyncStore.resolvedPendingCloudDeletion(
            deletion,
            acknowledgedRowVersion: 1
        )
        XCTAssertEqual(resolved?.expectedRowVersion, 1)
        XCTAssertEqual(resolved?.mutationId, deletion.mutationId)
    }

    func testDeleteBeforeFirstCloudAcknowledgementDoesNotPersistAnUnsafeDeletion() {
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        let store = CloudSyncStore(userDefaults: defaults)

        store.deleteTransaction(
            BudgetMateTestFixtures.expense(),
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString
        )
        store.deleteSettlement(
            BudgetMateTestFixtures.settlement(),
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString
        )

        XCTAssertNil(defaults.data(forKey: CloudSyncStore.pendingCloudDeletionsKey))
    }

    func testCloudValidationErrorsAreNonRetryable() {
        let errors: [SupabaseBudgetSyncError] = [
            .missingUser,
            .notBudgetOwner,
            .invalidCloudDate("bad date"),
            .invalidCloudMoneyContract
        ]

        for error in errors {
            XCTAssertFalse(CloudSyncStore.isRetryable(error), "Unexpected retry classification for \(error)")
        }
        XCTAssertTrue(CloudSyncStore.isRetryable(SupabaseBudgetSyncError.incompleteCloudPage))
    }

    func testNewFullSyncScopeClearsPriorStatusButSameScopeDoesNot() {
        let store = CloudSyncStore(userDefaults: BudgetMateTestFixtures.isolatedDefaults())
        store.activateFullSyncScope(userScopeId: "user-a", budgetScopeId: "budget-a")
        store.markSynced()
        store.recordSyncIssue(SupabaseBudgetSyncError.invalidCloudDate("old"), context: "old scope")

        store.activateFullSyncScope(userScopeId: "user-a", budgetScopeId: "budget-a")
        XCTAssertNotNil(store.lastErrorMessage)
        XCTAssertNotNil(store.lastSyncedAt)

        store.activateFullSyncScope(userScopeId: "user-a", budgetScopeId: "budget-b")
        XCTAssertNil(store.lastErrorMessage)
        XCTAssertNil(store.lastDiagnosticMessage)
        XCTAssertNil(store.lastSyncedAt)
    }

    func testGateCPendingDeletionPreservesExpectedVersionAndMutationID() throws {
        let mutationId = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaa0010")!
        let expected = PendingCloudDeletion(
            entity: .settlement,
            recordId: BudgetMateTestFixtures.settlementID,
            userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            expectedRowVersion: 7,
            mutationId: mutationId
        )
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        defaults.set(
            try JSONEncoder().encode([expected]),
            forKey: CloudSyncStore.pendingCloudDeletionsKey
        )

        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )
        XCTAssertEqual(restored, [expected])
        XCTAssertEqual(restored.first?.expectedRowVersion, 7)
        XCTAssertEqual(restored.first?.mutationId, mutationId)
    }

    func testLegacyDirtyRowsReceiveStableMutationIDsBeforeAnyRPC() {
        let transaction = BudgetMateTestFixtures.expense()
        let settlement = BudgetMateTestFixtures.settlement()
        transaction.needsSync = true
        settlement.needsSync = true

        XCTAssertTrue(
            SupabaseBudgetSyncService.shouldDeferFinancialWrites(
                transactions: [transaction],
                settlements: [settlement],
                gateEnabled: false
            )
        )
        XCTAssertTrue(
            SupabaseBudgetSyncService.prepareMutationIDs(
                transactions: [transaction],
                settlements: [settlement]
            )
        )
        let transactionMutationID = transaction.lastMutationId
        let settlementMutationID = settlement.lastMutationId
        XCTAssertNotNil(transactionMutationID)
        XCTAssertNotNil(settlementMutationID)

        XCTAssertFalse(
            SupabaseBudgetSyncService.prepareMutationIDs(
                transactions: [transaction],
                settlements: [settlement]
            )
        )
        XCTAssertEqual(transaction.lastMutationId, transactionMutationID)
        XCTAssertEqual(settlement.lastMutationId, settlementMutationID)
    }

    func testCorruptPendingCloudDeletionDataRestoresAsEmpty() {
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        defaults.set(Data("not-json".utf8), forKey: CloudSyncStore.pendingCloudDeletionsKey)

        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )

        XCTAssertTrue(restored.isEmpty)
    }

    func testLegacyMemberRemovalBatchIsDiscardedBeforeItCanReplay() throws {
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        let sharedScope = BudgetMateTestFixtures.sharedBudgetID.uuidString
        let personalScope = BudgetMateTestFixtures.personalBudgetID.uuidString
        let userScope = BudgetMateTestFixtures.aliceUserID.uuidString
        let legacyBatch = [
            PendingCloudDeletion(
                entity: .transaction,
                recordId: BudgetMateTestFixtures.expenseTransactionID,
                userScopeId: userScope,
                budgetScopeId: sharedScope
            ),
            PendingCloudDeletion(
                entity: .member,
                recordId: BudgetMateTestFixtures.bobMemberID,
                userScopeId: userScope,
                budgetScopeId: sharedScope
            ),
            PendingCloudDeletion(
                entity: .membership,
                recordId: BudgetMateTestFixtures.bobUserID,
                userScopeId: userScope,
                budgetScopeId: sharedScope
            ),
            PendingCloudDeletion(
                entity: .transaction,
                recordId: BudgetMateTestFixtures.incomeTransactionID,
                userScopeId: userScope,
                budgetScopeId: personalScope
            )
        ]
        defaults.set(
            try JSONEncoder().encode(legacyBatch),
            forKey: CloudSyncStore.pendingCloudDeletionsKey
        )

        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )

        XCTAssertTrue(restored.isEmpty)
        let persistedData = try XCTUnwrap(
            defaults.data(forKey: CloudSyncStore.pendingCloudDeletionsKey)
        )
        XCTAssertEqual(
            try JSONDecoder().decode([PendingCloudDeletion].self, from: persistedData),
            restored
        )
    }

    func testLegacyMembershipOnlyBatchAlsoBlocksSameScopeReplay() throws {
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        defaults.set(
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
            forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey
        )
        let sharedScope = BudgetMateTestFixtures.sharedBudgetID.uuidString
        let userScope = BudgetMateTestFixtures.aliceUserID.uuidString
        let legacyBatch = [
            PendingCloudDeletion(
                entity: .settlement,
                recordId: BudgetMateTestFixtures.settlementID,
                userScopeId: userScope,
                budgetScopeId: sharedScope
            ),
            PendingCloudDeletion(
                entity: .membership,
                recordId: BudgetMateTestFixtures.bobUserID,
                userScopeId: userScope,
                budgetScopeId: sharedScope
            )
        ]
        defaults.set(
            try JSONEncoder().encode(legacyBatch),
            forKey: CloudSyncStore.pendingCloudDeletionsKey
        )

        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )

        XCTAssertTrue(restored.isEmpty)
    }

    func testPreGuardrailTransactionOnlyPrefixIsDiscardedOnUpgrade() throws {
        let defaults = BudgetMateTestFixtures.isolatedDefaults()
        let legacyTransactionOnlyPrefix = [
            PendingCloudDeletion(
                entity: .transaction,
                recordId: BudgetMateTestFixtures.expenseTransactionID,
                userScopeId: BudgetMateTestFixtures.aliceUserID.uuidString,
                budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString
            )
        ]
        defaults.set(
            try JSONEncoder().encode(legacyTransactionOnlyPrefix),
            forKey: CloudSyncStore.pendingCloudDeletionsKey
        )

        let restored = CloudSyncStore.loadPendingCloudDeletions(
            from: defaults,
            key: CloudSyncStore.pendingCloudDeletionsKey
        )

        XCTAssertTrue(restored.isEmpty)
        XCTAssertNil(defaults.data(forKey: CloudSyncStore.pendingCloudDeletionsKey))
        XCTAssertEqual(
            defaults.integer(forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey),
            CloudSyncStore.currentPendingCloudDeletionSafetyVersion
        )
    }

    func testDisabledMoneyServerBridgeOmitsAdditiveWrites() throws {
        let transaction = BudgetMateTestFixtures.equalSplitExpense()
        transaction.amountMinorUnits = 10_000
        transaction.currencyCode = "USD"
        for split in transaction.splits {
            split.amountMinorUnits = 5_000
            split.currencyCode = "USD"
        }
        let transactionRow = CloudTransactionRow(
            transaction: transaction,
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: false
        )
        let transactionObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(transactionRow)
            ) as? [String: Any]
        )
        XCTAssertNil(transactionObject["amount_minor_units"])
        XCTAssertNil(transactionObject["currency_code"])
        XCTAssertNil(transactionObject["splits_minor_units"])

        var exactSettings = BudgetMateTestFixtures.settings
        exactSettings.categoryBudgetsMinorUnits = [
            TransactionCategory.groceries.rawValue: 40_000,
            TransactionCategory.restaurant.rawValue: 25_000
        ]
        exactSettings.categoryVisibility = [
            TransactionCategory.groceries.rawValue: .visible,
            TransactionCategory.restaurant.rawValue: .visible
        ]
        let settingsRow = CloudBudgetSettingsRow(
            settings: exactSettings,
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: false
        )
        let settingsObject = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(settingsRow)
            ) as? [String: Any]
        )
        XCTAssertNil(settingsObject["category_budgets_minor_units"])
        XCTAssertNil(settingsObject["category_visibility"])
    }

    func testGateCConfigurationDefaultsDisabledAndPreservesPendingWrites() {
        let configuration = GateCClientRolloutConfiguration(values: [:])
        XCTAssertEqual(configuration.state, .disabled)
        XCTAssertFalse(configuration.isEnabled)
        XCTAssertFalse(SharedDataSafetyGate.isEnabled(configuration: configuration))
        XCTAssertFalse(MoneyServerBridgeRollout.isEnabled(configuration: configuration))
        XCTAssertTrue(configuration.disabledMessage.localizedCaseInsensitiveContains("temporarily unavailable"))

        let transaction = BudgetMateTestFixtures.expense()
        let settlement = BudgetMateTestFixtures.settlement()
        transaction.needsSync = true
        settlement.needsSync = true

        XCTAssertTrue(
            SupabaseBudgetSyncService.shouldDeferFinancialWrites(
                transactions: [transaction],
                settlements: [settlement],
                gateEnabled: configuration.isEnabled
            )
        )
        XCTAssertTrue(transaction.needsSync)
        XCTAssertTrue(settlement.needsSync)
    }

    func testGateCConfigurationEnablesBothGatesOnlyAfterServerReadiness() {
        let configuration = GateCClientRolloutConfiguration(values: [
            GateCClientRolloutConfiguration.serverReadyKey: "YES",
            GateCClientRolloutConfiguration.sharedDataSafetyKey: "YES",
            GateCClientRolloutConfiguration.moneyServerBridgeKey: "YES"
        ])

        XCTAssertEqual(configuration.state, .enabled)
        XCTAssertTrue(configuration.isEnabled)
        XCTAssertTrue(SharedDataSafetyGate.isEnabled(configuration: configuration))
        XCTAssertTrue(MoneyServerBridgeRollout.isEnabled(configuration: configuration))
        XCTAssertFalse(
            SupabaseBudgetSyncService.shouldDeferFinancialWrites(
                transactions: [BudgetMateTestFixtures.expense()],
                settlements: [],
                gateEnabled: configuration.isEnabled
            )
        )
    }

    func testGateCConfigurationFailsClosedForInconsistentOrInvalidConfiguration() {
        let inconsistent = GateCClientRolloutConfiguration(values: [
            GateCClientRolloutConfiguration.serverReadyKey: "YES",
            GateCClientRolloutConfiguration.sharedDataSafetyKey: "YES",
            GateCClientRolloutConfiguration.moneyServerBridgeKey: "NO"
        ])
        let serverNotReady = GateCClientRolloutConfiguration(values: [
            GateCClientRolloutConfiguration.serverReadyKey: "NO",
            GateCClientRolloutConfiguration.sharedDataSafetyKey: "YES",
            GateCClientRolloutConfiguration.moneyServerBridgeKey: "YES"
        ])
        let invalid = GateCClientRolloutConfiguration(values: [
            GateCClientRolloutConfiguration.serverReadyKey: "YES",
            GateCClientRolloutConfiguration.sharedDataSafetyKey: "true",
            GateCClientRolloutConfiguration.moneyServerBridgeKey: "YES"
        ])

        for configuration in [inconsistent, serverNotReady, invalid] {
            XCTAssertEqual(configuration.state, .inconsistent)
            XCTAssertFalse(configuration.isEnabled)
            XCTAssertFalse(SharedDataSafetyGate.isEnabled(configuration: configuration))
            XCTAssertFalse(MoneyServerBridgeRollout.isEnabled(configuration: configuration))
            XCTAssertTrue(configuration.disabledMessage.localizedCaseInsensitiveContains("configuration is incomplete"))
        }
    }

    func testSharedDataSafetyRPCSelectionUsesTheDedicatedMutationEndpoints() {
        XCTAssertEqual(SharedDataSafetyMutationRPC.transaction.name, "mutate_budget_transaction")
        XCTAssertEqual(SharedDataSafetyMutationRPC.settlement.name, "mutate_budget_settlement")
    }

    func testEnabledMoneyServerBridgeDualFieldsRoundTripWithoutChangingLegacyValues() throws {
        let transaction = BudgetMateTestFixtures.equalSplitExpense()
        transaction.amountMinorUnits = 10_000
        transaction.currencyCode = "USD"
        for split in transaction.splits {
            split.amountMinorUnits = 5_000
            split.currencyCode = "USD"
        }
        let row = CloudTransactionRow(
            transaction: transaction,
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: true
        )
        let data = try JSONEncoder().encode(row)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual((object["amount_minor_units"] as? NSNumber)?.int64Value, 10_000)
        XCTAssertEqual(object["currency_code"] as? String, "USD")
        XCTAssertEqual((object["splits_minor_units"] as? [[String: Any]])?.count, 2)

        let decoded = try JSONDecoder().decode(CloudTransactionRow.self, from: data)
        try decoded.validateDates(rolloutEnabled: true)
        let local = decoded.makeTransaction(
            ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            rolloutEnabled: true
        )
        XCTAssertEqual(local.amount, transaction.amount)
        XCTAssertEqual(local.amountMinorUnits, 10_000)
        XCTAssertEqual(local.currencyCode, "USD")

        var settings = BudgetMateTestFixtures.settings
        settings.categoryBudgetsMinorUnits = [
            TransactionCategory.groceries.rawValue: 40_000,
            TransactionCategory.restaurant.rawValue: 25_000
        ]
        settings.categoryVisibility = [
            TransactionCategory.groceries.rawValue: .visible,
            TransactionCategory.restaurant.rawValue: .visible
        ]
        let settingsRow = CloudBudgetSettingsRow(
            settings: settings,
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: true
        )
        let settingsData = try JSONEncoder().encode(settingsRow)
        let decodedSettings = try JSONDecoder().decode(
            CloudBudgetSettingsRow.self,
            from: settingsData
        )
        try decodedSettings.validateMoneyContract(rolloutEnabled: true)
        XCTAssertEqual(
            decodedSettings.makeSettings(
                rolloutEnabled: true
            ).categoryBudgetsMinorUnits,
            settings.categoryBudgetsMinorUnits
        )

        let settlement = BudgetMateTestFixtures.settlement(amount: 20)
        settlement.amountMinorUnits = 2_000
        settlement.currencyCode = "USD"
        let settlementRow = CloudSettlementRow(
            settlement: settlement,
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: true
        )
        let settlementData = try JSONEncoder().encode(settlementRow)
        let decodedSettlement = try JSONDecoder().decode(
            CloudSettlementRow.self,
            from: settlementData
        )
        try decodedSettlement.validateDate(rolloutEnabled: true)
        XCTAssertEqual(
            decodedSettlement.makeSettlement(
                ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
                rolloutEnabled: true
            ).amountMinorUnits,
            2_000
        )
    }

    func testTransactionMutationPayloadCanonicalizesLegacyAmountFromExactMoney() throws {
        let transaction = BudgetMateTestFixtures.expense(amount: 12.345)
        transaction.amountMinorUnits = 1_235
        transaction.currencyCode = "CAD"

        let payload = TransactionMutationPayload(transaction: transaction)
        let encodedPayload = try JSONEncoder().encode(payload)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedPayload) as? [String: Any]
        )

        XCTAssertEqual((object["amount"] as? NSNumber)?.doubleValue ?? 0, 12.35, accuracy: 0.000_001)
        XCTAssertEqual((object["amount_minor_units"] as? NSNumber)?.int64Value, 1_235)
        XCTAssertEqual(object["currency_code"] as? String, "CAD")
    }

    func testTransactionMutationPayloadRoundsLegacyOnlyAmountToServerPrecision() throws {
        let transaction = BudgetMateTestFixtures.expense(amount: 12.345)
        transaction.amountMinorUnits = nil
        transaction.currencyCode = nil

        let payload = TransactionMutationPayload(transaction: transaction)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        )

        XCTAssertEqual((object["amount"] as? NSNumber)?.doubleValue ?? 0, 12.35, accuracy: 0.000_001)
        XCTAssertNil(object["amount_minor_units"])
        XCTAssertNil(object["currency_code"])
    }

    func testTransactionMutationPayloadRepairsStaleZeroExactAmountAndSplit() throws {
        let transaction = BudgetMateTestFixtures.expense(amount: 22.58)
        transaction.amountMinorUnits = 0
        transaction.currencyCode = "CAD"
        let split = TransactionSplit(
            memberId: BudgetMateTestFixtures.aliceMemberID,
            amount: 22.58,
            amountMinorUnits: 0,
            currencyCode: "CAD",
            transaction: transaction
        )
        transaction.splits = [split]

        let payload = TransactionMutationPayload(transaction: transaction)
        let encodedPayload = try JSONEncoder().encode(payload)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedPayload) as? [String: Any]
        )
        let splits = try XCTUnwrap(object["splits"] as? [[String: Any]])
        let exactSplits = try XCTUnwrap(object["splits_minor_units"] as? [[String: Any]])

        XCTAssertEqual((object["amount"] as? NSNumber)?.doubleValue ?? 0, 22.58, accuracy: 0.000_001)
        XCTAssertEqual((object["amount_minor_units"] as? NSNumber)?.int64Value, 2_258)
        XCTAssertEqual(object["currency_code"] as? String, "CAD")
        XCTAssertEqual((splits.first?["amount"] as? NSNumber)?.doubleValue ?? 0, 22.58, accuracy: 0.000_001)
        XCTAssertEqual((exactSplits.first?["amount_minor_units"] as? NSNumber)?.int64Value, 2_258)
        XCTAssertEqual(exactSplits.first?["currency_code"] as? String, "CAD")
        let encodedText = try XCTUnwrap(String(data: encodedPayload, encoding: .utf8))
        XCTAssertTrue(encodedText.contains("\"amount\":22.58"))
        XCTAssertFalse(encodedText.contains("22.580000000000002"))
    }

    func testSettlementMutationPayloadUsesCurrencyFractionDigits() throws {
        let settlement = BudgetMateTestFixtures.settlement(amount: 12.6)
        settlement.amountMinorUnits = 13
        settlement.currencyCode = "JPY"

        let payload = SettlementMutationPayload(settlement: settlement)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        )

        XCTAssertEqual((object["amount"] as? NSNumber)?.doubleValue, 13)
        XCTAssertEqual((object["amount_minor_units"] as? NSNumber)?.int64Value, 13)
        XCTAssertEqual(object["currency_code"] as? String, "JPY")
    }

    func testEnabledMoneyServerBridgeRejectsContradictoryExactFields() throws {
        let transaction = BudgetMateTestFixtures.expense(amount: 12.34)
        transaction.amountMinorUnits = 1_234
        transaction.currencyCode = "USD"
        let row = CloudTransactionRow(
            transaction: transaction,
            userId: BudgetMateTestFixtures.aliceUserID,
            budgetId: BudgetMateTestFixtures.sharedBudgetID,
            rolloutEnabled: true
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(row)
            ) as? [String: Any]
        )
        object["amount_minor_units"] = 999
        let contradictory = try JSONDecoder().decode(
            CloudTransactionRow.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertThrowsError(
            try contradictory.validateDates(rolloutEnabled: true)
        ) { error in
            guard let syncError = error as? SupabaseBudgetSyncError,
                  case .invalidCloudMoneyContract = syncError else {
                return XCTFail("Expected invalidCloudMoneyContract, received \(error)")
            }
        }
    }

    func testCloudTablesMessageRequiresExplicitMissingTableSignal() {
        let store = CloudSyncStore(userDefaults: BudgetMateTestFixtures.isolatedDefaults())
        let expected = "Cloud tables are not ready yet. Finish the Supabase setup, then sync again."
        let missingTableMessages = [
            "Could not find the table 'public.budget_transactions' in the schema cache",
            "ERROR: relation \"public.budget_settlements\" does not exist",
            "PGRST205: Could not find the table 'public.budget_memberships' in the schema cache"
        ]

        for message in missingTableMessages {
            XCTAssertEqual(
                store.userFacingMessage(for: NSError(domain: "PostgREST", code: 404, userInfo: [NSLocalizedDescriptionKey: message])),
                expected,
                "Expected explicit missing-table signal to use setup guidance: \(message)"
            )
        }
    }

    func testCloudTablesMessageDoesNotMaskPermissionOrLegacyWriteErrors() {
        let store = CloudSyncStore(userDefaults: BudgetMateTestFixtures.isolatedDefaults())
        let permissionError = "permission denied for table public.budget_transactions"
        let legacyWriteError = "permission denied for function public.save_budget_transaction_cas"
        let rowLevelSecurityError = "new row violates row-level security policy for table budget_transactions"
        let setupMessage = "Cloud tables are not ready yet. Finish the Supabase setup, then sync again."

        XCTAssertEqual(
            store.userFacingMessage(for: NSError(domain: "PostgreSQL", code: 42501, userInfo: [NSLocalizedDescriptionKey: permissionError])),
            permissionError
        )
        XCTAssertEqual(
            store.userFacingMessage(for: NSError(domain: "PostgreSQL", code: 42501, userInfo: [NSLocalizedDescriptionKey: legacyWriteError])),
            legacyWriteError
        )
        XCTAssertNotEqual(
            store.userFacingMessage(for: NSError(domain: "PostgREST", code: 403, userInfo: [NSLocalizedDescriptionKey: rowLevelSecurityError])),
            setupMessage
        )
    }
}

@MainActor
final class FinancialSyncTests: XCTestCase {
    private typealias Fixtures = BudgetMateTestFixtures
    private let user = Fixtures.aliceUserID.uuidString
    private let budget = Fixtures.sharedBudgetID.uuidString

    @MainActor
    private final class Remote {
        var transactions: [CloudTransactionRow] = []
        var settlements: [CloudSettlementRow] = []
        var calls: [FinancialMutation] = []
        var memberReads = 0
        var beforeMembers: ((Int) throws -> Void)?
        var onSubmit: ((FinancialMutation) throws -> Void)?
        var replayed = false

        func store(_ defaults: UserDefaults, enabled: Bool = true) -> CloudSyncStore {
            let transport = SupabaseBudgetSyncService.SyncTransport(
                writesEnabled: enabled,
                transactions: { budget in self.transactions.filter { $0.budgetId == budget } },
                settlements: { budget in self.settlements.filter { $0.budgetId == budget } },
                members: { _ in
                    self.memberReads += 1
                    try self.beforeMembers?(self.memberReads)
                    return [BudgetMateTestFixtures.alice, BudgetMateTestFixtures.bob]
                },
                submit: { job in
                    self.calls.append(job)
                    try self.onSubmit?(job)
                    return SharedDataSafetyMutationResult(
                        recordId: job.record.id, rowVersion: job.expectedRowVersion + 1,
                        deleted: job.intent == .delete, replayed: self.replayed
                    )
                }
            )
            return CloudSyncStore(service: SupabaseBudgetSyncService(transport: transport), userDefaults: defaults)
        }
    }

    private func container(at url: URL? = nil) throws -> ModelContainer {
        let schema = BudgetMateSchema.current
        let config: ModelConfiguration
        if let url {
            config = ModelConfiguration("Sync", schema: schema, url: url, cloudKitDatabase: .none)
        } else {
            config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        }
        let container = try ModelContainer(for: schema, configurations: [config])
        container.mainContext.autosaveEnabled = false
        return container
    }

    @discardableResult
    private func pull(_ store: CloudSyncStore, into context: ModelContext) async throws -> CloudBudgetSyncSummary {
        // Deliberately reuse stale empty snapshots, including after inserts.
        try await store.sync(
            settings: Fixtures.settings, members: [Fixtures.alice, Fixtures.bob],
            transactions: [], settlements: [], into: context, userScopeId: user, budgetScopeId: budget
        )
    }

    private func assertPhysicalRows(_ context: ModelContext) throws {
        let transactions = try context.fetch(FetchDescriptor<Transaction>())
        let settlements = try context.fetch(FetchDescriptor<Settlement>())
        XCTAssertEqual(transactions.count, 1)
        XCTAssertEqual(Set(transactions.map(\.id)), [Fixtures.equalSplitTransactionID])
        XCTAssertEqual(settlements.count, 1)
        XCTAssertEqual(Set(settlements.map(\.id)), [Fixtures.settlementID])
        let splits = try context.fetch(FetchDescriptor<TransactionSplit>())
        XCTAssertEqual(splits.count, 2)
        XCTAssertEqual(Set(splits.map(\.id)), [Fixtures.firstSplitID, Fixtures.secondSplitID])
        XCTAssertTrue(splits.allSatisfy { $0.transaction === transactions.first })
    }

    func testFinalMemberTimeoutRetriesStaleArraysAndReopensWithoutDuplicates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sync.store")
        do {
            let database = try container(at: url)
            let context = database.mainContext
            let remote = Remote()
            remote.transactions = [Fixtures.cloudTransactionRow, Fixtures.cloudTransactionRow]
            remote.settlements = [Fixtures.cloudSettlementRow, Fixtures.cloudSettlementRow]
            remote.beforeMembers = { attempt in
                if attempt <= 2 {
                    XCTAssertFalse(context.hasChanges)
                    XCTAssertEqual(try context.fetchCount(FetchDescriptor<Transaction>()), 0)
                    XCTAssertEqual(try context.fetchCount(FetchDescriptor<Settlement>()), 0)
                }
                if attempt == 1 { throw URLError(.timedOut) }
            }
            let store = remote.store(Fixtures.isolatedDefaults())
            let summary = try await pull(store, into: context)
            XCTAssertEqual(summary.pulledMembers, 2)
            XCTAssertEqual(remote.memberReads, 2)
            try assertPhysicalRows(context)
            try await pull(store, into: context)
            try assertPhysicalRows(context)
            // Also repair physical duplicates left by an older build.
            context.insert(Fixtures.equalSplitExpense())
            context.insert(Fixtures.settlement())
            try context.save()
            try await pull(store, into: context)
            try assertPhysicalRows(context)
        }
        let reopened = try container(at: url)
        try assertPhysicalRows(reopened.mainContext)
    }

    func testGateOffKeepsDirtyDuplicatesExactSplitsAndOtherScopes() async throws {
        let database = try container()
        let context = database.mainContext
        let remote = Remote()
        remote.transactions = [Fixtures.cloudTransactionRow]
        remote.settlements = [Fixtures.cloudSettlementRow]
        let store = remote.store(Fixtures.isolatedDefaults(), enabled: false)
        let dirty = Fixtures.equalSplitExpense(amount: 22.58)
        dirty.amountMinorUnits = 2258
        dirty.currencyCode = "USD"
        for split in dirty.splits {
            split.amountMinorUnits = 1129
            split.currencyCode = "USD"
        }
        let payment = Fixtures.settlement(amount: 3.21)
        payment.amountMinorUnits = 321
        payment.currencyCode = "USD"
        let other = Fixtures.equalSplitExpense(amount: 400)
        let otherPayment = Fixtures.settlement(amount: 300)
        other.ownerUserId = user
        otherPayment.ownerUserId = user
        context.insert(Fixtures.equalSplitExpense())
        context.insert(Fixtures.settlement())
        context.insert(dirty)
        context.insert(payment)
        context.insert(other)
        context.insert(otherPayment)
        store.saveTransaction(dirty, userScopeId: user, budgetScopeId: budget)
        store.saveSettlement(payment, userScopeId: user, budgetScopeId: budget)
        let editID = try XCTUnwrap(dirty.lastMutationId)
        let paymentID = try XCTUnwrap(payment.lastMutationId)
        try await pull(store, into: context)
        let rows = try ScopedFinancialRows(in: context, budget: budget)
        XCTAssertEqual(rows.transactions.count, 1)
        XCTAssertEqual(rows.settlements.count, 1)
        XCTAssertTrue(rows.transactions.first === dirty)
        XCTAssertTrue(rows.settlements.first === payment)
        XCTAssertEqual(dirty.lastMutationId, editID)
        XCTAssertEqual(payment.lastMutationId, paymentID)
        XCTAssertTrue(dirty.needsSync && payment.needsSync)
        XCTAssertEqual(dirty.amountMinorUnits, 2258)
        XCTAssertEqual(payment.amountMinorUnits, 321)
        XCTAssertEqual(dirty.splits.count, 2)
        XCTAssertTrue(dirty.splits.allSatisfy { $0.transaction === dirty && $0.amountMinorUnits == 1129 })
        XCTAssertEqual(other.amount, 400)
        XCTAssertEqual(otherPayment.amount, 300)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Transaction>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Settlement>()), 2)
        XCTAssertTrue(remote.calls.isEmpty)
        XCTAssertTrue(store.hasSyncIssue)
    }

    func testAmbiguousDirtyCopiesAreNeitherPushedNorPruned() async throws {
        let database = try container()
        let context = database.mainContext
        let remote = Remote()
        let store = remote.store(Fixtures.isolatedDefaults())
        let edits = [Fixtures.expense(amount: 1), Fixtures.expense(amount: 2)]
        let payments = [Fixtures.settlement(amount: 3), Fixtures.settlement(amount: 4)]
        for edit in edits {
            edit.needsSync = true
            edit.lastMutationId = UUID()
            context.insert(edit)
        }
        for payment in payments {
            payment.needsSync = true
            payment.lastMutationId = UUID()
            context.insert(payment)
        }
        let editIDs = Set(edits.compactMap(\.lastMutationId))
        let paymentIDs = Set(payments.compactMap(\.lastMutationId))
        try context.save()
        try await pull(store, into: context)
        let rows = try ScopedFinancialRows(in: context, budget: budget)
        XCTAssertEqual(Set(rows.transactions.compactMap(\.lastMutationId)), editIDs)
        XCTAssertEqual(Set(rows.settlements.compactMap(\.lastMutationId)), paymentIDs)
        XCTAssertEqual(rows.transactions.filter(\.needsSync).count, 2)
        XCTAssertEqual(rows.settlements.filter(\.needsSync).count, 2)
        XCTAssertTrue(remote.calls.isEmpty)
    }

    func testOfflineEditsAdvanceOnlyTheirOwnDeletesAndReplayExactRequests() async throws {
        let database = try container()
        let context = database.mainContext
        let remote = Remote()
        let defaults = Fixtures.isolatedDefaults()
        let offline = remote.store(defaults, enabled: false)
        let transaction = Fixtures.expense()
        let settlement = Fixtures.settlement(id: transaction.id)
        transaction.rowVersion = 1
        settlement.rowVersion = 1
        offline.saveTransaction(transaction, userScopeId: user, budgetScopeId: budget)
        offline.deleteTransaction(transaction, userScopeId: user, budgetScopeId: budget)
        offline.saveSettlement(settlement, userScopeId: user, budgetScopeId: budget)
        offline.deleteSettlement(settlement, userScopeId: user, budgetScopeId: budget)
        offline.deleteTransaction(transaction, userScopeId: Fixtures.bobUserID.uuidString, budgetScopeId: budget)
        let saved = FinancialOutbox(defaults: defaults).jobs
        guard saved.count == 5 else { return XCTFail("Expected five durable operations before replay") }
        XCTAssertTrue(remote.calls.isEmpty)
        remote.onSubmit = { job in
            if job.intent == .delete { throw CancellationError() }
        }
        do {
            try await pull(remote.store(defaults), into: context)
            XCTFail("Expected cancellation after the first edit receipt")
        } catch is CancellationError {}
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [1, 2])
        let interrupted = FinancialOutbox(defaults: defaults).jobs
        XCTAssertEqual(interrupted.first?.expectedRowVersion, 2)
        XCTAssertEqual(interrupted.first?.mutationId, saved[1].mutationId)
        XCTAssertNil(interrupted.first?.conflict)
        remote.onSubmit = nil
        remote.replayed = true
        let relaunched = remote.store(defaults)
        try await pull(relaunched, into: context)
        try await pull(relaunched, into: context)
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [1, 2, 2, 1, 2])
        XCTAssertEqual(remote.calls.dropFirst().first, remote.calls.dropFirst(2).first)
        XCTAssertEqual(remote.calls.map(\.mutationId), [saved[0], saved[1], saved[1], saved[2], saved[3]].map(\.mutationId))
        XCTAssertEqual(FinancialOutbox(defaults: defaults).jobs, [saved[4]])
    }

    func testDirectSequentialEditsAndFirstAcknowledgementUseFreshIdentities() async throws {
        let database = try container()
        let remote = Remote()
        let store = remote.store(Fixtures.isolatedDefaults())
        let transaction = Fixtures.expense()
        let settlement = Fixtures.settlement()
        settlement.rowVersion = 1
        store.saveTransaction(transaction, userScopeId: user, budgetScopeId: budget)
        transaction.title = "Changed"
        store.saveTransaction(transaction, userScopeId: user, budgetScopeId: budget)
        store.deleteTransaction(transaction, userScopeId: user, budgetScopeId: budget)
        store.saveSettlement(settlement, userScopeId: user, budgetScopeId: budget)
        settlement.amount = 9
        store.saveSettlement(settlement, userScopeId: user, budgetScopeId: budget)
        store.deleteSettlement(settlement, userScopeId: user, budgetScopeId: budget)
        try await pull(store, into: database.mainContext)
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [0, 1, 2, 1, 2, 3])
        XCTAssertEqual(Set(remote.calls.map(\.mutationId)).count, 6)
        XCTAssertEqual(remote.calls.filter { $0.intent == .delete }.map(\.expectedRowVersion), [2, 3])
        XCTAssertTrue(store.financialConflicts(userScopeId: user, budgetScopeId: budget).isEmpty)
    }

    func testConflictHoldsSuccessorsAcrossRelaunchAndReviewedDeleteUsesFreshID() async throws {
        let database = try container()
        let context = database.mainContext
        let defaults = Fixtures.isolatedDefaults()
        let remote = Remote()
        let offline = remote.store(defaults, enabled: false)
        let edit = Fixtures.expense(title: "Offline", amount: 10.01)
        edit.amountMinorUnits = 1001
        edit.currencyCode = "USD"
        edit.rowVersion = 1
        offline.saveTransaction(edit, userScopeId: user, budgetScopeId: budget)
        offline.deleteTransaction(edit, userScopeId: user, budgetScopeId: budget)
        let independent = Fixtures.settlement()
        independent.rowVersion = 1
        offline.saveSettlement(independent, userScopeId: user, budgetScopeId: budget)
        let newer = Fixtures.expense(title: "Other device")
        newer.rowVersion = 5
        remote.transactions = [
            CloudTransactionRow(transaction: newer, userId: Fixtures.aliceUserID, budgetId: Fixtures.sharedBudgetID),
            Fixtures.cloudTransactionRow
        ]
        remote.settlements = [Fixtures.cloudSettlementRow]
        remote.onSubmit = { job in
            if job.record.entity == .transaction { throw SupabaseBudgetSyncError.sharedDataMutationConflict }
        }
        let first = remote.store(defaults)
        try await pull(first, into: context)
        XCTAssertEqual(remote.calls.map(\.record.entity), [.transaction, .settlement])
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [1, 1])
        XCTAssertEqual(remote.memberReads, 1)
        try assertPhysicalRows(context)
        let conflict = try XCTUnwrap(first.financialConflicts(userScopeId: user, budgetScopeId: budget).first)
        XCTAssertEqual(conflict.reason, .version)
        XCTAssertEqual(conflict.pending.count, 2)
        XCTAssertEqual(conflict.pending.last?.intent, .delete)
        guard case .transaction(let payload) = conflict.pending.first?.intent else {
            return XCTFail("Missing held transaction payload")
        }
        XCTAssertEqual(payload.title, "Offline")
        XCTAssertEqual(payload.amountMinorUnits, 1001)
        XCTAssertTrue(first.hasSyncIssue)
        let second = remote.store(defaults)
        XCTAssertTrue(second.financialConflicts(userScopeId: user, budgetScopeId: user).isEmpty)
        XCTAssertTrue(second.financialConflicts(userScopeId: Fixtures.bobUserID.uuidString, budgetScopeId: budget).isEmpty)
        let restored = try XCTUnwrap(second.financialConflicts(userScopeId: user, budgetScopeId: budget).first)
        XCTAssertEqual(restored.pending, conflict.pending)
        XCTAssertNil(restored.remote)
        try await pull(second, into: context)
        XCTAssertEqual(remote.memberReads, 2)
        XCTAssertEqual(remote.calls.count, 2)
        let review = try XCTUnwrap(second.financialConflicts(userScopeId: user, budgetScopeId: budget).first)
        XCTAssertEqual(review.remote?.rowVersion, 5)
        XCTAssertThrowsError(try second.resolveFinancialConflict(
            conflict, with: .acceptRemote, in: context, userScopeId: user, budgetScopeId: budget
        ))
        XCTAssertThrowsError(try second.resolveFinancialConflict(
            review, with: .reapplyLocal(expectedRowVersion: 4), in: context, userScopeId: user, budgetScopeId: budget
        ))
        try second.resolveFinancialConflict(
            review, with: .reapplyLocal(expectedRowVersion: 5), in: context, userScopeId: user, budgetScopeId: budget
        )
        remote.onSubmit = nil
        remote.transactions = [Fixtures.cloudTransactionRow]
        try await pull(remote.store(defaults), into: context)
        XCTAssertEqual(remote.calls.count, 3)
        let replacement = try XCTUnwrap(remote.calls.last)
        XCTAssertEqual(replacement.intent, .delete)
        XCTAssertEqual(replacement.expectedRowVersion, 5)
        XCTAssertFalse(review.pending.contains { $0.mutationId == replacement.mutationId })
        XCTAssertTrue(FinancialOutbox(defaults: defaults).jobs.isEmpty)
    }

    func testDirtySettlementCannotAdoptPulledVersionAndAcceptRemoteEndsReplay() async throws {
        let database = try container()
        let context = database.mainContext
        let defaults = Fixtures.isolatedDefaults()
        let remote = Remote()
        let local = Fixtures.settlement(amount: 18)
        local.needsSync = true
        context.insert(local)
        try context.save()
        let newer = Fixtures.settlement(amount: 99)
        newer.rowVersion = 8
        remote.settlements = [
            CloudSettlementRow(settlement: newer, userId: Fixtures.aliceUserID, budgetId: Fixtures.sharedBudgetID)
        ]
        remote.onSubmit = { _ in
            throw NSError(domain: "RPC", code: 409, userInfo: [
                NSLocalizedDescriptionKey: "The settlement already exists."
            ])
        }
        let first = remote.store(defaults)
        try await pull(first, into: context)
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [0])
        XCTAssertNil(local.rowVersion)
        XCTAssertTrue(local.needsSync)
        XCTAssertEqual(local.amount, 18)
        let second = remote.store(defaults)
        try await pull(second, into: context)
        let review = try XCTUnwrap(second.financialConflicts(userScopeId: user, budgetScopeId: budget).first)
        XCTAssertEqual(review.reason, .version)
        XCTAssertEqual(review.remote?.rowVersion, 8)
        try second.resolveFinancialConflict(
            review, with: .acceptRemote, in: context, userScopeId: user, budgetScopeId: budget
        )
        XCTAssertEqual(local.amount, 99)
        XCTAssertEqual(local.rowVersion, 8)
        XCTAssertFalse(local.needsSync)
        try await pull(remote.store(defaults), into: context)
        XCTAssertEqual(remote.calls.count, 1)
        XCTAssertTrue(FinancialOutbox(defaults: defaults).jobs.isEmpty)
    }

    func testSettlementReplacementRequiresReviewOfEveryQueuedEdit() async throws {
        let database = try container()
        let context = database.mainContext
        let defaults = Fixtures.isolatedDefaults()
        let remote = Remote()
        let store = remote.store(defaults)
        let local = Fixtures.settlement(amount: 10)
        local.rowVersion = 1
        context.insert(local)
        let newer = Fixtures.settlement(amount: 50)
        newer.rowVersion = 6
        remote.settlements = [
            CloudSettlementRow(settlement: newer, userId: Fixtures.aliceUserID, budgetId: Fixtures.sharedBudgetID)
        ]
        remote.onSubmit = { _ in throw SupabaseBudgetSyncError.sharedDataMutationConflict }
        store.saveSettlement(local, userScopeId: user, budgetScopeId: budget)
        try await pull(store, into: context)
        let stale = try XCTUnwrap(store.financialConflicts(userScopeId: user, budgetScopeId: budget).first)
        local.amount = 12.34
        local.currencyCode = "USD"
        local.amountMinorUnits = 1234
        store.saveSettlement(local, userScopeId: user, budgetScopeId: budget)
        try await pull(store, into: context)
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [1])
        XCTAssertEqual(local.rowVersion, 1)
        XCTAssertTrue(local.needsSync)
        XCTAssertThrowsError(try store.resolveFinancialConflict(
            stale, with: .acceptRemote, in: context, userScopeId: user, budgetScopeId: budget
        ))
        let current = try XCTUnwrap(store.financialConflicts(userScopeId: user, budgetScopeId: budget).first)
        XCTAssertEqual(current.pending.count, 2)
        try store.resolveFinancialConflict(
            current, with: .reapplyLocal(expectedRowVersion: 6), in: context, userScopeId: user, budgetScopeId: budget
        )
        let fresh = try XCTUnwrap(local.lastMutationId)
        XCTAssertFalse(current.pending.contains { $0.mutationId == fresh })
        remote.onSubmit = nil
        try await pull(remote.store(defaults), into: context)
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [1, 6])
        XCTAssertEqual(remote.calls.last?.mutationId, fresh)
        XCTAssertEqual(remote.calls.last?.intent, current.pending.last?.intent)
        XCTAssertEqual(local.rowVersion, 7)
        XCTAssertEqual(local.amountMinorUnits, 1234)
        XCTAssertFalse(local.needsSync)
    }

    func testDisabledGateHoldsDeletesDuringPullWithoutMaskingAnotherScope() async throws {
        let database = try container()
        let context = database.mainContext
        let defaults = Fixtures.isolatedDefaults()
        let remote = Remote()
        remote.transactions = [Fixtures.cloudTransactionRow]
        remote.settlements = [Fixtures.cloudSettlementRow]
        let store = remote.store(defaults, enabled: false)
        let otherUser = Fixtures.bobUserID.uuidString
        store.deleteTransaction(
            id: Fixtures.equalSplitTransactionID, expectedRowVersion: 1, userScopeId: otherUser, budgetScopeId: budget
        )
        remote.beforeMembers = { [weak store] _ in
            store?.deleteSettlement(
                id: Fixtures.settlementID, expectedRowVersion: 1, userScopeId: self.user, budgetScopeId: self.budget
            )
        }
        try await pull(store, into: context)
        remote.beforeMembers = nil
        try await pull(remote.store(defaults, enabled: false), into: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Transaction>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Settlement>()), 0)
        XCTAssertTrue(remote.calls.isEmpty)
        XCTAssertEqual(FinancialOutbox(defaults: defaults).jobs.map(\.expectedRowVersion), [1, 1])
    }

    func testRejectedMemberAndPermissionChangesLeaveOtherRecordsFreeToSync() async throws {
        for (error, reason) in [(SupabaseBudgetSyncError.memberReferenceForbidden, FinancialConflictReason.memberUnavailable),
                                (.invalidMemberReference, .memberUnavailable),
                                (.financialWriteForbidden, .permissionDenied)] {
            let database = try container()
            let defaults = Fixtures.isolatedDefaults()
            let remote = Remote()
            let offline = remote.store(defaults, enabled: false)
            let expense = Fixtures.expense()
            expense.rowVersion = 1
            offline.saveTransaction(expense, userScopeId: user, budgetScopeId: budget)
            let settlement = Fixtures.settlement()
            settlement.rowVersion = 1
            offline.saveSettlement(settlement, userScopeId: user, budgetScopeId: budget)
            remote.onSubmit = { job in
                if job.record.entity == .transaction { throw error }
            }
            try await pull(remote.store(defaults), into: database.mainContext)
            let reopened = remote.store(defaults)
            try await pull(reopened, into: database.mainContext)
            XCTAssertEqual(remote.calls.map { $0.record.entity }, [.transaction, .settlement])
            let reviews = reopened.financialConflicts(userScopeId: user, budgetScopeId: budget)
            XCTAssertEqual(reviews.map(\.reason), [reason])
        }
    }

    func testLegacyDeletionImportAndMissingAndDeletedConflictsSurviveRetry() async throws {
        let database = try container()
        let context = database.mainContext
        let defaults = Fixtures.isolatedDefaults()
        let remote = Remote()
        let deletion = PendingCloudDeletion(
            entity: .settlement, recordId: Fixtures.settlementID, userScopeId: user,
            budgetScopeId: budget, expectedRowVersion: 4, mutationId: UUID()
        )
        let legacy = try JSONEncoder().encode([deletion])
        defaults.set(CloudSyncStore.currentPendingCloudDeletionSafetyVersion,
                     forKey: CloudSyncStore.pendingCloudDeletionSafetyVersionKey)
        defaults.set(legacy, forKey: CloudSyncStore.pendingCloudDeletionsKey)
        _ = remote.store(defaults, enabled: false)
        // Simulate interruption between journal persistence and old-key cleanup.
        defaults.set(legacy, forKey: CloudSyncStore.pendingCloudDeletionsKey)
        let store = remote.store(defaults)
        let edit = Fixtures.expense()
        edit.rowVersion = 1
        edit.needsSync = true
        context.insert(edit)
        try context.save()
        remote.onSubmit = { job in
            if job.intent == .delete { throw SupabaseBudgetSyncError.remoteDeleted }
            throw SupabaseBudgetSyncError.mutationRecordNotFound
        }
        try await pull(store, into: context)
        let relaunched = remote.store(defaults)
        try await pull(relaunched, into: context)
        XCTAssertEqual(remote.calls.count, 2)
        XCTAssertEqual(remote.calls.first?.mutationId, deletion.mutationId)
        XCTAssertEqual(remote.calls.first?.expectedRowVersion, 4)
        let reviews = relaunched.financialConflicts(userScopeId: user, budgetScopeId: budget)
        XCTAssertEqual(reviews.map(\.reason), [.deleted, .missing])
        XCTAssertTrue(edit.needsSync)
        for review in reviews {
            XCTAssertThrowsError(try relaunched.resolveFinancialConflict(
                review, with: .reapplyLocal(expectedRowVersion: 1), in: context, userScopeId: user, budgetScopeId: budget
            ))
            try relaunched.resolveFinancialConflict(
                review, with: .acceptRemote, in: context, userScopeId: user, budgetScopeId: budget
            )
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Transaction>()), 0)
        XCTAssertTrue(FinancialOutbox(defaults: defaults).jobs.isEmpty)
    }

    func testLostReceiptRetriesSamePayloadAndInFlightEditOwnsItsAcknowledgement() async throws {
        let database = try container()
        let context = database.mainContext
        let defaults = Fixtures.isolatedDefaults()
        let remote = Remote()
        let store = remote.store(defaults)
        let payment = Fixtures.settlement(amount: 1)
        payment.rowVersion = 1
        payment.needsSync = true
        context.insert(payment)
        try context.save()
        remote.onSubmit = { [weak remote] _ in
            if remote?.calls.count == 1 {
                remote?.replayed = true
                throw URLError(.networkConnectionLost)
            }
        }
        remote.beforeMembers = { [weak store] _ in
            XCTAssertTrue(payment.needsSync)
            XCTAssertEqual(payment.rowVersion, 1)
            payment.amount = 2
            store?.saveSettlement(payment, userScopeId: self.user, budgetScopeId: self.budget)
        }
        let stale = Fixtures.settlement(amount: 1)
        stale.rowVersion = 2
        remote.settlements = [
            CloudSettlementRow(settlement: stale, userId: Fixtures.aliceUserID, budgetId: Fixtures.sharedBudgetID)
        ]
        try await pull(store, into: context)
        remote.beforeMembers = nil
        try await pull(store, into: context)
        XCTAssertEqual(remote.calls.map(\.expectedRowVersion), [1, 1, 2])
        XCTAssertEqual(remote.calls.first, remote.calls.dropFirst().first)
        XCTAssertNotEqual(remote.calls.first?.mutationId, remote.calls.last?.mutationId)
        XCTAssertEqual(payment.lastMutationId, remote.calls.last?.mutationId)
        XCTAssertEqual(payment.rowVersion, 3)
        XCTAssertEqual(payment.amount, 2)
        XCTAssertFalse(payment.needsSync)
        XCTAssertTrue(store.financialConflicts(userScopeId: user, budgetScopeId: budget).isEmpty)
    }
}

@MainActor
final class LoginViewValidationTests: XCTestCase {
    func testForgotPasswordUsesTheExistingEmailValidation() {
        XCTAssertTrue(LoginView.isValidEmail("  person@example.com  "))
        XCTAssertFalse(LoginView.isValidEmail("person@example"))
        XCTAssertFalse(LoginView.isValidEmail("person example.com"))
    }

    func testPasswordResetFeedbackDoesNotRevealAccountExistence() {
        let message = AuthSessionStore.passwordResetConfirmation

        XCTAssertTrue(message.hasPrefix("If an account matches that email"))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("account exists"))
        XCTAssertFalse(message.localizedCaseInsensitiveContains("account does not exist"))
    }
}
