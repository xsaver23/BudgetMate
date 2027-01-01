import XCTest
import SwiftData
import UIKit
import SwiftUI
@testable import BudgetMate

@MainActor
final class DashboardCharacterizationTests: XCTestCase {
    func testTabSelectionRetainsEveryPreviouslyVisitedScreen() {
        var state = AppTabSelectionState()

        state.select(.settings)
        state.select(.transactions)
        state.select(.dashboard)

        XCTAssertEqual(state.selectedTab, .dashboard)
        XCTAssertEqual(state.visitedTabs, [.dashboard, .settings, .transactions])
    }

    func testMemberInitialsForegroundMaintainsReadableContrast() {
        for hex in ["#F97316", "#06B6D4", "#22C55E"] {
            XCTAssertGreaterThanOrEqual(
                contrastRatio(
                    UIColor(Color.accessibleForeground(forHex: hex)),
                    rgbColor(hex)
                ),
                4.5,
                "Initials need readable contrast on \(hex)"
            )
        }
    }

    private func rgbColor(_ hex: String) -> UIColor {
        let value = Int(hex.dropFirst(), radix: 16)!
        return UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }

    private func contrastRatio(_ foreground: UIColor, _ background: UIColor) -> CGFloat {
        func luminance(_ color: UIColor) -> CGFloat {
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)

            func channel(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }

            return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
        }

