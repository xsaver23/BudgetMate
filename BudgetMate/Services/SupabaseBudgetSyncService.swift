import Foundation
import Supabase
import SwiftData

struct CloudBudgetSyncSummary {
    let syncedSettings: Bool
    let pushedSettings: Bool
    let pushedMembers: Int
    let pulledMembers: Int
    let pushedTransactions: Int
    let pulledTransactions: Int
    let pushedSettlements: Int
    let pulledSettlements: Int
    /// Cloud state observed during this sync, so callers can refresh app
    /// state without issuing extra fetches afterwards.
    var settings: BudgetSettings?
    var members: [BudgetMember] = []
    var deferredFinancialWrites = false
    var hasFinancialConflicts = false
    var ambiguousFinancialRows = false

    var message: String {
        if hasFinancialConflicts || ambiguousFinancialRows {
            return "Cloud data refreshed. Some local changes still need review."
        }
        if deferredFinancialWrites { return SharedDataSafetyGate.readOnlyMessage }
        let settingsText = syncedSettings ? "settings, " : ""
        let memberCount = max(pushedMembers, pulledMembers)
        let transactionCount = max(pushedTransactions, pulledTransactions)
        let settlementCount = max(pushedSettlements, pulledSettlements)

        if settlementCount > 0 {
            return "Cloud sync is up to date. Checked \(settingsText)\(memberCount) member\(memberCount == 1 ? "" : "s"), \(transactionCount) transaction\(transactionCount == 1 ? "" : "s"), and \(settlementCount) settle-up record\(settlementCount == 1 ? "" : "s")."
        }

        return "Cloud sync is up to date. Checked \(settingsText)\(memberCount) member\(memberCount == 1 ? "" : "s") and \(transactionCount) transaction\(transactionCount == 1 ? "" : "s")."
    }
}

struct CloudCurrencyBaselineSnapshot {
    let settings: BudgetSettings?
    let hasTransactionOrSplit: Bool
    let hasSettlement: Bool

    var hasFinancialHistory: Bool {
        settings?.categoryBudgets.isEmpty == false ||
            hasTransactionOrSplit ||
            hasSettlement
    }
}

private struct CloudRecordIdentityRow: Decodable {
    let id: UUID
}

/// The money bridge shares Gate C's readiness/configuration contract, so it
/// cannot be enabled independently of the safety RPC rollout.
enum MoneyServerBridgeRollout {
    static var isEnabled: Bool { isEnabled(configuration: .current) }

    static func isEnabled(configuration: GateCClientRolloutConfiguration) -> Bool {
        configuration.isEnabled
    }
}

enum SharedDataSafetyMutationRPC {
    case transaction
    case settlement

    var name: String {
        switch self {
        case .transaction:
            return "mutate_budget_transaction"
        case .settlement:
            return "mutate_budget_settlement"
        }
    }
}

struct SharedDataSafetyMutationResult: Decodable, Equatable {
    let recordId: UUID
    let rowVersion: Int64
    let deleted: Bool
    let replayed: Bool

    enum CodingKeys: String, CodingKey {
        case recordId = "record_id"
        case rowVersion = "row_version"
        case deleted
        case replayed
    }
}

private struct SharedDataSafetyMutationParameters<Payload: Encodable>: Encodable {
    let budgetId: UUID
    let recordId: UUID
    let expectedRowVersion: Int64
    let clientMutationId: UUID
    let operation: String
    let payload: Payload

    enum CodingKeys: String, CodingKey {
        case budgetId = "p_budget_id"
        case recordId = "p_record_id"
        case expectedRowVersion = "p_expected_row_version"
        case clientMutationId = "p_client_mutation_id"
        case operation = "p_operation"
        case payload = "p_payload"
    }
}

private struct EmptySharedDataSafetyPayload: Encodable {}

struct TransactionMutationPayload: Codable, Equatable {
    let title: String
    let amount: Decimal
    let amountMinorUnits: Int64?
    let currencyCode: String?
    let type: String
    let category: String
    let paymentMethod: String?
    let createdByMemberId: UUID
    let date: String
    let occurredOn: String
    let createdAt: String
    let recurrenceRule: String?
    private(set) var splits: [TransactionMutationSplitPayload]
    private(set) var splitsMinorUnits: [CloudTransactionSplitMoneyRow]?

    // SwiftData relationships are unordered. Normalize only for local
    // comparison, never change the order of an idempotent retry's payload.
    var comparable: Self {
        var copy = self
        copy.splits.sort { $0.id.uuidString < $1.id.uuidString }
        copy.splitsMinorUnits?.sort { $0.id.uuidString < $1.id.uuidString }
        return copy
    }

    enum CodingKeys: String, CodingKey {
        case title, amount, type, category, splits
        case amountMinorUnits = "amount_minor_units"
        case currencyCode = "currency_code"
        case paymentMethod = "payment_method"
        case createdByMemberId = "created_by_member_id"
        case date
        case occurredOn = "occurred_on"
        case createdAt = "created_at"
        case recurrenceRule = "recurrence_rule"
        case splitsMinorUnits = "splits_minor_units"
    }

    init(transaction: Transaction, memberAliases: [UUID: UUID] = [:]) {
        let normalizedAmount = ServerMoneyPayloadNormalizer.canonicalMoney(
            transaction.amount,
            minorUnits: transaction.amountMinorUnits,
            currencyCode: transaction.currencyCode
        )
        title = transaction.title
        amount = normalizedAmount.amount
        amountMinorUnits = normalizedAmount.minorUnits
        currencyCode = normalizedAmount.currencyCode
        type = transaction.type.rawValue
        category = transaction.category.rawValue
        paymentMethod = transaction.paymentMethod?.rawValue
        createdByMemberId = CloudTransactionRow.resolvedMemberId(transaction.createdByMemberId, aliases: memberAliases)
        date = CloudISO8601DateCodec.string(from: transaction.date)
        occurredOn = CloudISO8601DateCodec.localDateString(from: transaction.date)
        createdAt = CloudISO8601DateCodec.string(from: transaction.createdAt)
        recurrenceRule = transaction.recurrenceRule
        let normalizedSplits = transaction.splits.map { split in
            (
                split,
                ServerMoneyPayloadNormalizer.canonicalMoney(
                    split.amount,
                    minorUnits: split.amountMinorUnits,
                    currencyCode: split.currencyCode ?? normalizedAmount.currencyCode
                )
            )
        }
        splits = normalizedSplits.map { split, money in
            TransactionMutationSplitPayload(
                id: split.id,
                memberId: CloudTransactionRow.resolvedMemberId(split.memberId, aliases: memberAliases),
                amount: money.amount
            )
        }
        let exactSplits = normalizedSplits.compactMap { split, money -> CloudTransactionSplitMoneyRow? in
            guard let amountMinorUnits = money.minorUnits,
                  let currencyCode = money.currencyCode else { return nil }
            return CloudTransactionSplitMoneyRow(
                id: split.id,
                memberId: CloudTransactionRow.resolvedMemberId(split.memberId, aliases: memberAliases),
                amountMinorUnits: amountMinorUnits,
                currencyCode: currencyCode
            )
        }
        splitsMinorUnits = exactSplits.count == transaction.splits.count ? exactSplits : nil
    }
}

/// The mutation RPC validates that compatibility amounts have no fractional
/// precision beyond a cent. Encoding a Swift `Double` can expose its binary
/// approximation (for example, 22.58 as 22.580000000000002), so mutation
/// payloads use `Decimal` even while local legacy models still store `Double`.
struct TransactionMutationSplitPayload: Codable, Equatable {
    let id: UUID
    let memberId: UUID
    let amount: Decimal

    enum CodingKeys: String, CodingKey {
        case id
        case memberId = "member_id"
        case amount
    }
}

struct SettlementMutationPayload: Codable, Equatable {
    let fromMemberId: UUID
    let toMemberId: UUID
    let amount: Decimal
    let amountMinorUnits: Int64?
    let currencyCode: String?
    let date: String
    let occurredOn: String

    enum CodingKeys: String, CodingKey {
        case amount, date
        case fromMemberId = "from_member_id"
        case toMemberId = "to_member_id"
        case amountMinorUnits = "amount_minor_units"
        case currencyCode = "currency_code"
        case occurredOn = "occurred_on"
    }

    init(settlement: Settlement, memberAliases: [UUID: UUID] = [:]) {
        let normalizedAmount = ServerMoneyPayloadNormalizer.canonicalMoney(
            settlement.amount,
            minorUnits: settlement.amountMinorUnits,
            currencyCode: settlement.currencyCode
        )
        fromMemberId = CloudTransactionRow.resolvedMemberId(settlement.fromMemberId, aliases: memberAliases)
        toMemberId = CloudTransactionRow.resolvedMemberId(settlement.toMemberId, aliases: memberAliases)
        amount = normalizedAmount.amount
        amountMinorUnits = normalizedAmount.minorUnits
        currencyCode = normalizedAmount.currencyCode
        date = CloudISO8601DateCodec.string(from: settlement.date)
        occurredOn = CloudISO8601DateCodec.localDateString(from: settlement.date)
    }
}

/// Produces the compatibility numeric value required by the server while the
/// exact-money and legacy columns coexist. Exact minor units are authoritative;
/// older rows are rounded through Decimal rather than binary floating point.
enum ServerMoneyPayloadNormalizer {
    private static let legacyFractionDigits = ValidatedLegacyFractionDigits(2)!

    struct CanonicalMoney {
        let amount: Decimal
        let minorUnits: Int64?
        let currencyCode: String?
    }

    /// Repairs the compatibility and exact fields as one unit. Some upgraded
    /// local rows can contain a positive legacy amount alongside a stale zero
    /// exact value. Trusting that zero would turn a valid expense into a zero
    /// server write and violate the production positive-amount constraint.
    static func canonicalMoney(
        _ legacyAmount: Double,
        minorUnits: Int64?,
        currencyCode: String?
    ) -> CanonicalMoney {
        if let minorUnits,
           minorUnits > 0,
           let currencyCode,
           let exact = try? Money(minorUnits: minorUnits, currencyCode: currencyCode) {
            return CanonicalMoney(
                amount: decimalAmount(
                    minorUnits: exact.minorUnits,
                    fractionDigits: (try? CurrencyMetadata(code: exact.currencyCode))?.fractionDigits ?? 2
                ),
                minorUnits: exact.minorUnits,
                currencyCode: exact.currencyCode
            )
        }

        if let currencyCode,
           let metadata = try? CurrencyMetadata(code: currencyCode),
           let fractionDigits = ValidatedLegacyFractionDigits(metadata.fractionDigits),
           case .success(let repairedMinorUnits) = LegacyDoubleMoneyConverter.convert(
                legacyAmount,
                fractionDigits: fractionDigits
           ),
           repairedMinorUnits > 0,
           let repaired = try? Money(
                minorUnits: repairedMinorUnits,
                currencyCode: metadata.code
           ) {
            return CanonicalMoney(
                amount: decimalAmount(
                    minorUnits: repaired.minorUnits,
                    fractionDigits: metadata.fractionDigits
                ),
                minorUnits: repaired.minorUnits,
                currencyCode: repaired.currencyCode
            )
        }

        guard case .success(let cents) = LegacyDoubleMoneyConverter.convert(
            legacyAmount,
            fractionDigits: legacyFractionDigits
        ) else {
            return CanonicalMoney(
                amount: Decimal(string: String(legacyAmount), locale: Locale(identifier: "en_US_POSIX")) ?? 0,
                minorUnits: nil,
                currencyCode: nil
            )
        }
        return CanonicalMoney(
            amount: decimalAmount(minorUnits: cents, fractionDigits: 2),
            minorUnits: nil,
            currencyCode: nil
        )
    }

    static func canonicalLegacyAmount(
        _ legacyAmount: Double,
        minorUnits: Int64?,
        currencyCode: String?
    ) -> Double {
        NSDecimalNumber(decimal: canonicalMoney(
            legacyAmount,
            minorUnits: minorUnits,
            currencyCode: currencyCode
        ).amount).doubleValue
    }

    private static func decimalAmount(
        minorUnits: Int64,
        fractionDigits: Int
    ) -> Decimal {
        var divisor = Decimal(1)
        for _ in 0..<fractionDigits {
            divisor *= 10
        }
        return Decimal(minorUnits) / divisor
    }
}

enum GateDControlledBetaPolicy {
    static var allowsSharedBudgetInvites: Bool { false }
    static var allowsSharedBudgetLeave: Bool { false }
}

