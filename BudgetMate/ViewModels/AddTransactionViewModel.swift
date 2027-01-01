import Foundation
import SwiftData

@MainActor
final class AddTransactionViewModel: ObservableObject {
    @Published var type: TransactionType = .expense {
        didSet {
            ensureCategoryMatchesType()
        }
    }
    @Published var title: String = ""
    @Published var amountText: String = ""
    @Published var category: TransactionCategory = .other
    @Published var paymentMethod: PaymentMethod = .card
    @Published var date: Date = .now
    @Published var repeatsMonthly: Bool = false
    @Published var hasRecurrenceEndDate: Bool = false
    @Published var recurrenceEndDate: Date = Calendar.current.date(byAdding: .year, value: 1, to: .now) ?? .now
    @Published private var customExpenseCategories: [TransactionCategory] = []
    @Published private var hiddenExpenseCategoryRawValues: Set<String> = []

    // Split state (expenses only).
    @Published var isSplit: Bool = false
    @Published var splitMethod: SplitMethod = .equally
    @Published var participants: Set<UUID> = []
    @Published var customAmounts: [UUID: String] = [:]

    var availableCategories: [TransactionCategory] {
        if type == .expense {
            let builtInCategories = TransactionCategory.expenseCategories
                .filter { !hiddenExpenseCategoryRawValues.contains($0.rawValue) }
            return builtInCategories + customExpenseCategories
        }

        return TransactionCategory.incomeCategories
    }

    var isSplittable: Bool { type == .expense }