        let foregroundLuminance = luminance(foreground)
        let backgroundLuminance = luminance(background)
        return (max(foregroundLuminance, backgroundLuminance) + 0.05)
            / (min(foregroundLuminance, backgroundLuminance) + 0.05)
    }

    func testTransactionCalendarDismissesOnlyAfterSelectingAnotherDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 31, hour: 9)))
        let evening = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 31, hour: 20)))
        let nextDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 1, hour: 9)))

        XCTAssertFalse(
            TransactionDatePickerBehavior.shouldDismiss(
                afterChangingFrom: morning,
                to: evening,
                calendar: calendar
            )
        )
        XCTAssertTrue(
            TransactionDatePickerBehavior.shouldDismiss(
                afterChangingFrom: morning,
                to: nextDay,
                calendar: calendar
            )
        )
    }

    func testTransactionsWithinEachDayShowNewestAddedFirst() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
        let dayStart = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 8)))
        let morning = try XCTUnwrap(calendar.date(byAdding: .hour, value: 9, to: dayStart))
        let evening = try XCTUnwrap(calendar.date(byAdding: .hour, value: 18, to: dayStart))
        let monthEnd = try XCTUnwrap(calendar.date(byAdding: .month, value: 1, to: dayStart))
        let addedFirst = BudgetMateTestFixtures.expense(title: "Added first", date: evening)
        addedFirst.createdAt = morning
        let addedSecond = BudgetMateTestFixtures.expense(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000109")!,
            title: "Added second",
            date: morning
        )
        addedSecond.createdAt = evening

        let metrics = TransactionsTabMetrics.compute(
            transactions: [addedFirst, addedSecond],
            monthInterval: DateInterval(start: dayStart, end: monthEnd),
            selectedMemberId: nil,
            monthlyBudget: 500,
            calendar: calendar
        )

        XCTAssertEqual(metrics.groupedByDay.first?.items.map(\.title), ["Added second", "Added first"])
    }

    func testNewTransactionPreservesAuthenticatedCreatorIdentity() throws {
        let viewModel = AddTransactionViewModel()
        viewModel.title = "Paycheque"
        viewModel.amountText = "100"
        viewModel.type = .income

        let transaction = try XCTUnwrap(
            viewModel.buildTransaction(
                addedBy: BudgetMateTestFixtures.bob,
                createdByUserId: BudgetMateTestFixtures.bobUserID,
                currencyCode: "CAD"
            )
        )

        XCTAssertEqual(transaction.createdByUserId, BudgetMateTestFixtures.bobUserID)
    }

    func testDashboardTotalsIncludeIncomeExpensesAndRemainingBudget() {
        let transactions = [
            BudgetMateTestFixtures.income(amount: 2_500),
            BudgetMateTestFixtures.expense(amount: 120),
            BudgetMateTestFixtures.expense(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000106")!,
                title: "Transport",
                amount: 80,
                category: .transportation
            )
        ]

        let totals = DashboardViewModel.totals(
            transactions: transactions,
            monthlyBudget: 500
        )

        XCTAssertEqual(totals.totalIncome, 2_500, accuracy: 0.001)
        XCTAssertEqual(totals.totalExpenses, 200, accuracy: 0.001)
        XCTAssertEqual(totals.currentBalance, 2_300, accuracy: 0.001)
        XCTAssertEqual(totals.remainingBudget, 300, accuracy: 0.001)
    }

    func testDashboardMonthTotalsUseHalfOpenUTCIntervalsForOriginalAndGeneratedOccurrences() async throws {
        let calendar = BudgetMateTestFixtures.utcCalendar
        let marchStart = BudgetMateTestFixtures.marchFirst
        let februaryLastSecond = marchStart.addingTimeInterval(-1)
        let marchFirstSecond = marchStart.addingTimeInterval(1)
        let february = try XCTUnwrap(calendar.dateInterval(of: .month, for: februaryLastSecond))
        let march = try XCTUnwrap(calendar.dateInterval(of: .month, for: marchStart))
        let lastExpense = BudgetMateTestFixtures.expense(amount: 10, date: februaryLastSecond)
        let midnightExpense = BudgetMateTestFixtures.expense(
            id: BudgetMateTestFixtures.equalSplitTransactionID, amount: 20, date: marchStart
        )
        let followingExpense = BudgetMateTestFixtures.expense(
            id: BudgetMateTestFixtures.customSplitTransactionID, amount: 30, date: marchFirstSecond
        )
        let januaryStart = try XCTUnwrap(calendar.date(byAdding: .month, value: -2, to: marchStart))
        let recurring = BudgetMateTestFixtures.expense(
            id: BudgetMateTestFixtures.recurringTransactionID,
            amount: 40,
            date: januaryStart.addingTimeInterval(1),
            recurrenceRule: "monthly"
        )
        let source = [lastExpense, midnightExpense, followingExpense, recurring]
        let februaryMetrics = try await DashboardDerivedMetrics.compute(
            transactions: source,
            settlements: [],
            members: [],
            monthInterval: february,
            selectedMemberId: nil,
            monthlyBudget: 100,
            calendar: calendar,
            computeSettlements: false
        )
        let marchMetrics = try await DashboardDerivedMetrics.compute(
            transactions: source,
            settlements: [],
            members: [],
            monthInterval: march,
            selectedMemberId: nil,
            monthlyBudget: 100,
            calendar: calendar,
            computeSettlements: false
        )

        XCTAssertEqual(februaryMetrics.monthTransactions.map(\.id), [lastExpense.id, recurring.id])
        XCTAssertEqual(februaryMetrics.monthTransactions.map(\.date), [februaryLastSecond, february.start.addingTimeInterval(1)])
        XCTAssertEqual(Set(marchMetrics.monthTransactions.map(\.id)), [midnightExpense.id, followingExpense.id, recurring.id])
        XCTAssertEqual(marchMetrics.monthTransactions.map(\.date), [marchFirstSecond, marchFirstSecond, marchStart])
        XCTAssertEqual(marchMetrics.monthTransactions.compactMap(\.recurringSourceId), [recurring.id])
        XCTAssertEqual(februaryMetrics.totals.totalExpenses, 50)
        XCTAssertEqual(marchMetrics.totals.totalExpenses, 90)
        XCTAssertEqual(februaryMetrics.totals.remainingBudget, 50)
        XCTAssertEqual(marchMetrics.totals.remainingBudget, 10)

        let beforeGeneratedOccurrence = DateInterval(start: marchStart, end: marchFirstSecond)
        let occurrences = RecurringTransactionResolver.transactions(in: beforeGeneratedOccurrence, from: source, calendar: calendar)
        XCTAssertEqual(occurrences.map(\.id), [midnightExpense.id])
    }

    func testGeneratedMonthlyOccurrenceIncludesEntireStopDayAndExcludesFollowingMonth() throws {
        let calendar = BudgetMateTestFixtures.utcCalendar
        let originalDate = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2025, month: 1, day: 31, hour: 23, minute: 59, second: 59
        )))
        let lastOccurrence = BudgetMateTestFixtures.marchFirst.addingTimeInterval(-1)
        // The rule stores a local civil date. The local day containing the last
        // second of February in UTC also starts on February 28 in UTC.
        let source = BudgetMateTestFixtures.recurringExpense(date: originalDate, endDate: lastOccurrence)
        let savedStop = try XCTUnwrap(source.recurrenceEndDate)
        XCTAssertEqual(calendar.startOfDay(for: savedStop), calendar.startOfDay(for: lastOccurrence))
        XCTAssertLessThan(savedStop, lastOccurrence)
        let february = try XCTUnwrap(calendar.dateInterval(of: .month, for: lastOccurrence))
        let march = try XCTUnwrap(calendar.dateInterval(of: .month, for: february.end))
        let februaryOccurrences = RecurringTransactionResolver.transactions(in: february, from: [source], calendar: calendar)
        let marchOccurrences = RecurringTransactionResolver.transactions(in: march, from: [source], calendar: calendar)

        XCTAssertEqual(februaryOccurrences.map(\.date), [lastOccurrence])
        XCTAssertEqual(februaryOccurrences.compactMap(\.recurringSourceId), [source.id])
        XCTAssertTrue(marchOccurrences.isEmpty)
    }

    func testDashboardMemberFilterAttributesIncomeAndSplitSharesToMember() {
        let regularExpense = BudgetMateTestFixtures.expense(amount: 50, payerId: BudgetMateTestFixtures.aliceMemberID)
        let splitExpense = BudgetMateTestFixtures.customSplitExpense(amount: 90, payerId: BudgetMateTestFixtures.aliceMemberID)
        let transactions = [
            BudgetMateTestFixtures.income(amount: 100, memberId: BudgetMateTestFixtures.aliceMemberID),
            BudgetMateTestFixtures.income(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000107")!,
                amount: 200,
                memberId: BudgetMateTestFixtures.bobMemberID
            ),
            regularExpense,
            splitExpense
        ]

        let aliceTotals = DashboardViewModel.totals(
            transactions: transactions,
            monthlyBudget: 500,
            forMember: BudgetMateTestFixtures.aliceMemberID
        )
        let bobTotals = DashboardViewModel.totals(
            transactions: transactions,
            monthlyBudget: 500,
            forMember: BudgetMateTestFixtures.bobMemberID
        )

        XCTAssertEqual(aliceTotals.totalIncome, 100, accuracy: 0.001)
        XCTAssertEqual(aliceTotals.totalExpenses, 86, accuracy: 0.001)
        XCTAssertEqual(aliceTotals.currentBalance, 14, accuracy: 0.001)
        XCTAssertEqual(bobTotals.totalIncome, 200, accuracy: 0.001)
        XCTAssertEqual(bobTotals.totalExpenses, 54, accuracy: 0.001)
        XCTAssertEqual(bobTotals.currentBalance, 146, accuracy: 0.001)
    }

    func testCategorySpendingIncludesOnlyExpensesAndUsesMemberShareWhenFiltered() {
        let transactions = [
            BudgetMateTestFixtures.income(amount: 500),
            BudgetMateTestFixtures.expense(amount: 120, category: .groceries),
            BudgetMateTestFixtures.expense(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000108")!,
                title: "Train",
                amount: 40,
                category: .transportation
            ),
            BudgetMateTestFixtures.customSplitExpense(amount: 90)
        ]

        let allMembers = DashboardViewModel.expenseBreakdown(transactions: transactions)
        let bobOnly = DashboardViewModel.expenseBreakdown(
            transactions: transactions,
            forMember: BudgetMateTestFixtures.bobMemberID
        )

        let allAmounts = Dictionary(uniqueKeysWithValues: allMembers.map { ($0.category, $0.amount) })
        let bobAmounts = Dictionary(uniqueKeysWithValues: bobOnly.map { ($0.category, $0.amount) })
        XCTAssertEqual(allAmounts[.groceries] ?? 0, 120, accuracy: 0.001)
        XCTAssertEqual(allAmounts[.transportation] ?? 0, 40, accuracy: 0.001)
        XCTAssertEqual(allAmounts[.bills] ?? 0, 90, accuracy: 0.001)
        XCTAssertEqual(bobAmounts[.bills] ?? 0, 54, accuracy: 0.001)
        XCTAssertNil(bobAmounts[.groceries])
    }

    func testEqualSplitResolutionUsesCentsAndGivesRemainderToStableLeadingParticipants() throws {
        let viewModel = AddTransactionViewModel()
        viewModel.isSplit = true
        viewModel.splitMethod = .equally
        viewModel.amountText = "10.01"
        viewModel.participants = [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID, BudgetMateTestFixtures.carolMemberID]

        let resolved = try XCTUnwrap(viewModel.resolvedSplits(payerId: BudgetMateTestFixtures.bobMemberID))
        let amounts = Dictionary(uniqueKeysWithValues: resolved.map { ($0.memberId, $0.amount) })

        XCTAssertEqual(amounts[BudgetMateTestFixtures.bobMemberID] ?? 0, 3.34, accuracy: 0.001)
        XCTAssertEqual(amounts[BudgetMateTestFixtures.aliceMemberID] ?? 0, 3.34, accuracy: 0.001)
        XCTAssertEqual(amounts[BudgetMateTestFixtures.carolMemberID] ?? 0, 3.33, accuracy: 0.001)
        XCTAssertEqual(resolved.reduce(0) { $0 + $1.amount }, 10.01, accuracy: 0.001)
    }

    func testExcludedPayerEqualSplitSurvivesCreateEditAndReload() throws {
        let store = try makeSplitTestStore()
        let locale = Locale(identifier: "en_US_POSIX")
        let payerId = BudgetMateTestFixtures.aliceMemberID
        let budgetScope = BudgetMateTestFixtures.sharedBudgetID.uuidString
        let draft = AddTransactionViewModel()
        draft.title = "Dinner"
        draft.amountText = "10.01"
        draft.date = BudgetMateTestFixtures.referenceDate
        draft.isSplit = true
        draft.participants = [BudgetMateTestFixtures.carolMemberID, BudgetMateTestFixtures.bobMemberID]

        let created = try draft.insertTransaction(
            in: store.mainContext,
            payerId: payerId,
            createdByUserId: BudgetMateTestFixtures.aliceUserID,
            ownerUserId: budgetScope,
            currencyCode: "USD",
            locale: locale
        )
        created.id = BudgetMateTestFixtures.equalSplitTransactionID
        created.createdAt = BudgetMateTestFixtures.referenceDate
        for split in created.splits {
            split.id = split.memberId == BudgetMateTestFixtures.bobMemberID
                ? BudgetMateTestFixtures.firstSplitID : BudgetMateTestFixtures.secondSplitID
        }
        try store.mainContext.save()

        let editContext = ModelContext(store)
        let beforeEdit = try XCTUnwrap(editContext.fetch(FetchDescriptor<BudgetMate.Transaction>()).first)
        assertExcludedPayerSharesAndReimbursements(beforeEdit)
        let originalSplitIDs = Set(beforeEdit.splits.map(\.id))
        let edit = AddTransactionViewModel(transaction: beforeEdit, locale: locale)
        edit.title = "Edited dinner"
        edit.splitMethod = .equally
        try edit.updateTransaction(
            beforeEdit,
            in: editContext,
            payerId: payerId,
            ownerUserId: budgetScope,
            currencyCode: "USD",
            locale: locale
        )
        try editContext.save()

        let reloadContext = ModelContext(store)
        let transactions = try reloadContext.fetch(FetchDescriptor<BudgetMate.Transaction>())
        XCTAssertEqual(transactions.count, 1)
        let reloaded = try XCTUnwrap(transactions.first)
        XCTAssertEqual(reloaded.id, BudgetMateTestFixtures.equalSplitTransactionID)
        XCTAssertEqual(reloaded.title, "Edited dinner")
        XCTAssertEqual(reloaded.ownerUserId, budgetScope)
        XCTAssertEqual(reloaded.createdByUserId, BudgetMateTestFixtures.aliceUserID)
        XCTAssertEqual(reloaded.date, BudgetMateTestFixtures.referenceDate)
        XCTAssertTrue(reloaded.needsSync)
        let persistedSplits = try reloadContext.fetch(FetchDescriptor<TransactionSplit>())
        XCTAssertEqual(persistedSplits.count, 2)
        XCTAssertTrue(originalSplitIDs.isDisjoint(with: persistedSplits.map(\.id)))
        assertExcludedPayerSharesAndReimbursements(reloaded)
    }

    private func assertExcludedPayerSharesAndReimbursements(
        _ transaction: BudgetMate.Transaction,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let payerId = BudgetMateTestFixtures.aliceMemberID
        let ids = [BudgetMateTestFixtures.bobMemberID, BudgetMateTestFixtures.carolMemberID]
        XCTAssertEqual(transaction.createdByMemberId, payerId, file: file, line: line)
        XCTAssertEqual(transaction.amountMinorUnits, 1_001, file: file, line: line)
        XCTAssertEqual(transaction.currencyCode, "USD", file: file, line: line)
        let shares = transaction.splits.sorted { $0.memberId.uuidString < $1.memberId.uuidString }
        XCTAssertEqual(shares.map(\.memberId), ids, file: file, line: line)
        XCTAssertEqual(shares.compactMap(\.amountMinorUnits), [501, 500], file: file, line: line)
        XCTAssertEqual(shares.compactMap(\.amountMinorUnits).reduce(0, +), 1_001, file: file, line: line)
        XCTAssertEqual(shares.compactMap(\.currencyCode), ["USD", "USD"], file: file, line: line)

        let reimbursements = DashboardViewModel.settlementsResult(
            splitExpenses: [transaction],
            members: [BudgetMateTestFixtures.alice, BudgetMateTestFixtures.bob, BudgetMateTestFixtures.carol],
            currencyCode: "USD"
        )
        let suggestions = reimbursements.suggestions.sorted { $0.from.id.uuidString < $1.from.id.uuidString }
        XCTAssertEqual(suggestions.map(\.from.id), ids, file: file, line: line)
        XCTAssertEqual(suggestions.map(\.to.id), [payerId, payerId], file: file, line: line)
        XCTAssertEqual(suggestions.map(\.amountMinorUnits), [501, 500], file: file, line: line)
        XCTAssertTrue(reimbursements.anomalies.isEmpty, file: file, line: line)
    }

    func testParticipatingPayerTakesRemainderBeforeEarlierUUID() throws {
        let store = try makeSplitTestStore()
        let draft = AddTransactionViewModel()
        draft.title = "Dinner"
        draft.amountText = "10.01"
        draft.date = BudgetMateTestFixtures.referenceDate
        draft.isSplit = true
        draft.participants = [BudgetMateTestFixtures.bobMemberID, BudgetMateTestFixtures.carolMemberID]
        let payerId = BudgetMateTestFixtures.carolMemberID
        let transaction = try draft.insertTransaction(
            in: store.mainContext,
            payerId: payerId,
            createdByUserId: BudgetMateTestFixtures.carolUserID,
            ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            currencyCode: "USD",
            locale: Locale(identifier: "en_US_POSIX")
        )

        XCTAssertEqual(transaction.createdByMemberId, payerId)
        XCTAssertEqual(transaction.splits.first { $0.memberId == payerId }?.amountMinorUnits, 501)
        XCTAssertEqual(transaction.splits.first { $0.memberId == BudgetMateTestFixtures.bobMemberID }?.amountMinorUnits, 500)
    }

    func testInvalidSplitPreparationLeavesExistingSharesAndRejectsCreate() throws {
        let store = try makeSplitTestStore()
        let context = store.mainContext
        let original = BudgetMateTestFixtures.equalSplitExpense(amount: 10)
        context.insert(original)
        try context.save()

        let locale = Locale(identifier: "en_US_POSIX")
        let edit = AddTransactionViewModel(transaction: original, locale: locale)
        edit.title = "Unsaved edit"
        let originalShareIDs = Set(original.splits.map(\.id))
        let budgetScope = BudgetMateTestFixtures.sharedBudgetID.uuidString
        let payerId = BudgetMateTestFixtures.aliceMemberID
        let bobId = BudgetMateTestFixtures.bobMemberID

        let invalidSplits: [(method: SplitMethod, total: String, amounts: [UUID: String])] = [
            (.custom, "10.01", [payerId: "10.01"]),
            (.custom, "10.01", [payerId: "10.01", bobId: "0.00"]),
            (.custom, "10.01", [payerId: "5.00", bobId: "5.00"]),
            (.equally, "0.01", [:])
        ]
        for invalid in invalidSplits {
            edit.splitMethod = invalid.method
            edit.amountText = invalid.total
            edit.customAmounts = invalid.amounts
            XCTAssertFalse(edit.canSave(currencyCode: "USD", locale: locale))
            let message = try XCTUnwrap(edit.splitValidationMessage(currencyCode: "USD", locale: locale))
            XCTAssertThrowsError(try edit.updateTransaction(
                original, in: context, payerId: payerId, ownerUserId: budgetScope, currencyCode: "USD", locale: locale
            )) { error in
                XCTAssertEqual(error.localizedDescription, message)
            }
            XCTAssertThrowsError(try edit.insertTransaction(
                in: context, payerId: payerId, createdByUserId: nil, ownerUserId: budgetScope, currencyCode: "USD", locale: locale
            ))
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(original.title, "Dinner")
            XCTAssertEqual(original.amount, 10)
            XCTAssertEqual(Set(original.splits.map(\.id)), originalShareIDs)
            XCTAssertEqual(edit.title, "Unsaved edit")
            XCTAssertEqual(edit.amountText, invalid.total)
            XCTAssertEqual(edit.customAmounts, invalid.amounts)
            XCTAssertTrue(edit.isSplit)
        }

        try context.save()
        let reloadContext = ModelContext(store)
        let transactions = try reloadContext.fetch(FetchDescriptor<BudgetMate.Transaction>())
        XCTAssertEqual(transactions.count, 1)
        let reloaded = try XCTUnwrap(transactions.first)
        XCTAssertEqual(reloaded.title, "Dinner")
        XCTAssertEqual(reloaded.amount, 10)
        XCTAssertEqual(reloaded.splits.map(\.amount), [5, 5])
        XCTAssertEqual(Set(reloaded.splits.map(\.id)), originalShareIDs)
        XCTAssertEqual(try reloadContext.fetchCount(FetchDescriptor<TransactionSplit>()), 2)
    }

    func testIntentionalUnsplitCreationAndEditIgnoreStaleSplitInputs() throws {
        let store = try makeSplitTestStore()
        let context = store.mainContext
        let original = BudgetMateTestFixtures.equalSplitExpense(amount: 10)
        context.insert(original)
        try context.save()

        let locale = Locale(identifier: "en_US_POSIX")
        let draft = AddTransactionViewModel(transaction: original, locale: locale)
        draft.title = "Unsplit dinner"
        draft.amountText = "10.01"
        draft.isSplit = false
        draft.customAmounts.removeAll()
        let budgetScope = BudgetMateTestFixtures.sharedBudgetID.uuidString
        let payerId = BudgetMateTestFixtures.aliceMemberID
        let created = try draft.insertTransaction(
            in: context, payerId: payerId, createdByUserId: nil, ownerUserId: budgetScope, currencyCode: "USD", locale: locale
        )
        created.id = BudgetMateTestFixtures.expenseTransactionID
        created.createdAt = BudgetMateTestFixtures.referenceDate
        try draft.updateTransaction(
            original, in: context, payerId: payerId, ownerUserId: budgetScope, currencyCode: "USD", locale: locale
        )
        try context.save()

        let reloadContext = ModelContext(store)
        let transactions = try reloadContext.fetch(FetchDescriptor<BudgetMate.Transaction>())
        XCTAssertEqual(transactions.count, 2)
        XCTAssertEqual(transactions.map(\.createdByMemberId), [payerId, payerId])
        XCTAssertEqual(transactions.compactMap(\.amountMinorUnits), [1_001, 1_001])
        XCTAssertTrue(transactions.allSatisfy { !$0.isSplit })
        XCTAssertEqual(try reloadContext.fetchCount(FetchDescriptor<TransactionSplit>()), 0)
    }

    func testCustomEditUsesPersistedYenPrecisionAndEnteredShares() throws {
        let store = try makeSplitTestStore()
        let context = store.mainContext
        let original = BudgetMateTestFixtures.customSplitExpense(amount: 100)
        original.amountMinorUnits = 101
        original.currencyCode = "JPY"
        let payerId = BudgetMateTestFixtures.aliceMemberID
        for split in original.splits {
            split.amountMinorUnits = split.memberId == payerId ? 41 : 60
            split.currencyCode = "JPY"
        }
        context.insert(original)
        try context.save()

        let locale = Locale(identifier: "en_US_POSIX")
        let edit = AddTransactionViewModel(transaction: original, locale: locale)
        XCTAssertEqual(edit.amountText, "101")
        XCTAssertEqual(edit.customAmountText(for: payerId), "41")
        XCTAssertEqual(edit.customAmountText(for: BudgetMateTestFixtures.bobMemberID), "60")
        try edit.updateTransaction(
            original,
            in: context,
            payerId: payerId,
            ownerUserId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            currencyCode: "JPY",
            locale: locale
        )
        try context.save()

        let reloadContext = ModelContext(store)
        let reloaded = try XCTUnwrap(reloadContext.fetch(FetchDescriptor<BudgetMate.Transaction>()).first)
        XCTAssertEqual(reloaded.amountMinorUnits, 101)
        XCTAssertEqual(reloaded.currencyCode, "JPY")
        let shares = reloaded.splits.sorted { $0.memberId.uuidString < $1.memberId.uuidString }
        XCTAssertEqual(shares.map(\.memberId), [payerId, BudgetMateTestFixtures.bobMemberID])
        XCTAssertEqual(shares.compactMap(\.amountMinorUnits), [41, 60])
        XCTAssertEqual(shares.compactMap(\.currencyCode), ["JPY", "JPY"])
    }

    private func makeSplitTestStore() throws -> ModelContainer {
        let schema = BudgetMateSchema.current
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    func testExactMoneyLocalTransactionAndSplitMaterialization() throws {
        let viewModel = AddTransactionViewModel()
        viewModel.title = "CAD groceries"
        viewModel.amountText = "10.01"
        viewModel.isSplit = true
        viewModel.splitMethod = .equally
        viewModel.participants = [
            BudgetMateTestFixtures.aliceMemberID,
            BudgetMateTestFixtures.bobMemberID,
            BudgetMateTestFixtures.carolMemberID
        ]

        let transaction = try XCTUnwrap(
            viewModel.buildTransaction(
                addedBy: BudgetMateTestFixtures.alice,
                currencyCode: "CAD"
            )
        )
        XCTAssertEqual(transaction.amountMinorUnits, 1001)
        XCTAssertEqual(transaction.currencyCode, "CAD")

        let shares = try XCTUnwrap(
            viewModel.resolvedSplits(
                payerId: BudgetMateTestFixtures.aliceMemberID,
                currencyCode: "CAD"
            )
        )
        XCTAssertEqual(shares[0].amount, 3.34, accuracy: 0.0001)
        XCTAssertEqual(shares[1].amount, 3.34, accuracy: 0.0001)
        XCTAssertEqual(shares[2].amount, 3.33, accuracy: 0.0001)
    }

    func testCategoryBreakdownIsReadOnlyScopedToExpenseMonthAndBudget() throws {
        let scope = BudgetMateTestFixtures.sharedBudgetID.uuidString
        let january = BudgetMateTestFixtures.makeDate(year: 2025, month: 1, day: 15)
        let interval = try XCTUnwrap(BudgetMateTestFixtures.utcCalendar.dateInterval(of: .month, for: january))
        let inScope = BudgetMateTestFixtures.expense(
            title: "Groceries",
            amount: 12.34,
            category: .groceries,
            date: january
        )
        let income = BudgetMateTestFixtures.income(amount: 999)
        let otherScope = BudgetMateTestFixtures.expense(
            title: "Other household",
            amount: 88,
            category: .groceries,
            date: january
        )
        otherScope.ownerUserId = BudgetMateTestFixtures.personalBudgetID.uuidString

        let metrics = BudgetTabMetrics.compute(
            transactions: [inScope, income, otherScope],
            settlements: [],
            members: [],
            monthInterval: interval,
            currencyCode: "CAD",
            budgetScopeId: scope
        )
        let breakdown = metrics.categoryBreakdown(
            for: .groceries,
            budgetScopeId: scope
        )

        XCTAssertEqual(breakdown.transactions.map(\.id), [inScope.id])
        XCTAssertEqual(breakdown.total, 12.34, accuracy: 0.001)
    }

    func testMonthSelectionMovesAcrossYearBoundaryUsingItsCalendarTimeZone() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Kiritimati"))
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let referenceDate = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2024, month: 12, day: 15, hour: 12))
        )
        let store = MonthSelectionStore(calendar: calendar, referenceDate: referenceDate)

        XCTAssertEqual(store.selectedMonthKey, "2024-12")
        store.moveMonth(by: 1)
        XCTAssertEqual(store.selectedMonthKey, "2025-01")
        XCTAssertEqual(store.selectedYear, 2025)
        XCTAssertEqual(store.selectedMonthIndex, 0)

        store.moveMonth(by: -1)
        XCTAssertEqual(store.selectedMonthKey, "2024-12")
        XCTAssertEqual(store.selectedMonthTitle, "December 2024")
    }

    func testCustomSplitValidationRequiresTheEnteredSharesToMatchTotal() {
        let viewModel = AddTransactionViewModel()
        viewModel.isSplit = true
        viewModel.splitMethod = .custom
        viewModel.amountText = "100.00"
        viewModel.participants = [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID]
        viewModel.customAmounts = [
            BudgetMateTestFixtures.aliceMemberID: "40.00",
            BudgetMateTestFixtures.bobMemberID: "60.00"
        ]

        XCTAssertTrue(viewModel.isSplitValid)
        XCTAssertNil(viewModel.splitValidationMessage(currencyCode: "CAD", locale: Locale(identifier: "en_CA")))

        viewModel.updateCustomAmount("59.98", for: BudgetMateTestFixtures.bobMemberID)
        XCTAssertFalse(viewModel.isSplitValid)
        let addMoreMessage = viewModel.splitValidationMessage(
            currencyCode: "CAD",
            locale: Locale(identifier: "en_CA")
        )
        XCTAssertEqual(addMoreMessage, "Add $0.02 more to match the total.")
        XCTAssertTrue(addMoreMessage?.contains("$") ?? false)
        XCTAssertFalse(addMoreMessage?.contains("CAD") ?? true)
        XCTAssertFalse(addMoreMessage?.contains("CA$") ?? true)

        viewModel.amountText = "100,00"
        viewModel.customAmounts[BudgetMateTestFixtures.aliceMemberID] = "40,00"
        viewModel.updateCustomAmount("60,02", for: BudgetMateTestFixtures.bobMemberID)
        let overTotalMessage = viewModel.splitValidationMessage(
            currencyCode: "CAD",
            locale: Locale(identifier: "fr_CA")
        )
        XCTAssertEqual(overTotalMessage, "That's 0,02\u{00A0}$ over the total.")
        XCTAssertTrue(overTotalMessage?.contains("$") ?? false)
        XCTAssertFalse(overTotalMessage?.contains("CAD") ?? true)
        XCTAssertFalse(overTotalMessage?.contains("CA$") ?? true)
    }

    func testCustomSplitValidationKeepsNonCADCurrencyIdentity() {
        let viewModel = AddTransactionViewModel()
        viewModel.isSplit = true
        viewModel.splitMethod = .custom
        viewModel.amountText = "100.00"
        viewModel.participants = [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID]
        viewModel.customAmounts = [
            BudgetMateTestFixtures.aliceMemberID: "40.00",
            BudgetMateTestFixtures.bobMemberID: "59.98"
        ]

        let message = viewModel.splitValidationMessage(
            currencyCode: "EUR",
            locale: Locale(identifier: "en_US")
        )

        XCTAssertEqual(message, "Add €0.02 more to match the total.")
    }

    func testSettlementSuggestionsNetOpposingSplitBills() {
        let alicePaid = BudgetMateTestFixtures.equalSplitExpense(amount: 100, payerId: BudgetMateTestFixtures.aliceMemberID)
        let bobPaid = BudgetMateTestFixtures.equalSplitExpense(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000109")!,
            amount: 60,
            payerId: BudgetMateTestFixtures.bobMemberID
        )

        let suggestions = DashboardViewModel.settlements(
            transactions: [alicePaid, bobPaid],
            members: [BudgetMateTestFixtures.alice, BudgetMateTestFixtures.bob]
        )

        XCTAssertEqual(suggestions.count, 1)
        XCTAssertEqual(suggestions.first?.from.id, BudgetMateTestFixtures.bobMemberID)
        XCTAssertEqual(suggestions.first?.to.id, BudgetMateTestFixtures.aliceMemberID)
        XCTAssertEqual(suggestions.first?.amount ?? 0, 20, accuracy: 0.001)
    }

    func testSettlementBreakdownExplainsSharesAndRecordedSettlement() {
        let expense = BudgetMateTestFixtures.equalSplitExpense(amount: 100, payerId: BudgetMateTestFixtures.aliceMemberID)
        let settlement = BudgetMateTestFixtures.settlement(amount: 20)

        let items = DashboardViewModel.breakdown(
            from: BudgetMateTestFixtures.bob,
            to: BudgetMateTestFixtures.alice,
            transactions: [expense],
            settlements: [settlement]
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.filter { $0.kind == .debtorShare }.map(\.signedAmount), [50])
        XCTAssertEqual(items.filter { $0.kind == .settlement }.map(\.signedAmount), [-20])
        XCTAssertEqual(items.reduce(0) { $0 + $1.signedAmount }, 30, accuracy: 0.001)
    }

    func testDuplicateRowsKeepTheFirstStableIdentifierOccurrence() throws {
        let first = BudgetMateTestFixtures.expense(amount: 25)
        let duplicate = BudgetMateTestFixtures.expense(amount: 999)

        let result = [first, duplicate].deduplicatedByID()

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.id, first.id)
        XCTAssertEqual(try XCTUnwrap(result.first?.amount), 25, accuracy: 0.001)
    }

    func testJPYInputRejectsFractionalTextThenPreservesExactIntegerShares() throws {
        let viewModel = AddTransactionViewModel()
        viewModel.title = "Yen dinner"
        viewModel.amountText = "100.5"
        viewModel.isSplit = true
        viewModel.splitMethod = .equally
        viewModel.participants = [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID]
        viewModel.updateAmountText("100.5", currencyCode: "JPY")

        XCTAssertEqual(viewModel.amountText, "100.5")
        XCTAssertNil(viewModel.parsedAmount(currencyCode: "JPY"))
        XCTAssertNil(viewModel.resolvedSplits(
            payerId: BudgetMateTestFixtures.aliceMemberID,
            currencyCode: "JPY"
        ))

        viewModel.updateAmountText("101", currencyCode: "JPY")
        XCTAssertEqual(viewModel.amountText, "101")
        XCTAssertEqual(viewModel.parsedAmount(currencyCode: "JPY"), 101)
        let shares = try XCTUnwrap(viewModel.resolvedSplits(
            payerId: BudgetMateTestFixtures.aliceMemberID,
            currencyCode: "JPY"
        ))
        XCTAssertEqual(shares.map(\.amount).reduce(0, +), 101, accuracy: 0.001)
        let exactShares = try XCTUnwrap(viewModel.resolvedMoneySplits(
            payerId: BudgetMateTestFixtures.aliceMemberID,
            currencyCode: "JPY"
        ))
        XCTAssertEqual(exactShares.map(\.money.minorUnits).reduce(0, +), 101)
    }

    func testJPYProgrammaticFractionalCustomSplitIsRejectedWithoutDoubleTolerance() {
        let viewModel = AddTransactionViewModel()
        viewModel.title = "Yen split"
        viewModel.amountText = "100"
        viewModel.isSplit = true
        viewModel.splitMethod = .custom
        viewModel.participants = [BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID]
        viewModel.customAmounts = [
            BudgetMateTestFixtures.aliceMemberID: "50.5",
            BudgetMateTestFixtures.bobMemberID: "49.5"
        ]

        XCTAssertFalse(viewModel.isSplitValid(currencyCode: "JPY"))
        XCTAssertNil(viewModel.resolvedMoneySplits(
            payerId: BudgetMateTestFixtures.aliceMemberID,
            currencyCode: "JPY"
        ))
    }

    func testBudgetAggregateOverflowIsAnomalyAndNotAnOrdinaryZero() throws {
        let first = BudgetMateTestFixtures.expense(amount: 1, date: BudgetMateTestFixtures.referenceDate)
        let second = BudgetMateTestFixtures.expense(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000115")!,
            amount: 1,
            date: BudgetMateTestFixtures.referenceDate
        )
        first.amountMinorUnits = Int64.max
        first.currencyCode = "USD"
        second.amountMinorUnits = 1
        second.currencyCode = "USD"
        let interval = try XCTUnwrap(
            BudgetMateTestFixtures.utcCalendar.dateInterval(of: .month, for: BudgetMateTestFixtures.referenceDate)
        )

        let metrics = BudgetTabMetrics.compute(
            transactions: [first, second],
            settlements: [],
            members: [BudgetMateTestFixtures.alice],
            monthInterval: interval,
            currencyCode: "USD",
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            calendar: BudgetMateTestFixtures.utcCalendar
        )

        XCTAssertEqual(metrics.totalExpenses, 0, accuracy: 0.001)
        XCTAssertTrue(metrics.anomalies.contains {
            $0.sourceID == "budget-total" && $0.reason == .arithmeticOverflow
        })
    }

    func testBudgetCategoryBreakdownCarriesAggregateAnomalyForDrillDownNotice() {
        let first = BudgetMateTestFixtures.expense(amount: 1, category: .groceries)
        let second = BudgetMateTestFixtures.expense(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000116")!,
            amount: 1,
            category: .groceries
        )
        first.amountMinorUnits = Int64.max
        first.currencyCode = "USD"
        second.amountMinorUnits = 1
        second.currencyCode = "USD"

        let breakdown = BudgetCategoryTransactionBreakdown(
            categoryRawValue: TransactionCategory.groceries.rawValue,
            budgetScopeId: BudgetMateTestFixtures.sharedBudgetID.uuidString,
            sourceTransactions: [first, second],
            currencyCode: "USD"
        )

        XCTAssertEqual(breakdown.total, 0, accuracy: 0.001)
        XCTAssertTrue(breakdown.anomalies.contains {
            $0.sourceID == "category-groceries" && $0.reason == .arithmeticOverflow
        })
    }

    func testExactCurrencyMismatchIsSurfacedAndExcludedFromTotals() {
        let transaction = BudgetMateTestFixtures.expense(amount: 10)
        transaction.amountMinorUnits = 1_000
        transaction.currencyCode = "JPY"

        let totals = DashboardViewModel.totals(
            transactions: [transaction],
            monthlyBudget: 100,
            currencyCode: "USD"
        )

        XCTAssertEqual(totals.totalExpenses, 0, accuracy: 0.001)
        XCTAssertEqual(totals.anomalies.first?.reason, .currencyMismatch)
        XCTAssertFalse(totals.anomalies.isEmpty)
    }

    func testJPYSettlementSuggestionCarriesMinorUnitsWithoutCentsConversion() {
        let expense = BudgetMateTestFixtures.equalSplitExpense(amount: 100, payerId: BudgetMateTestFixtures.aliceMemberID)
        for split in expense.splits {
            split.amountMinorUnits = 50
            split.currencyCode = "JPY"
        }
        expense.amountMinorUnits = 100
        expense.currencyCode = "JPY"

        let result = DashboardViewModel.settlementsResult(
            splitExpenses: [expense],
            members: [BudgetMateTestFixtures.alice, BudgetMateTestFixtures.bob],
            currencyCode: "JPY"
        )

        XCTAssertEqual(result.suggestions.first?.amountMinorUnits, 50)
        XCTAssertEqual(result.suggestions.first?.currencyCode, "JPY")
        XCTAssertEqual(result.suggestions.first?.amount ?? 0, 50, accuracy: 0.001)
        XCTAssertTrue(result.anomalies.isEmpty)
    }

    func testUTCMinusTwelveMonthSelectionMovesAcrossYearBoundary() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -12 * 60 * 60))
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let referenceDate = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 12, day: 31, hour: 23)))
        let store = MonthSelectionStore(calendar: calendar, referenceDate: referenceDate)

        XCTAssertEqual(store.selectedMonthKey, "2024-12")
        store.moveMonth(by: 1)
        XCTAssertEqual(store.selectedMonthKey, "2025-01")
        store.moveMonth(by: -1)
        XCTAssertEqual(store.selectedMonthKey, "2024-12")
    }

    func testFinancialFingerprintChangesWhenExactMoneyFieldsChange() {
        let transaction = BudgetMateTestFixtures.expense(amount: 10)
        let initial = FinancialDataFingerprint.hash(transactions: [transaction], settlements: [])
        transaction.amountMinorUnits = 1_000
        transaction.currencyCode = "CAD"
        let changed = FinancialDataFingerprint.hash(transactions: [transaction], settlements: [])

        XCTAssertNotEqual(initial, changed)
    }

    func testDefaultSplitParticipantsExcludeInvitedMembers() {
        let invited = BudgetMember(
            id: BudgetMateTestFixtures.invitedMemberID,
            displayName: "Jordan Jones",
            initials: "JJ",
            color: "#22C55E",
            inviteStatus: .invited
        )

        let ids = AddTransactionView.defaultSplitParticipantIDs(
            from: [BudgetMateTestFixtures.alice, BudgetMateTestFixtures.bob, invited]
        )

        XCTAssertEqual(
            ids,
            Set([BudgetMateTestFixtures.aliceMemberID, BudgetMateTestFixtures.bobMemberID])
        )
        XCTAssertFalse(ids.contains(BudgetMateTestFixtures.invitedMemberID))
    }

    func testFinancialFingerprintChangesWhenSplitMemberOrLegacyAmountChanges() {
        let transaction = BudgetMateTestFixtures.equalSplitExpense()
        let initial = FinancialDataFingerprint.hash(transactions: [transaction], settlements: [])

        transaction.splits[0].memberId = BudgetMateTestFixtures.carolMemberID
        let memberChanged = FinancialDataFingerprint.hash(transactions: [transaction], settlements: [])
        XCTAssertNotEqual(initial, memberChanged)

        transaction.splits[0].amount = 51
        let amountChanged = FinancialDataFingerprint.hash(transactions: [transaction], settlements: [])
        XCTAssertNotEqual(memberChanged, amountChanged)
    }
}