enum SupabaseBudgetSyncError: LocalizedError {
    case missingUser
    case notBudgetOwner
    case sharedBudgetInvitesUnavailable
    case sharedBudgetLeaveUnavailable
    case invalidCloudDate(String)
    case incompleteCloudPage
    case invalidCloudMoneyContract
    case invalidLocalMoneyAmount
    case sharedDataSafetyDisabled
    case sharedDataMutationConflict
    case idempotencyMismatch
    case remoteDeleted
    case mutationRecordNotFound
    case invalidMemberReference
    case memberReferenceForbidden
    case financialWriteForbidden
    case unsafePendingDeletion

    var errorDescription: String? {
        switch self {
        case .missingUser:
            return "Sign in again before syncing."
        case .notBudgetOwner:
            return "Only the household owner can invite members."
        case .sharedBudgetInvitesUnavailable:
            return "Household invites are temporarily unavailable in this beta."
        case .sharedBudgetLeaveUnavailable:
            return "Leaving a shared budget is temporarily unavailable in this beta."
        case .invalidCloudDate(let value):
            return "Cloud data has an invalid date: \(value)."
        case .incompleteCloudPage:
            return "Cloud data could not be read completely. Refresh before trying again."
        case .invalidCloudMoneyContract:
            return "Cloud data has inconsistent exact-money fields."
        case .invalidLocalMoneyAmount:
            return "A saved transaction had an amount format the cloud could not accept. BudgetMate normalized it; tap Retry Sync."
        case .sharedDataSafetyDisabled:
            return "Shared-data writes are temporarily disabled while household safety is being enabled."
        case .sharedDataMutationConflict:
            return "This shared record changed on another device. Refresh before trying again."
        case .idempotencyMismatch:
            return "This cloud retry did not match the original change and was not applied. Refresh before trying again."
        case .remoteDeleted:
            return "This record was already deleted on another device. It was not recreated."
        case .mutationRecordNotFound:
            return "This shared record no longer exists. Refresh before trying again."
        case .invalidMemberReference:
            return "This change refers to an invalid household member. Refresh and try again."
        case .financialWriteForbidden:
            return "This account cannot change this shared record."
        case .memberReferenceForbidden:
            return "This change refers to a member outside the active household. Refresh and try again."
        case .unsafePendingDeletion:
            return "A pending deletion is missing conflict metadata and was not replayed."
        }
    }
}

private enum CloudISO8601DateCodec {
    private static let standardFormatter = ISO8601DateFormatter()
    private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func string(from date: Date) -> String {
        standardFormatter.string(from: date)
    }

    static func date(from string: String) -> Date? {
        standardFormatter.date(from: string) ?? fractionalFormatter.date(from: string)
    }

    static func dateOrNow(from string: String) -> Date {
        date(from: string) ?? .now
    }

    static func representsSameInstant(_ date: Date, as string: String) -> Bool {
        guard let decodedDate = self.date(from: string) else { return false }
        // ISO8601DateFormatter without fractional seconds truncates subsecond
        // precision when iOS creates a cloud payload.
        return abs(date.timeIntervalSince(decodedDate)) < 1
    }

    static func localDateString(from date: Date) -> String {
        localDateFormatter.string(from: date)
    }

    static func localDate(from string: String) -> Date? {
        guard let parsed = localDateFormatter.date(from: string) else { return nil }
        // Noon is stable across daylight-saving transitions and still renders
        // as the selected calendar day in every local DatePicker.
        return Calendar.autoupdatingCurrent.date(bySettingHour: 12, minute: 0, second: 0, of: parsed)
    }

    private static let localDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

private enum CloudMoneyContract {
    static func validatedExactMoney(
        legacyAmount: Double,
        minorUnits: Int64?,
        currencyCode: String?,
        rolloutEnabled: Bool
    ) throws -> Money? {
        guard rolloutEnabled else { return nil }
        guard minorUnits != nil || currencyCode != nil else { return nil }
        guard let minorUnits, let currencyCode,
              let metadata = try? CurrencyMetadata(code: currencyCode) else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
        guard case .success(let expectedMinorUnits) =
                LegacyDoubleMoneyConverter.convert(legacyAmount, metadata: metadata),
              expectedMinorUnits == minorUnits,
              let money = try? Money(
                minorUnits: minorUnits,
                currencyCode: metadata.code
              ) else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
        return money
    }
}

struct CloudBudgetSettingsRow: Codable {
    let userId: UUID
    let budgetId: UUID
    let monthlyBudget: Double
    let currencyCode: String
    let appearance: String
    let categoryBudgets: [String: Double]
    let categoryBudgetsMinorUnits: [String: Int64]?
    let categoryVisibility: [String: BudgetCategoryVisibility]?
    let categoryEmojis: [String: String]

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case budgetId = "budget_id"
        case monthlyBudget = "monthly_budget"
        case currencyCode = "currency_code"
        case appearance
        case categoryBudgets = "category_budgets"
        case categoryBudgetsMinorUnits = "category_budgets_minor_units"
        case categoryVisibility = "category_visibility"
        case categoryEmojis = "category_emojis"
    }

    init(
        userId: UUID,
        budgetId: UUID,
        monthlyBudget: Double,
        currencyCode: String,
        appearance: String,
        categoryBudgets: [String: Double],
        categoryBudgetsMinorUnits: [String: Int64]? = nil,
        categoryVisibility: [String: BudgetCategoryVisibility]? = nil,
        categoryEmojis: [String: String] = [:]
    ) {
        self.userId = userId
        self.budgetId = budgetId
        self.monthlyBudget = monthlyBudget
        self.currencyCode = currencyCode
        self.appearance = appearance
        self.categoryBudgets = categoryBudgets
        self.categoryBudgetsMinorUnits = categoryBudgetsMinorUnits
        self.categoryVisibility = categoryVisibility
        self.categoryEmojis = categoryEmojis.filter { $0.value.isSingleEmoji }
    }

    init(
        settings: BudgetSettings,
        userId: UUID,
        budgetId: UUID? = nil,
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) {
        self.userId = userId
        self.budgetId = budgetId ?? userId
        monthlyBudget = settings.monthlyBudget
        currencyCode = settings.currencyCode
        appearance = settings.appearance.rawValue
        categoryBudgets = settings.categoryBudgets
        categoryBudgetsMinorUnits = rolloutEnabled
            ? settings.categoryBudgetsMinorUnits
            : nil
        categoryVisibility = rolloutEnabled
            ? settings.categoryVisibility
            : nil
        categoryEmojis = settings.categoryEmojis
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        userId = try container.decode(UUID.self, forKey: .userId)
        budgetId = try container.decode(UUID.self, forKey: .budgetId)
        monthlyBudget = try container.decodeIfPresent(Double.self, forKey: .monthlyBudget) ?? 0
        currencyCode = try container.decodeIfPresent(String.self, forKey: .currencyCode) ?? CurrencyOption.usd.code
        appearance = try container.decodeIfPresent(String.self, forKey: .appearance) ?? AppearanceOption.system.rawValue
        categoryBudgets = try container.decodeIfPresent([String: Double].self, forKey: .categoryBudgets) ?? [:]
        categoryBudgetsMinorUnits = try container.decodeIfPresent(
            [String: Int64].self,
            forKey: .categoryBudgetsMinorUnits
        )
        categoryVisibility = try container.decodeIfPresent(
            [String: BudgetCategoryVisibility].self,
            forKey: .categoryVisibility
        )
        let decodedEmojis = try container.decodeIfPresent([String: String].self, forKey: .categoryEmojis) ?? [:]
        categoryEmojis = decodedEmojis.filter { $0.value.isSingleEmoji }
    }

    func makeSettings(
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) -> BudgetSettings {
        BudgetSettings(
            monthlyBudget: monthlyBudget,
            currencyCode: currencyCode,
            appearance: AppearanceOption(rawValue: appearance) ?? .system,
            categoryBudgets: categoryBudgets,
            categoryBudgetsMinorUnits: rolloutEnabled
                ? (categoryBudgetsMinorUnits ?? [:])
                : [:],
            categoryVisibility: rolloutEnabled
                ? (categoryVisibility ?? [:])
                : [:],
            categoryEmojis: categoryEmojis
        )
    }

    func validateMoneyContract(
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) throws {
        guard rolloutEnabled else { return }
        guard categoryBudgetsMinorUnits != nil || categoryVisibility != nil else {
            return
        }
        guard let categoryBudgetsMinorUnits, let categoryVisibility else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
        let candidate = BudgetSettings(
            monthlyBudget: monthlyBudget,
            currencyCode: currencyCode,
            appearance: AppearanceOption(rawValue: appearance) ?? .system,
            categoryBudgets: categoryBudgets,
            categoryBudgetsMinorUnits: categoryBudgetsMinorUnits,
            categoryVisibility: categoryVisibility,
            categoryEmojis: categoryEmojis
        )
        let migration = LegacyBudgetSettingsMigrator.migrate(
            candidate,
            currencySource: StaticVerifiedCurrencySource(
                currencyCode: currencyCode
            )
        )
        guard !migration.anomalyReport.isBlocking,
              migration.settings.categoryBudgetsMinorUnits ==
                categoryBudgetsMinorUnits else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
    }
}

struct CloudBudgetMemberRow: Codable {
    let id: UUID
    let userId: UUID
    let budgetId: UUID
    let displayName: String
    let email: String?
    let initials: String
    let color: String
    let authUserId: UUID?
    let role: String
    let inviteStatus: String
    let joinedDate: String?
    let createdDate: String

    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case budgetId = "budget_id"
        case displayName = "display_name"
        case email
        case initials
        case color
        case authUserId = "auth_user_id"
        case role
        case inviteStatus = "invite_status"
        case joinedDate = "joined_date"
        case createdDate = "created_date"
    }

    init(member: BudgetMember, userId: UUID, budgetId: UUID? = nil) {
        id = member.id
        self.userId = userId
        self.budgetId = budgetId ?? userId
        displayName = member.displayName
        email = member.email
        initials = member.displayInitials
        color = member.color
        authUserId = member.authUserId
        role = member.role.rawValue
        inviteStatus = member.inviteStatus.rawValue
        joinedDate = member.joinedDate.map(Self.string(from:))
        createdDate = Self.string(from: member.createdDate)
    }

    func makeMember() -> BudgetMember {
        BudgetMember(
            id: id,
            displayName: displayName,
            email: email,
            initials: initials,
            color: color,
            authUserId: authUserId,
            role: BudgetMemberRole(rawValue: role) ?? .member,
            inviteStatus: InviteStatus(rawValue: inviteStatus) ?? .active,
            joinedDate: joinedDate.map(CloudISO8601DateCodec.dateOrNow(from:)),
            createdDate: CloudISO8601DateCodec.dateOrNow(from: createdDate)
        )
    }

    func validateDates() throws {
        if let joinedDate,
           CloudISO8601DateCodec.date(from: joinedDate) == nil {
            throw SupabaseBudgetSyncError.invalidCloudDate(joinedDate)
        }

        guard CloudISO8601DateCodec.date(from: createdDate) != nil else {
            throw SupabaseBudgetSyncError.invalidCloudDate(createdDate)
        }
    }

    private static func string(from date: Date) -> String {
        CloudISO8601DateCodec.string(from: date)
    }

    var usesDedicatedMemberId: Bool {
        guard let authUserId else { return false }
        return id != authUserId
    }
}

private struct CloudBudgetRow: Codable {
    let id: UUID
    let ownerUserId: UUID
    let name: String

    enum CodingKeys: String, CodingKey {
        case id
        case ownerUserId = "owner_user_id"
        case name
    }

    func makeSummary() -> BudgetSummary {
        BudgetSummary(id: id, name: name)
    }
}

private struct CloudBudgetMembershipRow: Codable {
    let budgetId: UUID
    let userId: UUID
    let role: String
    let status: String

    enum CodingKeys: String, CodingKey {
        case budgetId = "budget_id"
        case userId = "user_id"
        case role
        case status
    }

    func makeMembership(name: String? = nil) -> BudgetMembership {
        BudgetMembership(
            budgetId: budgetId,
            userId: userId,
            role: role,
            status: status,
            name: name
        )
    }
}