    init(transaction: Transaction? = nil, locale: Locale = .current) {
        guard let transaction else { return }
        type = transaction.type
        title = transaction.title
        let transactionCurrencyCode = transaction.currencyCode ?? CurrencyOption.usd.code
        amountText = Self.editableAmountText(
            transaction.amount,
            minorUnits: transaction.currencyCode == nil ? nil : transaction.amountMinorUnits,
            currencyCode: transactionCurrencyCode,
            locale: locale
        )
        category = transaction.category
        paymentMethod = transaction.paymentMethod ?? .card
        date = transaction.date
        repeatsMonthly = transaction.isMonthlyRecurring
        if let endDate = transaction.recurrenceEndDate {
            hasRecurrenceEndDate = true
            recurrenceEndDate = endDate
        }

        if transaction.isSplit {
            isSplit = true
            splitMethod = .custom
            participants = Set(transaction.splits.map(\.memberId))
            customAmounts = Dictionary(
                transaction.splits.map {
                    ($0.memberId, Self.editableAmountText(
                        $0.amount,
                        minorUnits: $0.currencyCode == nil ? nil : $0.amountMinorUnits,
                        currencyCode: $0.currencyCode ?? transactionCurrencyCode,
                        locale: locale
                    ))
                },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    var canSave: Bool {
        canSave(currencyCode: CurrencyOption.usd.code)
    }

    func canSave(currencyCode: String, locale: Locale = .current) -> Bool {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              parsedMoney(currencyCode: currencyCode, locale: locale) != nil else { return false }
        return isSplitValid(currencyCode: currencyCode, locale: locale)
    }

    var parsedAmount: Double? {
        parsedAmount(currencyCode: CurrencyOption.usd.code, locale: .current)
    }

    func parsedAmount(currencyCode: String, locale: Locale = .current) -> Double? {
        parsedMoney(currencyCode: currencyCode, locale: locale).map(MoneyAccounting.doubleValue(of:))
    }

    func updateAmountText(_ text: String, currencyCode: String = CurrencyOption.usd.code) {
        amountText = text
    }

    func customAmountText(for memberId: UUID) -> String {
        customAmounts[memberId] ?? ""
    }

    func updateCustomAmount(_ text: String, for memberId: UUID, currencyCode: String = CurrencyOption.usd.code) {
        customAmounts[memberId] = text
    }

    // MARK: - Split helpers

    /// Sum of the amounts typed into the custom split fields for participants.
    func customSplitTotal(currencyCode: String) -> Double {
        guard let money = customSplitMoneyTotal(currencyCode: currencyCode) else { return 0 }
        return MoneyAccounting.doubleValue(of: money)
    }

    func customSplitMoneyTotal(currencyCode: String, locale: Locale = .current) -> Money? {
        guard !participants.isEmpty,
              let shares = customShares(for: sortedParticipants, currencyCode: currencyCode, locale: locale) else {
            return nil
        }
        return MoneyAccounting.sum(shares.map(\.money), currencyCode: currencyCode)
    }

    var isSplitValid: Bool {
        isSplitValid(currencyCode: CurrencyOption.usd.code)
    }

    func isSplitValid(currencyCode: String, locale: Locale = .current) -> Bool {
        guard isSplit, isSplittable else { return true }
        guard !participants.isEmpty,
              let totalMoney = parsedMoney(currencyCode: currencyCode, locale: locale) else { return false }
        switch splitMethod {
        case .equally:
            return totalMoney.minorUnits >= Int64(participants.count)
        case .custom:
            return customSplitMoneyTotal(currencyCode: currencyCode, locale: locale) == totalMoney
        }
    }

    var splitValidationMessage: String? {
        splitValidationMessage(currencyCode: CurrencyOption.usd.code)
    }

    func splitValidationMessage(currencyCode: String, locale: Locale = .current) -> String? {
        guard isSplit, isSplittable else { return nil }
        if participants.isEmpty { return "Select at least one member to split with." }
        guard let totalMoney = parsedMoney(currencyCode: currencyCode, locale: locale) else { return "Enter an amount to split." }
        switch splitMethod {
        case .equally:
            return totalMoney.minorUnits < Int64(participants.count) ? "Increase the amount or select fewer members." : nil
        case .custom:
            guard let splitMoney = customSplitMoneyTotal(currencyCode: currencyCode, locale: locale) else {
                return "Enter a valid amount greater than zero for each member."
            }
            let difference = totalMoney.minorUnits - splitMoney.minorUnits
            guard difference != 0 else { return nil }
            let rendered = CurrencyFormatter.amountString(
                abs(difference),
                currencyCode: currencyCode,
                locale: locale
            )
            if difference > 0 {
                return "Add \(rendered) more to match the total."
            } else {
                return "That's \(rendered) over the total."
            }
        }
    }

    /// Resolves the final per-member shares. `payerId` receives any rounding
    /// remainder first for equal splits. If the payer is excluded, shares
    /// receive remainder units in UUID order.
    func resolvedSplits(
        payerId: UUID,
        currencyCode: String = CurrencyOption.usd.code
    ) -> [(memberId: UUID, amount: Double)]? {
        guard let exactSplits = resolvedMoneySplits(payerId: payerId, currencyCode: currencyCode) else { return nil }
        return exactSplits.map { ($0.memberId, MoneyAccounting.doubleValue(of: $0.money)) }
    }

    func resolvedMoneySplits(
        payerId: UUID,
        currencyCode: String = CurrencyOption.usd.code
    ) -> [(memberId: UUID, money: Money)]? {
        guard isSplit, isSplittable, let totalMoney = parsedMoney(currencyCode: currencyCode) else { return nil }
        return validatedShares(for: totalMoney, payerId: payerId, locale: .current)
    }

    private typealias Share = (memberId: UUID, money: Money)

    private var sortedParticipants: [UUID] {
        participants.sorted { $0.uuidString < $1.uuidString }
    }

    private func validatedShares(for total: Money, payerId: UUID, locale: Locale) -> [Share]? {
        let sortedIDs = sortedParticipants
        guard let firstParticipant = sortedIDs.first else { return nil }
        let remainderRecipient = participants.contains(payerId) ? payerId : firstParticipant
        let ids = [remainderRecipient] + sortedIDs.filter { $0 != remainderRecipient }

        let shares: [Share]
        switch splitMethod {
        case .custom:
            guard let custom = customShares(for: ids, currencyCode: total.currencyCode, locale: locale) else {
                return nil
            }
            shares = custom
        case .equally:
            guard let allocations = try? total.allocatedEqually(among: ids, payerID: remainderRecipient) else {
                return nil
            }
            shares = ids.compactMap { id in
                guard let share = allocations[id] else { return nil }
                return (id, share)
            }
        }

        guard shares.count == ids.count,
              shares.allSatisfy({ $0.money.minorUnits > 0 }),
              MoneyAccounting.sum(shares.map(\.money), currencyCode: total.currencyCode) == total else {
            return nil
        }
        return shares
    }

    private func customShares(for ids: [UUID], currencyCode: String, locale: Locale) -> [Share]? {
        var shares: [Share] = []
        for id in ids {
            guard let text = customAmounts[id], Self.isPlainMoneyInput(text),
                  let money = try? Money.parse(text, currencyCode: currencyCode, locale: locale),
                  money.minorUnits > 0 else { return nil }
            shares.append((id, money))
        }
        return shares
    }

    private enum SavePreparationError: LocalizedError {
        case invalidDetails
        case invalidSplit(String)

        var errorDescription: String? {
            switch self {
            case .invalidDetails: return "Enter a title and a valid transaction amount."
            case .invalidSplit(let message): return message
            }
        }
    }

    private func prepareSave(
        payerId: UUID,
        currencyCode: String,
        locale: Locale
    ) throws -> (amount: Money, shares: [Share]) {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let amount = parsedMoney(currencyCode: currencyCode, locale: locale) else {
            throw SavePreparationError.invalidDetails
        }
        guard isSplit, isSplittable else { return (amount, []) }
        guard let shares = validatedShares(for: amount, payerId: payerId, locale: locale) else {
            throw SavePreparationError.invalidSplit(
                splitValidationMessage(currencyCode: currencyCode, locale: locale)
                    ?? "Couldn't calculate every split share. Review the split and try again."
            )
        }
        return (amount, shares)
    }

    func insertTransaction(
        in context: ModelContext,
        payerId: UUID,
        createdByUserId: UUID?,
        ownerUserId: String,
        currencyCode: String,
        locale: Locale = .current
    ) throws -> Transaction {
        let prepared = try prepareSave(payerId: payerId, currencyCode: currencyCode, locale: locale)
        let transaction = buildTransaction(
            payerId: payerId,
            createdByUserId: createdByUserId,
            money: prepared.amount,
            date: date
        )
        transaction.ownerUserId = ownerUserId
        context.insert(transaction)
        transaction.splits = insertSplits(prepared.shares, in: context)
        return transaction
    }

    func updateTransaction(
        _ transaction: Transaction,
        in context: ModelContext,
        payerId: UUID,
        ownerUserId: String,
        currencyCode: String,
        locale: Locale = .current
    ) throws {
        let prepared = try prepareSave(payerId: payerId, currencyCode: currencyCode, locale: locale)
        applyChanges(to: transaction, payerId: payerId, money: prepared.amount)
        transaction.ownerUserId = ownerUserId
        let previousSplits = transaction.splits
        transaction.splits = insertSplits(prepared.shares, in: context)
        for split in previousSplits {
            context.delete(split)
        }
    }

    private func insertSplits(_ shares: [Share], in context: ModelContext) -> [TransactionSplit] {
        shares.map { share in
            let split = TransactionSplit(
                memberId: share.memberId,
                amount: MoneyAccounting.doubleValue(of: share.money),
                amountMinorUnits: share.money.minorUnits,
                currencyCode: share.money.currencyCode
            )
            context.insert(split)
            return split
        }
    }

    func buildTransaction(
        addedBy member: BudgetMember,
        createdByUserId: UUID? = nil,
        currencyCode: String = CurrencyOption.usd.code,
        date: Date? = nil
    ) -> Transaction? {
        guard let prepared = try? prepareSave(payerId: member.id, currencyCode: currencyCode, locale: .current) else {
            return nil
        }
        return buildTransaction(
            payerId: member.id,
            createdByUserId: createdByUserId,
            money: prepared.amount,
            date: date ?? self.date
        )
    }

    private func buildTransaction(payerId: UUID, createdByUserId: UUID?, money: Money, date: Date) -> Transaction {
        let transaction = Transaction(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            amount: MoneyAccounting.doubleValue(of: money),
            amountMinorUnits: money.minorUnits,
            currencyCode: money.currencyCode,
            type: type,
            category: category,
            paymentMethod: paymentMethod,
            createdByMemberId: payerId,
            createdByUserId: createdByUserId,
            date: date,
            recurrenceRule: recurrenceRule
        )
        transaction.needsSync = true
        return transaction
    }

    func applyChanges(
        to transaction: Transaction,
        paidBy member: BudgetMember,
        currencyCode: String = CurrencyOption.usd.code
    ) {
        guard let prepared = try? prepareSave(payerId: member.id, currencyCode: currencyCode, locale: .current) else {
            return
        }
        applyChanges(to: transaction, payerId: member.id, money: prepared.amount)
    }

    private func applyChanges(to transaction: Transaction, payerId: UUID, money: Money) {
        transaction.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        transaction.amount = MoneyAccounting.doubleValue(of: money)
        transaction.amountMinorUnits = money.minorUnits
        transaction.currencyCode = money.currencyCode
        transaction.type = type
        transaction.category = category
        transaction.paymentMethod = paymentMethod
        transaction.createdByMemberId = payerId
        transaction.date = date
        transaction.recurrenceRule = recurrenceRule
        transaction.needsSync = true
    }

    func updateAvailableExpenseCategories(from settings: BudgetSettings) {
        hiddenExpenseCategoryRawValues = Set(
            settings.categoryBudgets.keys.compactMap { key in
                guard TransactionCategory.isHiddenMarkerKey(key) else { return nil }
                return String(key.dropFirst(TransactionCategory.hiddenCategoryPrefix.count))
            }
        )
        customExpenseCategories = settings.legacyCategoryBudgets.keys
            .filter { key in
                !TransactionCategory.builtInRawValues.contains(key) &&
                !BudgetSettings.isInternalBudgetKey(key)
            }
            .map(TransactionCategory.init(rawValue:))
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        ensureCategoryMatchesType()
    }

    private var recurrenceRule: String? {
        guard repeatsMonthly else { return nil }
        return Transaction.monthlyRecurrenceRule(until: hasRecurrenceEndDate ? recurrenceEndDate : nil)
    }

    private func parsedMoney(currencyCode: String, locale: Locale = .current) -> Money? {
        guard Self.isPlainMoneyInput(amountText), let money = try? Money.parse(
            amountText,
            currencyCode: currencyCode,
            locale: locale
        ), money.minorUnits > 0 else { return nil }
        return money
    }

    private static func editableAmountText(
        _ amount: Double,
        minorUnits: Int64?,
        currencyCode: String,
        locale: Locale
    ) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        let fractionDigits = (try? CurrencyMetadata(code: currencyCode))?.fractionDigits ?? 2
        formatter.minimumFractionDigits = fractionDigits
        formatter.maximumFractionDigits = fractionDigits
        let number: NSNumber
        if let minorUnits {
            number = NSDecimalNumber(
                mantissa: minorUnits.magnitude,
                exponent: -Int16(fractionDigits),
                isNegative: minorUnits < 0
            )
        } else {
            number = NSNumber(value: amount)
        }
        return formatter.string(from: number) ?? number.stringValue
    }

    private func ensureCategoryMatchesType() {
        if !availableCategories.contains(category) {
            category = availableCategories.first ?? .other
        }
    }

    private static func isPlainMoneyInput(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy {
            $0.isNumber || $0 == "." || $0 == "," || $0.isWhitespace
        }
    }
}