private struct CloudBudgetInviteRow: Codable {
    let id: UUID
    let budgetId: UUID
    let invitedByUserId: UUID
    let displayName: String
    let email: String
    let status: String
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case budgetId = "budget_id"
        case invitedByUserId = "invited_by_user_id"
        case displayName = "display_name"
        case email
        case status
        case createdAt = "created_at"
    }

    init(displayName: String, email: String, budgetId: UUID, invitedByUserId: UUID) {
        id = UUID()
        self.budgetId = budgetId
        self.invitedByUserId = invitedByUserId
        self.displayName = displayName
        self.email = email.lowercased()
        status = "pending"
        createdAt = CloudISO8601DateCodec.string(from: .now)
    }

    func makeInvite() -> BudgetInvite {
        BudgetInvite(
            id: id,
            budgetId: budgetId,
            invitedByUserId: invitedByUserId,
            displayName: displayName,
            email: email,
            status: status,
            createdAt: CloudISO8601DateCodec.dateOrNow(from: createdAt)
        )
    }

    func validateCreatedAt() throws {
        guard CloudISO8601DateCodec.date(from: createdAt) != nil else {
            throw SupabaseBudgetSyncError.invalidCloudDate(createdAt)
        }
    }
}

private struct CloudBudgetInviteUpdateRow: Codable {
    let status: String
    let acceptedAt: String
    let acceptedByUserId: UUID?

    enum CodingKeys: String, CodingKey {
        case status
        case acceptedAt = "accepted_at"
        case acceptedByUserId = "accepted_by_user_id"
    }

    init(status: String, acceptedByUserId: UUID? = nil) {
        self.status = status
        self.acceptedByUserId = acceptedByUserId
        acceptedAt = CloudISO8601DateCodec.string(from: .now)
    }
}

private struct AcceptBudgetInviteParameters: Encodable {
    let inviteId: UUID

    enum CodingKeys: String, CodingKey {
        case inviteId = "p_invite_id"
    }
}

private struct CreateBudgetHouseholdParameters: Encodable {
    let name: String
    let budgetId: UUID
    let ownerMemberId: UUID

    enum CodingKeys: String, CodingKey {
        case name = "p_name"
        case budgetId = "p_budget_id"
        case ownerMemberId = "p_owner_member_id"
    }
}

private struct CloudBudgetMemberAcceptedUpdateRow: Codable {
    let authUserId: UUID
    let inviteStatus: String
    let joinedDate: String

    enum CodingKeys: String, CodingKey {
        case authUserId = "auth_user_id"
        case inviteStatus = "invite_status"
        case joinedDate = "joined_date"
    }

    init(authUserId: UUID) {
        self.authUserId = authUserId
        inviteStatus = InviteStatus.active.rawValue
        joinedDate = CloudISO8601DateCodec.string(from: .now)
    }
}

private struct CloudBudgetMemberRepairUpdateRow: Codable {
    let authUserId: UUID
    let inviteStatus: String

    enum CodingKeys: String, CodingKey {
        case authUserId = "auth_user_id"
        case inviteStatus = "invite_status"
    }

    init(authUserId: UUID) {
        self.authUserId = authUserId
        inviteStatus = InviteStatus.active.rawValue
    }
}

struct CloudTransactionSplitRow: Codable {
    let id: UUID
    let memberId: UUID
    let amount: Double

    enum CodingKeys: String, CodingKey {
        case id
        case memberId = "member_id"
        case amount
    }
}

struct CloudTransactionSplitMoneyRow: Codable, Equatable {
    let id: UUID
    let memberId: UUID
    let amountMinorUnits: Int64
    let currencyCode: String

    enum CodingKeys: String, CodingKey {
        case id
        case memberId = "member_id"
        case amountMinorUnits = "amount_minor_units"
        case currencyCode = "currency_code"
    }
}

struct CloudTransactionRow: Codable {
    let id: UUID
    let userId: UUID
    let budgetId: UUID
    let title: String
    let amount: Double
    let amountMinorUnits: Int64?
    let currencyCode: String?
    let type: String
    let category: String
    let paymentMethod: String?
    let createdByMemberId: UUID
    let createdByUserId: UUID?
    let rowVersion: Int64?
    let lastMutationId: UUID?
    let date: String
    var occurredOn: String?
    let createdAt: String
    let recurrenceRule: String?
    let splits: [CloudTransactionSplitRow]
    let splitsMinorUnits: [CloudTransactionSplitMoneyRow]?

    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case budgetId = "budget_id"
        case title
        case amount
        case amountMinorUnits = "amount_minor_units"
        case currencyCode = "currency_code"
        case type
        case category
        case paymentMethod = "payment_method"
        case createdByMemberId = "created_by_member_id"
        case createdByUserId = "created_by_user_id"
        case rowVersion = "row_version"
        case lastMutationId = "last_mutation_id"
        case date
        case occurredOn = "occurred_on"
        case createdAt = "created_at"
        case recurrenceRule = "recurrence_rule"
        case splits
        case splitsMinorUnits = "splits_minor_units"
    }

    init(
        transaction: Transaction,
        userId: UUID,
        budgetId: UUID? = nil,
        existingUserId: UUID? = nil,
        memberAliases: [UUID: UUID] = [:],
        validMemberIds: Set<UUID> = [],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) {
        id = transaction.id
        self.userId = existingUserId ?? userId
        self.budgetId = budgetId ?? userId
        title = transaction.title
        amount = transaction.amount
        if rolloutEnabled,
           let exactMinorUnits = transaction.amountMinorUnits,
           let exactCurrencyCode = transaction.currencyCode {
            amountMinorUnits = exactMinorUnits
            currencyCode = exactCurrencyCode
        } else {
            amountMinorUnits = nil
            currencyCode = nil
        }
        type = transaction.type.rawValue
        category = transaction.category.rawValue
        paymentMethod = transaction.paymentMethod?.rawValue
        createdByMemberId = Self.resolvedCreatedByMemberId(
            transaction.createdByMemberId,
            rowUserId: userId,
            aliases: memberAliases,
            validMemberIds: validMemberIds
        )
        createdByUserId = transaction.createdByUserId ?? existingUserId
        rowVersion = transaction.rowVersion
        lastMutationId = transaction.lastMutationId
        date = Self.string(from: transaction.date)
        occurredOn = CloudISO8601DateCodec.localDateString(from: transaction.date)
        createdAt = Self.string(from: transaction.createdAt)
        recurrenceRule = transaction.recurrenceRule
        splits = transaction.splits.map {
            CloudTransactionSplitRow(
                id: $0.id,
                memberId: Self.resolvedMemberId($0.memberId, aliases: memberAliases),
                amount: $0.amount
            )
        }
        if rolloutEnabled {
            let exactSplits = transaction.splits.compactMap {
                split -> CloudTransactionSplitMoneyRow? in
                guard let exactMinorUnits = split.amountMinorUnits,
                      let exactCurrencyCode = split.currencyCode else {
                    return nil
                }
                return CloudTransactionSplitMoneyRow(
                    id: split.id,
                    memberId: Self.resolvedMemberId(
                        split.memberId,
                        aliases: memberAliases
                    ),
                    amountMinorUnits: exactMinorUnits,
                    currencyCode: exactCurrencyCode
                )
            }
            splitsMinorUnits = exactSplits.count == transaction.splits.count
                ? exactSplits
                : nil
        } else {
            splitsMinorUnits = nil
        }
    }

    func apply(
        to transaction: Transaction,
        ownerUserId: String,
        memberAliases: [UUID: UUID] = [:],
        validMemberIds: Set<UUID> = [],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) {
        let amountChanged = transaction.amount != amount
        transaction.title = title
        transaction.amount = amount
        if rolloutEnabled {
            transaction.amountMinorUnits = amountMinorUnits
            transaction.currencyCode = currencyCode
        } else if amountChanged {
            transaction.amountMinorUnits = nil
            transaction.currencyCode = nil
        }
        transaction.type = TransactionType(rawValue: type) ?? .expense
        transaction.category = TransactionCategory(rawValue: category)
        transaction.paymentMethod = paymentMethod.flatMap(PaymentMethod.init(rawValue:))
        transaction.createdByMemberId = Self.resolvedCreatedByMemberId(
            createdByMemberId,
            rowUserId: userId,
            aliases: memberAliases,
            validMemberIds: validMemberIds
        )
        transaction.createdByUserId = createdByUserId
        transaction.rowVersion = rowVersion
        transaction.lastMutationId = lastMutationId
        transaction.date = resolvedDate
        transaction.createdAt = CloudISO8601DateCodec.dateOrNow(from: createdAt)
        transaction.recurrenceRule = recurrenceRule
        transaction.ownerUserId = ownerUserId
    }

    /// Whether applying this row to `transaction` would be a no-op. Used to
    /// skip SwiftData writes during merge so unchanged rows never dirty the
    /// store or invalidate the UI. Splits are compared separately.
    func matches(
        _ transaction: Transaction,
        ownerUserId: String,
        memberAliases: [UUID: UUID],
        validMemberIds: Set<UUID>,
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) -> Bool {
        transaction.title == title &&
        transaction.amount == amount &&
        (!rolloutEnabled || (
            transaction.amountMinorUnits == amountMinorUnits &&
            transaction.currencyCode == currencyCode
        )) &&
        transaction.type == (TransactionType(rawValue: type) ?? .expense) &&
        transaction.category == TransactionCategory(rawValue: category) &&
        transaction.paymentMethod == paymentMethod.flatMap(PaymentMethod.init(rawValue:)) &&
        transaction.createdByMemberId == Self.resolvedCreatedByMemberId(
            createdByMemberId,
            rowUserId: userId,
            aliases: memberAliases,
            validMemberIds: validMemberIds
        ) &&
        transaction.createdByUserId == createdByUserId &&
        transaction.rowVersion == rowVersion &&
        transaction.lastMutationId == lastMutationId &&
        matchesDate(transaction.date) &&
        CloudISO8601DateCodec.representsSameInstant(transaction.createdAt, as: createdAt) &&
        transaction.recurrenceRule == recurrenceRule &&
        transaction.ownerUserId == ownerUserId
    }

    /// Whether the local splits already equal this row's splits (after alias
    /// resolution), so the merge can leave the relationship untouched.
    func splitsMatch(
        _ transaction: Transaction,
        memberAliases: [UUID: UUID],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) -> Bool {
        let desired = splits.filter { $0.amount > 0 }
        let existing = transaction.splits
        guard desired.count == existing.count else { return false }

        let existingById = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard existingById.count == existing.count else { return false }

        let legacyMatches = desired.allSatisfy { row in
            guard let split = existingById[row.id] else { return false }
            return split.memberId == Self.resolvedMemberId(row.memberId, aliases: memberAliases)
                && split.amount == row.amount
        }
        guard legacyMatches, rolloutEnabled else { return legacyMatches }
        guard let splitsMinorUnits else {
            return existing.allSatisfy { $0.amountMinorUnits == nil && $0.currencyCode == nil }
        }
        guard splitsMinorUnits.count == existing.count else { return false }
        let exactByID = Dictionary(
            splitsMinorUnits.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard exactByID.count == splitsMinorUnits.count else { return false }
        return existing.allSatisfy { split in
            guard let exact = exactByID[split.id] else { return false }
            return split.memberId == Self.resolvedMemberId(
                exact.memberId,
                aliases: memberAliases
            )
                && split.amountMinorUnits == exact.amountMinorUnits
                && split.currencyCode == exact.currencyCode
        }
    }

    func makeTransaction(
        ownerUserId: String,
        memberAliases: [UUID: UUID] = [:],
        validMemberIds: Set<UUID> = [],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) -> Transaction {
        Transaction(
            id: id,
            title: title,
            amount: amount,
            amountMinorUnits: rolloutEnabled ? amountMinorUnits : nil,
            currencyCode: rolloutEnabled ? currencyCode : nil,
            type: TransactionType(rawValue: type) ?? .expense,
            category: TransactionCategory(rawValue: category),
            paymentMethod: paymentMethod.flatMap(PaymentMethod.init(rawValue:)),
            createdByMemberId: Self.resolvedCreatedByMemberId(
                createdByMemberId,
                rowUserId: userId,
                aliases: memberAliases,
                validMemberIds: validMemberIds
            ),
            createdByUserId: createdByUserId,
            rowVersion: rowVersion,
            lastMutationId: lastMutationId,
            date: resolvedDate,
            createdAt: CloudISO8601DateCodec.dateOrNow(from: createdAt),
            recurrenceRule: recurrenceRule,
            ownerUserId: ownerUserId
        )
    }

    func validateDates(
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) throws {
        if let occurredOn,
           CloudISO8601DateCodec.localDate(from: occurredOn) == nil {
            throw SupabaseBudgetSyncError.invalidCloudDate(occurredOn)
        }
        guard CloudISO8601DateCodec.date(from: date) != nil else {
            throw SupabaseBudgetSyncError.invalidCloudDate(date)
        }

        guard CloudISO8601DateCodec.date(from: createdAt) != nil else {
            throw SupabaseBudgetSyncError.invalidCloudDate(createdAt)
        }
        try validateMoneyContract(rolloutEnabled: rolloutEnabled)
    }

    private func validateMoneyContract(rolloutEnabled: Bool) throws {
        guard rolloutEnabled else { return }
        let exactAmount = try CloudMoneyContract.validatedExactMoney(
            legacyAmount: amount,
            minorUnits: amountMinorUnits,
            currencyCode: currencyCode,
            rolloutEnabled: true
        )
        guard exactAmount != nil || splitsMinorUnits == nil else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
        guard let exactSplits = splitsMinorUnits else { return }
        guard exactSplits.count == splits.count else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
        let exactByID = Dictionary(
            exactSplits.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        guard exactByID.count == exactSplits.count else {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }

        var exactTotal: Int64 = 0
        for legacySplit in splits {
            guard let exactSplit = exactByID[legacySplit.id],
                  exactSplit.memberId == legacySplit.memberId else {
                throw SupabaseBudgetSyncError.invalidCloudMoneyContract
            }
            let splitMoney = try CloudMoneyContract.validatedExactMoney(
                legacyAmount: legacySplit.amount,
                minorUnits: exactSplit.amountMinorUnits,
                currencyCode: exactSplit.currencyCode,
                rolloutEnabled: true
            )
            guard splitMoney?.currencyCode == exactAmount?.currencyCode else {
                throw SupabaseBudgetSyncError.invalidCloudMoneyContract
            }
            let sum = exactTotal.addingReportingOverflow(
                exactSplit.amountMinorUnits
            )
            guard !sum.overflow else {
                throw SupabaseBudgetSyncError.invalidCloudMoneyContract
            }
            exactTotal = sum.partialValue
        }
        if !exactSplits.isEmpty, exactTotal != exactAmount?.minorUnits {
            throw SupabaseBudgetSyncError.invalidCloudMoneyContract
        }
    }

    private static func string(from date: Date) -> String {
        CloudISO8601DateCodec.string(from: date)
    }

    private var resolvedDate: Date {
        occurredOn.flatMap(CloudISO8601DateCodec.localDate(from:))
            ?? CloudISO8601DateCodec.dateOrNow(from: date)
    }

    private func matchesDate(_ localDate: Date) -> Bool {
        if let occurredOn {
            return CloudISO8601DateCodec.localDateString(from: localDate) == occurredOn
        }
        return CloudISO8601DateCodec.representsSameInstant(localDate, as: date)
    }

    static func resolvedMemberId(_ memberId: UUID, aliases: [UUID: UUID]) -> UUID {
        aliases[memberId] ?? memberId
    }

    static func resolvedCreatedByMemberId(
        _ memberId: UUID,
        rowUserId: UUID,
        aliases: [UUID: UUID],
        validMemberIds: Set<UUID> = []
    ) -> UUID {
        let mappedMemberId = resolvedMemberId(memberId, aliases: aliases)
        guard !validMemberIds.isEmpty,
              !validMemberIds.contains(mappedMemberId) else {
            return mappedMemberId
        }

        let resolvedRowUserId = resolvedMemberId(rowUserId, aliases: aliases)
        return validMemberIds.contains(resolvedRowUserId) ? resolvedRowUserId : mappedMemberId
    }
}

struct CloudSettlementRow: Codable {
    let id: UUID
    let userId: UUID
    let budgetId: UUID
    let fromMemberId: UUID
    let toMemberId: UUID
    let createdByUserId: UUID?
    let rowVersion: Int64?
    let lastMutationId: UUID?
    let amount: Double
    let amountMinorUnits: Int64?
    let currencyCode: String?
    let date: String
    var occurredOn: String?

    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case budgetId = "budget_id"
        case fromMemberId = "from_member_id"
        case toMemberId = "to_member_id"
        case createdByUserId = "created_by_user_id"
        case rowVersion = "row_version"
        case lastMutationId = "last_mutation_id"
        case amount
        case amountMinorUnits = "amount_minor_units"
        case currencyCode = "currency_code"
        case date
        case occurredOn = "occurred_on"
    }

    init(
        settlement: Settlement,
        userId: UUID,
        budgetId: UUID? = nil,
        existingUserId: UUID? = nil,
        memberAliases: [UUID: UUID] = [:],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) {
        id = settlement.id
        self.userId = existingUserId ?? userId
        self.budgetId = budgetId ?? userId
        fromMemberId = CloudTransactionRow.resolvedMemberId(settlement.fromMemberId, aliases: memberAliases)
        toMemberId = CloudTransactionRow.resolvedMemberId(settlement.toMemberId, aliases: memberAliases)
        createdByUserId = settlement.createdByUserId ?? existingUserId
        rowVersion = settlement.rowVersion
        lastMutationId = settlement.lastMutationId
        amount = settlement.amount
        if rolloutEnabled,
           let exactMinorUnits = settlement.amountMinorUnits,
           let exactCurrencyCode = settlement.currencyCode {
            amountMinorUnits = exactMinorUnits
            currencyCode = exactCurrencyCode
        } else {
            amountMinorUnits = nil
            currencyCode = nil
        }
        date = CloudISO8601DateCodec.string(from: settlement.date)
        occurredOn = CloudISO8601DateCodec.localDateString(from: settlement.date)
    }

    func apply(
        to settlement: Settlement,
        ownerUserId: String,
        memberAliases: [UUID: UUID] = [:],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) {
        let amountChanged = settlement.amount != amount
        settlement.fromMemberId = CloudTransactionRow.resolvedMemberId(fromMemberId, aliases: memberAliases)
        settlement.toMemberId = CloudTransactionRow.resolvedMemberId(toMemberId, aliases: memberAliases)
        settlement.createdByUserId = createdByUserId
        settlement.rowVersion = rowVersion
        settlement.lastMutationId = lastMutationId
        settlement.amount = amount
        if rolloutEnabled {
            settlement.amountMinorUnits = amountMinorUnits
            settlement.currencyCode = currencyCode
        } else if amountChanged {
            settlement.amountMinorUnits = nil
            settlement.currencyCode = nil
        }
        settlement.date = resolvedDate
        settlement.ownerUserId = ownerUserId
    }

    /// Whether applying this row to `settlement` would be a no-op (see
    /// `CloudTransactionRow.matches`).
    func matches(
        _ settlement: Settlement,
        ownerUserId: String,
        memberAliases: [UUID: UUID],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) -> Bool {
        settlement.fromMemberId == CloudTransactionRow.resolvedMemberId(fromMemberId, aliases: memberAliases) &&
        settlement.toMemberId == CloudTransactionRow.resolvedMemberId(toMemberId, aliases: memberAliases) &&
        settlement.createdByUserId == createdByUserId &&
        settlement.rowVersion == rowVersion &&
        settlement.lastMutationId == lastMutationId &&
        settlement.amount == amount &&
        (!rolloutEnabled || (
            settlement.amountMinorUnits == amountMinorUnits &&
            settlement.currencyCode == currencyCode
        )) &&
        matchesDate(settlement.date) &&
        settlement.ownerUserId == ownerUserId
    }

    func makeSettlement(
        ownerUserId: String,
        memberAliases: [UUID: UUID] = [:],
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) -> Settlement {
        Settlement(
            id: id,
            fromMemberId: CloudTransactionRow.resolvedMemberId(fromMemberId, aliases: memberAliases),
            toMemberId: CloudTransactionRow.resolvedMemberId(toMemberId, aliases: memberAliases),
            amount: amount,
            amountMinorUnits: rolloutEnabled ? amountMinorUnits : nil,
            currencyCode: rolloutEnabled ? currencyCode : nil,
            createdByUserId: createdByUserId,
            rowVersion: rowVersion,
            lastMutationId: lastMutationId,
            date: resolvedDate,
            ownerUserId: ownerUserId
        )
    }

    func validateDate(
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) throws {
        if let occurredOn,
           CloudISO8601DateCodec.localDate(from: occurredOn) == nil {
            throw SupabaseBudgetSyncError.invalidCloudDate(occurredOn)
        }
        guard CloudISO8601DateCodec.date(from: date) != nil else {
            throw SupabaseBudgetSyncError.invalidCloudDate(date)
        }
        _ = try CloudMoneyContract.validatedExactMoney(
            legacyAmount: amount,
            minorUnits: amountMinorUnits,
            currencyCode: currencyCode,
            rolloutEnabled: rolloutEnabled
        )
    }

    private var resolvedDate: Date {
        occurredOn.flatMap(CloudISO8601DateCodec.localDate(from:))
            ?? CloudISO8601DateCodec.dateOrNow(from: date)
    }

    private func matchesDate(_ localDate: Date) -> Bool {
        if let occurredOn {
            return CloudISO8601DateCodec.localDateString(from: localDate) == occurredOn
        }
        return CloudISO8601DateCodec.representsSameInstant(localDate, as: date)
    }
}

// Main-actor isolated: the service reads and mutates SwiftData models from
// the app's main ModelContext, which is not thread-safe.
@MainActor
final class SupabaseBudgetSyncService {
    struct SyncTransport {
        let writesEnabled: Bool
        let transactions: @MainActor (UUID) async throws -> [CloudTransactionRow]
        let settlements: @MainActor (UUID) async throws -> [CloudSettlementRow]
        let members: @MainActor (UUID) async throws -> [BudgetMember]
        let submit: @MainActor (FinancialMutation) async throws -> SharedDataSafetyMutationResult
    }

    private let transport: SyncTransport?
    private let providedClient: SupabaseClient?
    private var client: SupabaseClient { providedClient ?? SupabaseClientProvider.shared }
    var financialWritesEnabled: Bool { transport?.writesEnabled ?? SharedDataSafetyGate.isEnabled }

    /// Users whose personal budget row was already ensured this launch.
    private var ensuredPersonalBudgetUserIds: Set<UUID> = []
    /// Scope keys whose member profile repair already ran this launch.
    private var repairedProfileScopeKeys: Set<String> = []

    init(client: SupabaseClient = SupabaseClientProvider.shared) {
        providedClient = client
        transport = nil
    }

    init(transport: SyncTransport) {
        providedClient = nil
        self.transport = transport
    }

    @discardableResult
    static func prepareMutationIDs(
        transactions: [Transaction],
        settlements: [Settlement]
    ) -> Bool {
        var changed = false
        for transaction in transactions where transaction.needsSync && transaction.lastMutationId == nil {
            transaction.lastMutationId = UUID()
            changed = true
        }
        for settlement in settlements where settlement.needsSync && settlement.lastMutationId == nil {
            settlement.lastMutationId = UUID()
            changed = true
        }
        return changed
    }

    static func shouldDeferFinancialWrites(
        transactions: [Transaction],
        settlements: [Settlement],
        gateEnabled: Bool = SharedDataSafetyGate.isEnabled
    ) -> Bool {
        !gateEnabled &&
            (transactions.contains(where: \.needsSync) || settlements.contains(where: \.needsSync))
    }

    func sync(
        settings: BudgetSettings,
        shouldPushSettings: Bool,
        members: [BudgetMember],
        shouldPushMembers: Bool,
        transactions: [Transaction],
        settlements: [Settlement],
        into context: ModelContext,
        userScopeId: String,
        userEmail: String? = nil,
        budgetScopeId: String? = nil,
        pendingDeletedTransactionIDs: Set<UUID> = [],
        pendingDeletedSettlementIDs: Set<UUID> = [],
        outbox: FinancialOutbox? = nil
    ) async throws -> CloudBudgetSyncSummary {
        guard let userId = UUID(uuidString: userScopeId),
              let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let scope = FinancialScope(userScopeId, budgetScopeId)
        let journal = outbox ?? FinancialOutbox(defaults: .standard)
        guard !journal.unreadable else { throw FinancialQueueError.unreadable }
        let metadata: SyncMetadata
        if transport != nil {
            metadata = SyncMetadata(settings: settings, pushedSettings: false, pushedMembers: 0, aliases: [:], validIDs: [])
        } else {
            metadata = try await syncMetadata(
                settings: settings, shouldPushSettings: shouldPushSettings,
                members: members, shouldPushMembers: shouldPushMembers,
                userId: userId, userEmail: userEmail, budgetId: budgetId
            )
        }

        // The caller's arrays can predate this retry or contain deleted
        // objects. Capture only current, unambiguous edits. No pulled version
        // can turn a local insert into an update.
        var pushedTransactions = Set<UUID>()
        var pushedSettlements = Set<UUID>()
        if financialWritesEnabled {
            let local = try ScopedFinancialRows(in: context, budget: scope.budget)
            let heldTransactions = try journal.stage(
                local.transactions, scope: scope, aliases: metadata.aliases, excluding: pendingDeletedTransactionIDs
            )
            let heldSettlements = try journal.stage(
                local.settlements, scope: scope, aliases: metadata.aliases, excluding: pendingDeletedSettlementIDs
            )
            for job in journal.jobs where job.record.scope == scope {
                let held = job.record.entity == .transaction ? heldTransactions : heldSettlements
                guard !held.contains(job.record.id) else { continue }
                try Task.checkCancellation()
                if try await journal.send(job, via: self) != nil, job.intent != .delete {
                    switch job.record.entity {
                    case .transaction: pushedTransactions.insert(job.record.id)
                    case .settlement: pushedSettlements.insert(job.record.id)
                    }
                }
            }
        }

        let pulledTransactions: [CloudTransactionRow]
        let pulledSettlements: [CloudSettlementRow]
        let pulledMembers: [BudgetMember]
        if let transport {
            pulledTransactions = try await transport.transactions(budgetId)
            pulledSettlements = try await transport.settlements(budgetId)
            pulledMembers = try await transport.members(budgetId)
        } else {
            pulledTransactions = try await fetchAllTransactionRows(budgetId: budgetId)
            pulledSettlements = try await fetchAllSettlementRows(budgetId: budgetId)
            pulledMembers = try await fetchMembers(userScopeId: userScopeId, budgetScopeId: budgetId.uuidString)
        }
        guard pulledTransactions.allSatisfy({ $0.budgetId == budgetId }),
              pulledSettlements.allSatisfy({ $0.budgetId == budgetId }) else {
            throw SupabaseBudgetSyncError.incompleteCloudPage
        }
        try pulledTransactions.forEach { try $0.validateDates() }
        try pulledSettlements.forEach { try $0.validateDate() }
        try Task.checkCancellation()

        // No suspension or remote work below this point. Include edits and
        // deletes queued while the reads were in flight in the merge guards.
        let local = try ScopedFinancialRows(in: context, budget: scope.budget)
        var protectedTransactions = pendingDeletedTransactionIDs
        var protectedSettlements = pendingDeletedSettlementIDs
        var completed: [FinancialMutation] = []
        for job in journal.jobs where job.record.scope == scope {
            if let version = job.acknowledgedVersion {
                let dirty = local.models(for: job.record).filter(\.needsSync)
                if dirty.count <= 1 {
                    if let model = dirty.first, job.owns(model) {
                        model.rowVersion = version
                        model.lastMutationId = job.mutationId
                        model.needsSync = false
                    }
                    completed.append(job)
                    if job.intent != .delete { continue }
                }
            }
            switch job.record.entity {
            case .transaction: protectedTransactions.insert(job.record.id)
            case .settlement: protectedSettlements.insert(job.record.id)
            }
        }
        let deferred = Self.shouldDeferFinancialWrites(
            transactions: local.transactions, settlements: local.settlements, gateEnabled: financialWritesEnabled
        ) || (!financialWritesEnabled && journal.jobs.contains { $0.record.scope == scope })
        let ambiguous = Self.hasAmbiguousChanges(local.transactions) || Self.hasAmbiguousChanges(local.settlements)
        pruneLocalRowsMissingFromCloud(
            localTransactions: local.transactions, localSettlements: local.settlements,
            pulledTransactions: pulledTransactions, pulledSettlements: pulledSettlements,
            pushedTransactionIDs: pushedTransactions, pushedSettlementIDs: pushedSettlements,
            pendingDeletedTransactionIDs: protectedTransactions, pendingDeletedSettlementIDs: protectedSettlements,
            in: context
        )
        merge(
            pulledTransactions, into: context, existing: local.transactions,
            ownerUserId: scope.budget, memberAliases: metadata.aliases, validMemberIds: metadata.validIDs,
            pendingDeletedIDs: protectedTransactions
        )
        merge(
            pulledSettlements, into: context, existing: local.settlements,
            ownerUserId: scope.budget, memberAliases: metadata.aliases, pendingDeletedIDs: protectedSettlements
        )
        try context.save()
        try journal.retire(completed)
        journal.observe(
            scope: scope, transactions: pulledTransactions, settlements: pulledSettlements,
            aliases: metadata.aliases, validMemberIds: metadata.validIDs
        )
        return CloudBudgetSyncSummary(
            syncedSettings: true,
            pushedSettings: metadata.pushedSettings,
            pushedMembers: metadata.pushedMembers,
            pulledMembers: pulledMembers.count,
            pushedTransactions: pushedTransactions.count,
            pulledTransactions: pulledTransactions.count,
            pushedSettlements: pushedSettlements.count,
            pulledSettlements: pulledSettlements.count,
            settings: metadata.settings,
            members: pulledMembers,
            deferredFinancialWrites: deferred,
            hasFinancialConflicts: !journal.conflicts(in: scope).isEmpty,
            ambiguousFinancialRows: ambiguous
        )
    }

    private static func hasAmbiguousChanges<Model: LocalFinancialModel>(_ models: [Model]) -> Bool {
        var ids = Set<UUID>()
        return models.contains { $0.needsSync && !ids.insert($0.financialID).inserted }
    }

    private struct SyncMetadata {
        let settings: BudgetSettings?
        let pushedSettings: Bool
        let pushedMembers: Int
        let aliases: [UUID: UUID]
        let validIDs: Set<UUID>
    }

    private func syncMetadata(
        settings: BudgetSettings, shouldPushSettings: Bool, members: [BudgetMember], shouldPushMembers: Bool,
        userId: UUID, userEmail: String?, budgetId: UUID
    ) async throws -> SyncMetadata {
        let userScopeId = userId.uuidString
        let normalizedMembers = BudgetMember.deduplicatedForBudget(members)
        if shouldPushMembers {
            try normalizedMembers.forEach { try $0.validateForSync() }
        }
        try await ensurePersonalBudget(userId: userId)
        if let userEmail {
            try await repairMemberProfileIfNeeded(
                userScopeId: userScopeId,
                userEmail: userEmail,
                budgetScopeId: budgetId.uuidString
            )
        }

        let existingSettings = try await fetchSettings(userScopeId: userScopeId, budgetScopeId: budgetId.uuidString)
        let settingsRow = CloudBudgetSettingsRow(settings: settings, userId: userId, budgetId: budgetId)
        let candidateMemberRows = Self.uniqueRows(
            normalizedMembers.map { CloudBudgetMemberRow(member: $0, userId: userId, budgetId: budgetId) },
            by: \.id
        )
        let existingMemberRows = try await budgetMemberRows(budgetId: budgetId)
        let memberAliases = self.memberAliases(
            candidateRows: candidateMemberRows,
            existingRows: existingMemberRows,
            userId: userId,
            userEmail: userEmail
        )
        let validMemberIds = Self.validMemberIds(
            candidateRows: candidateMemberRows,
            existingRows: existingMemberRows,
            aliases: memberAliases
        )
        let signedInMemberIds = Self.memberIdsIncludingAliases(
            signedInMemberIds(for: userId, userEmail: userEmail, in: normalizedMembers),
            aliases: memberAliases
        )
        let memberRows = shouldPushMembers ? try await writableMemberRows(
            candidateMemberRows,
            existingRows: existingMemberRows,
            memberAliases: memberAliases,
            userId: userId,
            budgetId: budgetId,
            signedInMemberIds: signedInMemberIds
        ) : []
        let didPushSettings = existingSettings == nil || shouldPushSettings
        if didPushSettings {
            try await client
                .from("budget_settings")
                .upsert(settingsRow, onConflict: "budget_id")
                .execute()
        }

        if !memberRows.isEmpty && !Self.isDefaultSampleMembers(normalizedMembers) {
            try await client
                .from("budget_members")
                .upsert(memberRows, onConflict: "id")
                .execute()
        }

        return SyncMetadata(
            settings: didPushSettings ? settings : existingSettings, pushedSettings: didPushSettings,
            pushedMembers: memberRows.count, aliases: memberAliases, validIDs: validMemberIds
        )
    }

    func submit(_ job: FinancialMutation) async throws -> SharedDataSafetyMutationResult {
        guard financialWritesEnabled else { throw SupabaseBudgetSyncError.sharedDataSafetyDisabled }
        let record = job.record
        guard UUID(uuidString: record.scope.user) != nil, UUID(uuidString: record.scope.budget) != nil else {
            throw SupabaseBudgetSyncError.missingUser
        }
        if let transport {
            do { return try await transport.submit(job) }
            catch { throw Self.mapMutationError(error) }
        }
        let operation = job.expectedRowVersion == 0 ? "insert" : "update"
        switch (record.entity, job.intent) {
        case (.transaction, .transaction(let payload)):
            return try await mutateTransaction(
                id: record.id, expectedRowVersion: job.expectedRowVersion, payload: payload, operation: operation,
                userScopeId: record.scope.user, budgetScopeId: record.scope.budget, mutationId: job.mutationId
            )
        case (.settlement, .settlement(let payload)):
            return try await mutateSettlement(
                id: record.id, expectedRowVersion: job.expectedRowVersion, payload: payload, operation: operation,
                userScopeId: record.scope.user, budgetScopeId: record.scope.budget, mutationId: job.mutationId
            )
        case (.transaction, .delete):
            return try await deleteTransactionSafely(
                id: record.id, expectedRowVersion: job.expectedRowVersion,
                userScopeId: record.scope.user, budgetScopeId: record.scope.budget, mutationId: job.mutationId
            )
        case (.settlement, .delete):
            return try await deleteSettlementSafely(
                id: record.id, expectedRowVersion: job.expectedRowVersion,
                userScopeId: record.scope.user, budgetScopeId: record.scope.budget, mutationId: job.mutationId
            )
        default:
            throw FinancialQueueError.unreadable
        }
    }

    static let cloudPageSize = 1000

    private func fetchAllTransactionRows(budgetId: UUID) async throws -> [CloudTransactionRow] {
        try await Self.fetchAllPages { afterID in
            let response: PostgrestResponse<[CloudTransactionRow]>
            if let afterID {
                response = try await client
                    .from("budget_transactions")
                    .select("*", count: .exact)
                    .eq("budget_id", value: budgetId)
                    .gt("id", value: afterID)
                    .order("id", ascending: true)
                    .limit(Self.cloudPageSize)
                    .execute()
            } else {
                response = try await client
                    .from("budget_transactions")
                    .select("*", count: .exact)
                    .eq("budget_id", value: budgetId)
                    .order("id", ascending: true)
                    .limit(Self.cloudPageSize)
                    .execute()
            }
            return (response.value, response.count, response.value.last?.id)
        }
    }

    private func fetchAllSettlementRows(budgetId: UUID) async throws -> [CloudSettlementRow] {
        try await Self.fetchAllPages { afterID in
            let response: PostgrestResponse<[CloudSettlementRow]>
            if let afterID {
                response = try await client
                    .from("budget_settlements")
                    .select("*", count: .exact)
                    .eq("budget_id", value: budgetId)
                    .gt("id", value: afterID)
                    .order("id", ascending: true)
                    .limit(Self.cloudPageSize)
                    .execute()
            } else {
                response = try await client
                    .from("budget_settlements")
                    .select("*", count: .exact)
                    .eq("budget_id", value: budgetId)
                    .order("id", ascending: true)
                    .limit(Self.cloudPageSize)
                    .execute()
            }
            return (response.value, response.count, response.value.last?.id)
        }
    }

    static func fetchAllPages<Row>(
        _ fetchPage: (UUID?) async throws -> (rows: [Row], total: Int?, lastID: UUID?)
    ) async throws -> [Row] {
        var rows: [Row] = []
        var lastID: UUID?
        while true {
            // Keyset paging prevents inserts/deletes before the cursor from shifting later pages.
            // This is not an atomic snapshot: rows inserted behind the cursor or deleted after
            // being fetched reconcile on the next sync; strict snapshots need a server RPC.
            let page = try await fetchPage(lastID)
            guard let total = page.total, total >= 0 else {
                throw SupabaseBudgetSyncError.incompleteCloudPage
            }
            rows.append(contentsOf: page.rows)
            // PostgREST counts rows remaining after the cursor's filter, not
            // the original unfiltered table. Exhaust the cursor so a short
            // server page cannot be mistaken for EOF.
            if page.rows.isEmpty {
                guard total == 0 else {
                    throw SupabaseBudgetSyncError.incompleteCloudPage
                }
                return rows
            }
            guard total >= page.rows.count else {
                throw SupabaseBudgetSyncError.incompleteCloudPage
            }
            guard let nextID = page.lastID, nextID != lastID else {
                throw SupabaseBudgetSyncError.incompleteCloudPage
            }
            lastID = nextID
        }
    }

    func fetchSettings(userScopeId: String, budgetScopeId: String? = nil) async throws -> BudgetSettings? {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId

        let rows: [CloudBudgetSettingsRow] = try await client
            .from("budget_settings")
            .select()
            .eq("budget_id", value: budgetId)
            .execute()
            .value

        guard let row = rows.first else { return nil }
        try row.validateMoneyContract()
        return row.makeSettings()
    }

    func fetchCurrencyBaseline(
        userScopeId: String,
        budgetScopeId: String? = nil
    ) async throws -> CloudCurrencyBaselineSnapshot {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        let settings = try await fetchSettings(
            userScopeId: userScopeId,
            budgetScopeId: budgetId.uuidString
        )
        let transactionRows: [CloudRecordIdentityRow] = try await client
            .from("budget_transactions")
            .select("id")
            .eq("budget_id", value: budgetId)
            .limit(1)
            .execute()
            .value
        let settlementRows: [CloudRecordIdentityRow] = try await client
            .from("budget_settlements")
            .select("id")
            .eq("budget_id", value: budgetId)
            .limit(1)
            .execute()
            .value

        return CloudCurrencyBaselineSnapshot(
            settings: settings,
            hasTransactionOrSplit: !transactionRows.isEmpty,
            hasSettlement: !settlementRows.isEmpty
        )
    }

    func upsertSettings(_ settings: BudgetSettings, userScopeId: String, budgetScopeId: String? = nil) async throws {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId

        try await ensurePersonalBudget(userId: userId)

        let row = CloudBudgetSettingsRow(settings: settings, userId: userId, budgetId: budgetId)
        try await client
            .from("budget_settings")
            .upsert(row, onConflict: "budget_id")
            .execute()
    }

    func fetchMembers(userScopeId: String, budgetScopeId: String? = nil) async throws -> [BudgetMember] {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId

        let rows = try await budgetMemberRows(budgetId: budgetId)

        try rows.forEach { try $0.validateDates() }
        let memberships: [CloudBudgetMembershipRow] = try await client
            .from("budget_memberships")
            .select()
            .eq("budget_id", value: budgetId)
            .eq("status", value: "active")
            .execute()
            .value
        let rolesByUserId = Dictionary(
            memberships.map { ($0.userId, BudgetMemberRole(rawValue: $0.role) ?? .member) },
            uniquingKeysWith: { first, _ in first }
        )
        let members = rows.map { row in
            memberWithMembershipRole(row.makeMember(), rolesByUserId: rolesByUserId)
        }
        return BudgetMember.deduplicatedForBudget(members)
    }

    func upsertMembers(_ members: [BudgetMember], userScopeId: String, budgetScopeId: String? = nil) async throws {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId

        try await ensurePersonalBudget(userId: userId)

        guard !members.isEmpty else { return }
        let normalizedMembers = BudgetMember.deduplicatedForBudget(members)
        try normalizedMembers.forEach { try $0.validateForSync() }
        let candidateRows = Self.uniqueRows(
            normalizedMembers.map { CloudBudgetMemberRow(member: $0, userId: userId, budgetId: budgetId) },
            by: \.id
        )
        let existingRows = try await budgetMemberRows(budgetId: budgetId)
        let memberAliases = self.memberAliases(
            candidateRows: candidateRows,
            existingRows: existingRows,
            userId: userId,
            userEmail: nil
        )
        let rows = try await writableMemberRows(
            candidateRows,
            existingRows: existingRows,
            memberAliases: memberAliases,
            userId: userId,
            budgetId: budgetId,
            signedInMemberIds: Self.memberIdsIncludingAliases(
                signedInMemberIds(for: userId, userEmail: nil, in: normalizedMembers),
                aliases: memberAliases
            )
        )
        guard !rows.isEmpty else { return }
        try await client
            .from("budget_members")
            .upsert(rows, onConflict: "id")
            .execute()
    }

    func ensureSharedBudget(
        name: String,
        userScopeId: String,
        budgetId: UUID,
        ownerMemberId: UUID
    ) async throws -> BudgetSummary {
        guard GateDControlledBetaPolicy.allowsSharedBudgetInvites else {
            throw SupabaseBudgetSyncError.sharedBudgetInvitesUnavailable
        }

        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }

        try await ensurePersonalBudget(userId: userId)
        return try await ensureSharedBudget(
            ownerUserId: userId,
            name: name,
            budgetId: budgetId,
            ownerMemberId: ownerMemberId
        )
    }

    func fetchOwnedBudgets(userScopeId: String) async throws -> [BudgetSummary] {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }

        try await ensurePersonalBudget(userId: userId)
        let rows: [CloudBudgetRow] = try await client
            .from("budgets")
            .select()
            .eq("owner_user_id", value: userId)
            .execute()
            .value

        return rows
            .filter { $0.id != userId }
            .map { $0.makeSummary() }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func createInvite(displayName: String, email: String, userScopeId: String, budgetId: UUID) async throws {
        guard GateDControlledBetaPolicy.allowsSharedBudgetInvites else {
            throw SupabaseBudgetSyncError.sharedBudgetInvitesUnavailable
        }

        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }

        try await ensurePersonalBudget(userId: userId)
        try await validateBudgetOwner(userId: userId, budgetId: budgetId)
        let normalizedDisplayName = BudgetMember.normalizedDisplayName(displayName)
        guard !normalizedDisplayName.isEmpty,
              Self.normalizedEmail(email) != nil else {
            throw BudgetDataValidationError.emptyMemberName
        }

        let row = CloudBudgetInviteRow(
            displayName: normalizedDisplayName,
            email: email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            budgetId: budgetId,
            invitedByUserId: userId
        )

        try await client
            .from("budget_invites")
            .upsert(row, onConflict: "budget_id,email")
            .execute()
    }

    func fetchPendingInvites(email: String) async throws -> [BudgetInvite] {
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedEmail.isEmpty else { return [] }

        let rows: [CloudBudgetInviteRow] = try await client
            .from("budget_invites")
            .select()
            .eq("email", value: normalizedEmail)
            .eq("status", value: "pending")
            .execute()
            .value

        try rows.forEach { try $0.validateCreatedAt() }
        return rows.map { $0.makeInvite() }
    }

    func fetchMemberships(userScopeId: String) async throws -> [BudgetMembership] {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }

        let rows: [CloudBudgetMembershipRow] = try await client
            .from("budget_memberships")
            .select()
            .eq("user_id", value: userId)
            .eq("status", value: "active")
            .execute()
            .value

        let budgetNames = try await accessibleBudgetNamesByID()
        return rows.map { row in
            row.makeMembership(name: budgetNames[row.budgetId])
        }
    }

    func repairMemberProfileIfNeeded(userScopeId: String, userEmail: String, budgetScopeId: String? = nil) async throws {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        guard let normalizedEmail = Self.normalizedEmail(userEmail) else {
            return
        }

        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        let scopeKey = "\(userId.uuidString)|\(budgetId.uuidString)|\(normalizedEmail)"
        guard !repairedProfileScopeKeys.contains(scopeKey) else { return }

        try await client
            .from("budget_members")
            .update(CloudBudgetMemberRepairUpdateRow(authUserId: userId))
            .eq("budget_id", value: budgetId)
            .eq("email", value: normalizedEmail)
            .execute()

        repairedProfileScopeKeys.insert(scopeKey)
    }

    func acceptInvite(_ invite: BudgetInvite, userScopeId: String) async throws {
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }

        do {
            try await client
                .rpc("accept_budget_invite", params: AcceptBudgetInviteParameters(inviteId: invite.id))
                .execute()
            return
        } catch {
            // Keep compatibility while the migration rolls out, but never
            // fall back after an authorization or validation error from the
            // atomic function.
            guard Self.isMissingFunction(error, named: "accept_budget_invite") else {
                throw error
            }
        }

        let membership = CloudBudgetMembershipRow(
            budgetId: invite.budgetId,
            userId: userId,
            role: "member",
            status: "active"
        )

        try await client
            .from("budget_memberships")
            .upsert(membership, onConflict: "budget_id,user_id")
            .execute()

        try await client
            .from("budget_members")
            .update(CloudBudgetMemberAcceptedUpdateRow(authUserId: userId))
            .eq("budget_id", value: invite.budgetId)
            .eq("email", value: invite.email.lowercased())
            .execute()

        try await client
            .from("budget_invites")
            .update(CloudBudgetInviteUpdateRow(status: "accepted", acceptedByUserId: userId))
            .eq("id", value: invite.id)
            .execute()
    }

    func leaveBudget(userScopeId: String, budgetScopeId: String) async throws {
        guard GateDControlledBetaPolicy.allowsSharedBudgetLeave else {
            throw SupabaseBudgetSyncError.sharedBudgetLeaveUnavailable
        }

        guard let userId = UUID(uuidString: userScopeId),
              let budgetId = UUID(uuidString: budgetScopeId),
              budgetId != userId else {
            return
        }

        try await client
            .from("budget_memberships")
            .delete()
            .eq("budget_id", value: budgetId)
            .eq("user_id", value: userId)
            .execute()
    }

    func deleteMember(id: UUID, userScopeId: String, budgetScopeId: String? = nil) async throws {
        guard let userId = UUID(uuidString: userScopeId) else { return }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId

        try await client
            .from("budget_members")
            .delete()
            .eq("id", value: id)
            .eq("budget_id", value: budgetId)
            .execute()
    }

    func revokeMembership(memberUserId: UUID, userScopeId: String, budgetScopeId: String? = nil) async throws {
        guard let ownerId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? ownerId
        guard memberUserId != ownerId else { return }

        try await client
            .from("budget_memberships")
            .delete()
            .eq("budget_id", value: budgetId)
            .eq("user_id", value: memberUserId)
            .execute()
    }

    func deleteTransaction(
        id: UUID,
        expectedRowVersion: Int64? = nil,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID = UUID()
    ) async throws {
        guard let expectedRowVersion else {
            throw SupabaseBudgetSyncError.unsafePendingDeletion
        }
        _ = try await deleteTransactionSafely(
            id: id,
            expectedRowVersion: expectedRowVersion,
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId,
            mutationId: mutationId
        )
    }

    func mutateTransaction(
        _ transaction: Transaction,
        operation: String,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID = UUID(),
        memberAliases: [UUID: UUID] = [:]
    ) async throws -> SharedDataSafetyMutationResult {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        try transaction.validateForSync()
        let payload = TransactionMutationPayload(
            transaction: transaction,
            memberAliases: memberAliases
        )
        let params = SharedDataSafetyMutationParameters(
            budgetId: budgetId,
            recordId: transaction.id,
            expectedRowVersion: transaction.rowVersion ?? 0,
            clientMutationId: mutationId,
            operation: operation,
            payload: payload
        )
        do {
            return try await client
                .rpc(SharedDataSafetyMutationRPC.transaction.name, params: params)
                .execute()
                .value
        } catch {
            throw Self.mapMutationError(error)
        }
    }

    func mutateTransaction(
        id: UUID,
        expectedRowVersion: Int64,
        payload: TransactionMutationPayload,
        operation: String,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID = UUID()
    ) async throws -> SharedDataSafetyMutationResult {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        let params = SharedDataSafetyMutationParameters(
            budgetId: budgetId,
            recordId: id,
            expectedRowVersion: expectedRowVersion,
            clientMutationId: mutationId,
            operation: operation,
            payload: payload
        )
        do {
            return try await client
                .rpc(SharedDataSafetyMutationRPC.transaction.name, params: params)
                .execute()
                .value
        } catch {
            throw Self.mapMutationError(error)
        }
    }

    func deleteTransactionSafely(
        id: UUID,
        expectedRowVersion: Int64?,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID
    ) async throws -> SharedDataSafetyMutationResult {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        guard let expectedRowVersion else {
            throw SupabaseBudgetSyncError.unsafePendingDeletion
        }
        let params = SharedDataSafetyMutationParameters(
            budgetId: budgetId,
            recordId: id,
            expectedRowVersion: expectedRowVersion,
            clientMutationId: mutationId,
            operation: "delete",
            payload: EmptySharedDataSafetyPayload()
        )
        do {
            return try await client
                .rpc(SharedDataSafetyMutationRPC.transaction.name, params: params)
                .execute()
                .value
        } catch {
            throw Self.mapMutationError(error)
        }
    }

    func upsertTransaction(_ transaction: Transaction, userScopeId: String, budgetScopeId: String? = nil) async throws {
        try await upsertTransactions(
            [transaction],
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId
        )
    }

    func upsertTransactions(
        _ transactions: [Transaction],
        userScopeId: String,
        budgetScopeId: String? = nil
    ) async throws {
        guard !transactions.isEmpty else { return }
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        for transaction in transactions {
            let mutationId = transaction.lastMutationId ?? UUID()
            let result = try await mutateTransaction(
                transaction,
                operation: transaction.rowVersion == nil ? "insert" : "update",
                userScopeId: userScopeId,
                budgetScopeId: budgetScopeId,
                mutationId: mutationId
            )
            transaction.rowVersion = result.rowVersion
            transaction.lastMutationId = mutationId
        }
    }

    func upsertSettlement(_ settlement: Settlement, userScopeId: String, budgetScopeId: String? = nil) async throws {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        let mutationId = settlement.lastMutationId ?? UUID()
        let result = try await mutateSettlement(
            settlement,
            operation: settlement.rowVersion == nil ? "insert" : "update",
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId,
            mutationId: mutationId
        )
        settlement.rowVersion = result.rowVersion
        settlement.lastMutationId = mutationId
    }

    func deleteSettlement(
        id: UUID,
        expectedRowVersion: Int64? = nil,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID = UUID()
    ) async throws {
        guard let expectedRowVersion else {
            throw SupabaseBudgetSyncError.unsafePendingDeletion
        }
        _ = try await deleteSettlementSafely(
            id: id,
            expectedRowVersion: expectedRowVersion,
            userScopeId: userScopeId,
            budgetScopeId: budgetScopeId,
            mutationId: mutationId
        )
    }

    func mutateSettlement(
        _ settlement: Settlement,
        operation: String,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID = UUID(),
        memberAliases: [UUID: UUID] = [:]
    ) async throws -> SharedDataSafetyMutationResult {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        try settlement.validateForSync()
        let params = SharedDataSafetyMutationParameters(
            budgetId: budgetId,
            recordId: settlement.id,
            expectedRowVersion: settlement.rowVersion ?? 0,
            clientMutationId: mutationId,
            operation: operation,
            payload: SettlementMutationPayload(settlement: settlement, memberAliases: memberAliases)
        )
        do {
            return try await client
                .rpc(SharedDataSafetyMutationRPC.settlement.name, params: params)
                .execute()
                .value
        } catch {
            throw Self.mapMutationError(error)
        }
    }

    func mutateSettlement(
        id: UUID,
        expectedRowVersion: Int64,
        payload: SettlementMutationPayload,
        operation: String,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID = UUID()
    ) async throws -> SharedDataSafetyMutationResult {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        let params = SharedDataSafetyMutationParameters(
            budgetId: budgetId,
            recordId: id,
            expectedRowVersion: expectedRowVersion,
            clientMutationId: mutationId,
            operation: operation,
            payload: payload
        )
        do {
            return try await client
                .rpc(SharedDataSafetyMutationRPC.settlement.name, params: params)
                .execute()
                .value
        } catch {
            throw Self.mapMutationError(error)
        }
    }

    func deleteSettlementSafely(
        id: UUID,
        expectedRowVersion: Int64?,
        userScopeId: String,
        budgetScopeId: String? = nil,
        mutationId: UUID
    ) async throws -> SharedDataSafetyMutationResult {
        guard SharedDataSafetyGate.isEnabled else {
            throw SupabaseBudgetSyncError.sharedDataSafetyDisabled
        }
        guard let userId = UUID(uuidString: userScopeId) else {
            throw SupabaseBudgetSyncError.missingUser
        }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId
        guard let expectedRowVersion else {
            throw SupabaseBudgetSyncError.unsafePendingDeletion
        }
        let params = SharedDataSafetyMutationParameters(
            budgetId: budgetId,
            recordId: id,
            expectedRowVersion: expectedRowVersion,
            clientMutationId: mutationId,
            operation: "delete",
            payload: EmptySharedDataSafetyPayload()
        )
        do {
            return try await client
                .rpc(SharedDataSafetyMutationRPC.settlement.name, params: params)
                .execute()
                .value
        } catch {
            throw Self.mapMutationError(error)
        }
    }

    private static func mapMutationError(_ error: Error) -> Error {
        if error is URLError || error is CancellationError || error is SupabaseBudgetSyncError { return error }
        let message = error.localizedDescription.lowercased()
        if message.contains("budget_transactions_positive_cent_amount") ||
            message.contains("budget_transactions_valid_splits") {
            return SupabaseBudgetSyncError.invalidLocalMoneyAmount
        }
        if message.contains("idempotency_mismatch") {
            return SupabaseBudgetSyncError.idempotencyMismatch
        }
        if message.contains("remote_deleted") {
            return SupabaseBudgetSyncError.remoteDeleted
        }
        if message.contains("record_not_found") {
            return SupabaseBudgetSyncError.mutationRecordNotFound
        }
        if message.contains("invalid_member_reference") {
            return SupabaseBudgetSyncError.invalidMemberReference
        }
        if message.contains("member_reference_forbidden") {
            return SupabaseBudgetSyncError.memberReferenceForbidden
        }
        if (error as? PostgrestError)?.code == "42501",
           message.contains("the caller is not an active household member.") ||
           message.contains("only the authenticated creator or household owner can mutate this") {
            return SupabaseBudgetSyncError.financialWriteForbidden
        }
        if (error as? PostgrestError)?.code == "PT409" ||
            message.contains("changed on another device") ||
            message.contains("the transaction already exists") ||
            message.contains("the settlement already exists") {
            return SupabaseBudgetSyncError.sharedDataMutationConflict
        }
        return error
    }

    func deleteAllBudgetData(userScopeId: String, budgetScopeId: String? = nil) async throws {
        guard let userId = UUID(uuidString: userScopeId) else { return }
        let budgetId = UUID(uuidString: budgetScopeId ?? userScopeId) ?? userId

        try await client
            .from("budget_transactions")
            .delete()
            .eq("budget_id", value: budgetId)
            .execute()

        try await client
            .from("budget_settlements")
            .delete()
            .eq("budget_id", value: budgetId)
            .execute()
    }

    private func ensurePersonalBudget(userId: UUID) async throws {
        guard !ensuredPersonalBudgetUserIds.contains(userId) else { return }

        let budget = CloudBudgetRow(
            id: userId,
            ownerUserId: userId,
            name: "My Budget"
        )
        let membership = CloudBudgetMembershipRow(
            budgetId: userId,
            userId: userId,
            role: "owner",
            status: "active"
        )

        try await client
            .from("budgets")
            .upsert(budget, onConflict: "id")
            .execute()

        try await client
            .from("budget_memberships")
            .upsert(membership, onConflict: "budget_id,user_id")
            .execute()

        ensuredPersonalBudgetUserIds.insert(userId)
    }

    private func ensureSharedBudget(
        ownerUserId: UUID,
        name: String,
        budgetId: UUID,
        ownerMemberId: UUID
    ) async throws -> BudgetSummary {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = normalizedName.isEmpty ? "Shared Budget" : normalizedName
        let ownedBudgets: [CloudBudgetRow] = try await client
            .from("budgets")
            .select()
            .eq("owner_user_id", value: ownerUserId)
            .execute()
            .value

        if let existing = ownedBudgets.first(where: {
            $0.id != ownerUserId && $0.name.localizedCaseInsensitiveCompare(safeName) == .orderedSame
        }) {
            // Heal a legacy non-atomic attempt that committed the budget row
            // but failed before creating its owner membership.
            try await client
                .from("budget_memberships")
                .upsert(
                    CloudBudgetMembershipRow(
                        budgetId: existing.id,
                        userId: ownerUserId,
                        role: "owner",
                        status: "active"
                    ),
                    onConflict: "budget_id,user_id"
                )
                .execute()
            return existing.makeSummary()
        }

        do {
            let createdBudgetId: UUID = try await client
                .rpc(
                    "create_budget_household",
                    params: CreateBudgetHouseholdParameters(
                        name: safeName,
                        budgetId: budgetId,
                        ownerMemberId: ownerMemberId
                    )
                )
                .execute()
                .value
            return BudgetSummary(id: createdBudgetId, name: safeName)
        } catch {
            // Older database deployments used the direct table bootstrap.
            // Only use it when the atomic function itself is unavailable.
            guard Self.isMissingFunction(error, named: "create_budget_household") else {
                throw error
            }
        }

        let budget = CloudBudgetRow(
            id: budgetId,
            ownerUserId: ownerUserId,
            name: safeName
        )
        let membership = CloudBudgetMembershipRow(
            budgetId: budget.id,
            userId: ownerUserId,
            role: "owner",
            status: "active"
        )

        try await client
            .from("budgets")
            .insert(budget)
            .execute()

        try await client
            .from("budget_memberships")
            .upsert(membership, onConflict: "budget_id,user_id")
            .execute()

        return budget.makeSummary()
    }

    private func validateBudgetOwner(userId: UUID, budgetId: UUID) async throws {
        let rows: [CloudBudgetMembershipRow] = try await client
            .from("budget_memberships")
            .select()
            .eq("budget_id", value: budgetId)
            .eq("user_id", value: userId)
            .eq("role", value: "owner")
            .eq("status", value: "active")
            .execute()
            .value

        guard !rows.isEmpty else {
            throw SupabaseBudgetSyncError.notBudgetOwner
        }
    }

    private func accessibleBudgetNamesByID() async throws -> [UUID: String] {
        let rows: [CloudBudgetRow] = try await client
            .from("budgets")
            .select()
            .execute()
            .value

        return Dictionary(
            rows.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private static func isDefaultSampleMembers(_ members: [BudgetMember]) -> Bool {
        let memberIds = Set(members.map(\.id))
        let sampleIds = Set(BudgetSampleData.members.map(\.id))
        return memberIds == sampleIds
    }

    private func budgetMemberRows(budgetId: UUID) async throws -> [CloudBudgetMemberRow] {
        try await client
            .from("budget_members")
            .select()
            .eq("budget_id", value: budgetId)
            .execute()
            .value
    }

    private func signedInMemberIds(for userId: UUID, userEmail: String?, in members: [BudgetMember]) -> Set<UUID> {
        let normalizedSignedInEmail = Self.normalizedEmail(userEmail)
        let matchingIds = members.compactMap { member -> UUID? in
            if member.id == userId || member.authUserId == userId {
                return member.id
            }
            if let normalizedSignedInEmail,
               Self.normalizedEmail(member.email) == normalizedSignedInEmail {
                return member.id
            }
            return nil
        }

        return Set(matchingIds + [userId])
    }

    private func memberAliases(
        candidateRows: [CloudBudgetMemberRow],
        existingRows: [CloudBudgetMemberRow],
        userId: UUID,
        userEmail: String?
    ) -> [UUID: UUID] {
        let rows = existingRows + candidateRows
        guard !rows.isEmpty else { return [:] }

        var aliases: [UUID: UUID] = [:]
        for row in rows {
            let matches = rows.filter { Self.representsSameCloudMember($0, row) }
            guard let canonical = Self.preferredCloudMemberRow(matches),
                  canonical.id != row.id else {
                if let authUserId = row.authUserId,
                   authUserId != row.id {
                    aliases[authUserId] = row.id
                }
                continue
            }
            aliases[row.id] = canonical.id
            if let authUserId = row.authUserId,
               authUserId != canonical.id {
                aliases[authUserId] = canonical.id
            }
        }

        let signedInMatches = rows.filter {
            Self.isSignedInCloudMember($0, userId: userId, userEmail: userEmail)
        }
        if let signedInCanonical = Self.preferredCloudMemberRow(signedInMatches),
           signedInCanonical.id != userId {
            aliases[userId] = signedInCanonical.id
        }

        return aliases.filter { $0.key != $0.value }
    }

    private static func validMemberIds(
        candidateRows: [CloudBudgetMemberRow],
        existingRows: [CloudBudgetMemberRow],
        aliases: [UUID: UUID]
    ) -> Set<UUID> {
        var ids = Set((candidateRows + existingRows).map(\.id))
        ids.formUnion(aliases.values)
        return ids
    }

    private static func memberIdsIncludingAliases(_ ids: Set<UUID>, aliases: [UUID: UUID]) -> Set<UUID> {
        var expanded = ids
        for id in ids {
            if let canonicalId = aliases[id] {
                expanded.insert(canonicalId)
            }
        }

        for (sourceId, canonicalId) in aliases where expanded.contains(canonicalId) {
            expanded.insert(sourceId)
        }

        return expanded
    }

    private func writableMemberRows(
        _ rows: [CloudBudgetMemberRow],
        existingRows: [CloudBudgetMemberRow],
        memberAliases: [UUID: UUID],
        userId: UUID,
        budgetId: UUID,
        signedInMemberIds: Set<UUID>
    ) async throws -> [CloudBudgetMemberRow] {
        guard !rows.isEmpty else { return [] }

        let cloudMemberOwnersByID = Dictionary(existingRows.map { ($0.id, $0.userId) }, uniquingKeysWith: { first, _ in first })
        let canCreateMemberRows = try await isActiveBudgetOwner(userId: userId, budgetId: budgetId)

        return rows.filter { row in
            if let canonicalId = memberAliases[row.id],
               canonicalId != row.id {
                return false
            }

            if let existingOwnerId = cloudMemberOwnersByID[row.id] {
                return existingOwnerId == userId || row.authUserId == userId || signedInMemberIds.contains(row.id)
            }

            return canCreateMemberRows || row.authUserId == userId || signedInMemberIds.contains(row.id)
        }
    }

    private static func representsSameCloudMember(_ lhs: CloudBudgetMemberRow, _ rhs: CloudBudgetMemberRow) -> Bool {
        if lhs.id == rhs.id {
            return true
        }

        if let lhsAuthUserId = lhs.authUserId,
           lhsAuthUserId == rhs.authUserId || lhsAuthUserId == rhs.id {
            return true
        }

        if let rhsAuthUserId = rhs.authUserId,
           rhsAuthUserId == lhs.id {
            return true
        }

        guard let lhsEmail = normalizedEmail(lhs.email),
              let rhsEmail = normalizedEmail(rhs.email) else {
            return false
        }

        return lhsEmail == rhsEmail
    }

    private static func isSignedInCloudMember(_ row: CloudBudgetMemberRow, userId: UUID, userEmail: String?) -> Bool {
        if row.id == userId || row.authUserId == userId {
            return true
        }

        guard let signedInEmail = normalizedEmail(userEmail) else {
            return false
        }

        return normalizedEmail(row.email) == signedInEmail
    }

    private static func preferredCloudMemberRow(_ rows: [CloudBudgetMemberRow]) -> CloudBudgetMemberRow? {
        rows.max { lhs, rhs in
            let lhsScore = cloudMemberCanonicalScore(lhs)
            let rhsScore = cloudMemberCanonicalScore(rhs)

            if lhsScore != rhsScore {
                return lhsScore < rhsScore
            }

            let lhsDate = CloudISO8601DateCodec.date(from: lhs.createdDate) ?? .distantFuture
            let rhsDate = CloudISO8601DateCodec.date(from: rhs.createdDate) ?? .distantFuture
            return lhsDate > rhsDate
        }
    }

    private static func cloudMemberCanonicalScore(_ row: CloudBudgetMemberRow) -> Int {
        var score = 0
        if row.inviteStatus == InviteStatus.active.rawValue { score += 100 }
        if row.authUserId != nil { score += 80 }
        if row.usesDedicatedMemberId { score += 60 }
        if row.joinedDate != nil { score += 20 }
        if normalizedEmail(row.email) != nil { score += 10 }
        if row.role == BudgetMemberRole.owner.rawValue { score += 5 }
        return score
    }

    private func isActiveBudgetOwner(userId: UUID, budgetId: UUID) async throws -> Bool {
        let rows: [CloudBudgetMembershipRow] = try await client
            .from("budget_memberships")
            .select()
            .eq("budget_id", value: budgetId)
            .eq("user_id", value: userId)
            .eq("role", value: "owner")
            .eq("status", value: "active")
            .execute()
            .value

        return !rows.isEmpty
    }

    private func memberWithMembershipRole(
        _ member: BudgetMember,
        rolesByUserId: [UUID: BudgetMemberRole]
    ) -> BudgetMember {
        let membershipRole = member.authUserId.flatMap { rolesByUserId[$0] }
            ?? rolesByUserId[member.id]
            ?? member.role

        guard membershipRole != member.role else {
            return member
        }

        return BudgetMember(
            id: member.id,
            displayName: member.displayName,
            email: member.email,
            initials: member.displayInitials,
            color: member.color,
            authUserId: member.authUserId,
            role: membershipRole,
            inviteStatus: member.inviteStatus,
            joinedDate: member.joinedDate,
            createdDate: member.createdDate
        )
    }

    private static func normalizedEmail(_ email: String?) -> String? {
        guard let email else { return nil }
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    private static func uniqueRows<Row>(_ rows: [Row], by keyPath: KeyPath<Row, UUID>) -> [Row] {
        var orderedIds: [UUID] = []
        var rowsById: [UUID: Row] = [:]

        for row in rows {
            let id = row[keyPath: keyPath]
            if rowsById[id] == nil {
                orderedIds.append(id)
            }
            rowsById[id] = row
        }

        return orderedIds.compactMap { rowsById[$0] }
    }

    private static func isMissingFunction(_ error: Error, named functionName: String) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains(functionName.lowercased()) &&
            (message.contains("schema cache") ||
                message.contains("could not find") ||
                message.contains("does not exist"))
    }

    // Only a reviewed chain may release dirty rows for replacement. Limit
    // the merge to that one identity, including the missing-remote case.
    func acceptRemote(
        _ remote: ReviewedRemoteState, record: FinancialRecord, rows: ScopedFinancialRows, in context: ModelContext,
        aliases: [UUID: UUID], validMemberIds: Set<UUID>
    ) {
        for model in rows.models(for: record) { model.needsSync = false }
        switch remote {
        case .transaction(let row):
            merge([row], into: context, existing: rows.transactions.filter { $0.id == record.id },
                  ownerUserId: record.scope.budget, memberAliases: aliases, validMemberIds: validMemberIds)
        case .settlement(let row):
            merge([row], into: context, existing: rows.settlements.filter { $0.id == record.id },
                  ownerUserId: record.scope.budget, memberAliases: aliases)
        case .missing:
            switch record.entity {
            case .transaction:
                for row in rows.transactions where row.id == record.id { context.delete(row) }
            case .settlement:
                for row in rows.settlements where row.id == record.id { context.delete(row) }
            }
        }
    }

    // A clean copy is replaceable. Multiple pending copies have no reliable
    // ordering in SwiftData, so preserve every one and hold that ID for review.
    private func mergeCandidates<Model: LocalFinancialModel>(
        _ models: [Model], protected: Set<UUID>, in context: ModelContext
    ) -> [UUID: Model] {
        var result: [UUID: Model] = [:]
        for (id, group) in Dictionary(grouping: models.filter { !$0.isDeleted }, by: \.financialID) {
            let dirty = group.filter(\.needsSync)
            let keeper = dirty.first ?? group.max { ($0.rowVersion ?? 0) < ($1.rowVersion ?? 0) }
            guard let keeper else { continue }
            for model in group where model !== keeper && !model.needsSync {
                context.delete(model)
            }
            if !protected.contains(id) { result[id] = keeper }
        }
        return result
    }

    private func merge(
        _ rows: [CloudTransactionRow],
        into context: ModelContext,
        existing transactions: [Transaction],
        ownerUserId: String,
        memberAliases: [UUID: UUID] = [:],
        validMemberIds: Set<UUID> = [],
        pendingDeletedIDs: Set<UUID> = []
    ) {
        let existingById = mergeCandidates(transactions, protected: pendingDeletedIDs, in: context)
        for row in Self.uniqueRows(rows, by: \.id) where !pendingDeletedIDs.contains(row.id) {
            if let transaction = existingById[row.id] {
                guard !transaction.needsSync, (row.rowVersion ?? 0) >= (transaction.rowVersion ?? 0) else { continue }
                if !row.matches(transaction, ownerUserId: ownerUserId, memberAliases: memberAliases,
                                validMemberIds: validMemberIds) {
                    row.apply(to: transaction, ownerUserId: ownerUserId, memberAliases: memberAliases,
                              validMemberIds: validMemberIds)
                }
                if !row.splitsMatch(transaction, memberAliases: memberAliases) {
                    rebuildSplits(for: transaction, from: row, memberAliases: memberAliases, in: context)
                }
            } else {
                let transaction = row.makeTransaction(
                    ownerUserId: ownerUserId, memberAliases: memberAliases, validMemberIds: validMemberIds
                )
                context.insert(transaction)
                rebuildSplits(for: transaction, from: row, memberAliases: memberAliases, in: context)
            }
        }
    }

    private func rebuildSplits(
        for transaction: Transaction,
        from row: CloudTransactionRow,
        memberAliases: [UUID: UUID],
        in context: ModelContext,
        rolloutEnabled: Bool = MoneyServerBridgeRollout.isEnabled
    ) {
        // Reuse surviving children. An alias-only refresh must not erase
        // exact values when the money bridge is off.
        var existing: [UUID: TransactionSplit] = [:]
        for split in Array(transaction.splits) {
            if existing[split.id] == nil {
                existing[split.id] = split
            } else {
                context.delete(split)
            }
        }
        let exactByID = Dictionary(
            (row.splitsMinorUnits ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for splitRow in Self.uniqueRows(row.splits, by: \.id) where splitRow.amount > 0 {
            let exact = rolloutEnabled ? exactByID[splitRow.id] : nil
            let member = CloudTransactionRow.resolvedMemberId(splitRow.memberId, aliases: memberAliases)
            if let split = existing.removeValue(forKey: splitRow.id) {
                if rolloutEnabled || split.amount != splitRow.amount {
                    split.amountMinorUnits = exact?.amountMinorUnits
                    split.currencyCode = exact?.currencyCode
                }
                split.memberId = member
                split.amount = splitRow.amount
                continue
            }
            context.insert(
                TransactionSplit(
                    id: splitRow.id,
                    memberId: member,
                    amount: splitRow.amount,
                    amountMinorUnits: exact?.amountMinorUnits,
                    currencyCode: exact?.currencyCode,
                    transaction: transaction
                )
            )
        }
        for removed in existing.values { context.delete(removed) }
    }

    private func pruneLocalRowsMissingFromCloud(
        localTransactions: [Transaction],
        localSettlements: [Settlement],
        pulledTransactions: [CloudTransactionRow],
        pulledSettlements: [CloudSettlementRow],
        pushedTransactionIDs: Set<UUID>,
        pushedSettlementIDs: Set<UUID>,
        pendingDeletedTransactionIDs: Set<UUID>,
        pendingDeletedSettlementIDs: Set<UUID>,
        in context: ModelContext
    ) {
        let pulledTransactionIDs = Set(pulledTransactions.map(\.id))
        let pulledSettlementIDs = Set(pulledSettlements.map(\.id))

        // Rows flagged needsSync were created or edited locally and have not
        // been confirmed in the cloud yet (e.g. offline work) - never treat
        // their absence from the cloud as a remote delete.
        for transaction in localTransactions
        where !pulledTransactionIDs.contains(transaction.id)
            && !pushedTransactionIDs.contains(transaction.id)
            && !pendingDeletedTransactionIDs.contains(transaction.id)
            && !transaction.needsSync {
            context.delete(transaction)
        }

        for settlement in localSettlements
        where !pulledSettlementIDs.contains(settlement.id)
            && !pushedSettlementIDs.contains(settlement.id)
            && !pendingDeletedSettlementIDs.contains(settlement.id)
            && !settlement.needsSync {
            context.delete(settlement)
        }
    }

    private func merge(
        _ rows: [CloudSettlementRow],
        into context: ModelContext,
        existing settlements: [Settlement],
        ownerUserId: String,
        memberAliases: [UUID: UUID] = [:],
        pendingDeletedIDs: Set<UUID> = []
    ) {
        let existingById = mergeCandidates(settlements, protected: pendingDeletedIDs, in: context)
        for row in Self.uniqueRows(rows, by: \.id) where !pendingDeletedIDs.contains(row.id) {
            if let settlement = existingById[row.id] {
                guard !settlement.needsSync, (row.rowVersion ?? 0) >= (settlement.rowVersion ?? 0) else { continue }
                if !row.matches(settlement, ownerUserId: ownerUserId, memberAliases: memberAliases) {
                    row.apply(to: settlement, ownerUserId: ownerUserId, memberAliases: memberAliases)
                }
            } else {
                context.insert(row.makeSettlement(ownerUserId: ownerUserId, memberAliases: memberAliases))
            }
        }
    }
}
