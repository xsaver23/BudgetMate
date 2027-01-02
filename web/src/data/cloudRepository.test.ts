import { afterEach, describe, expect, it, vi } from "vitest";
import {
  applyMembershipRoles,
  buildSettlementGateCMutation,
  buildTransactionGateCMutation,
  deduplicateMembersForBudget,
  mapMember,
  mapSettlement,
  mapTransaction,
  memberIdentityScopesByBudget,
  normalizeCloudId,
  pendingGateCFinancialMutations,
  remapSettlementMembers,
  remapTransactionMembers,
  selectCloudBudgetId
} from "./cloudRepository";
import { consumedExpense, memberExpenseTotals, settlementSuggestions } from "../domain/budgetMath";
import type { BudgetMember, BudgetTransaction, Settlement } from "../domain/types";

const budgetA = "11111111-1111-4111-8111-111111111111";
const budgetB = "22222222-2222-4222-8222-222222222222";
const aliceAuthId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1";
const bobAuthId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb1";
const aliceMemberIdA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2";
const bobMemberIdA = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb2";
const aliceMemberIdB = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3";
const bobMemberIdB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb3";
const txId = "cccccccc-cccc-4ccc-8ccc-ccccccccccc1";
const splitAliceId = "dddddddd-dddd-4ddd-8ddd-ddddddddddd1";
const splitBobId = "dddddddd-dddd-4ddd-8ddd-ddddddddddd2";
const settlementId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee1";

function mixUuidCase(value: string): string {
  return value
    .split("")
    .map((char, index) => (index % 2 === 0 ? char.toUpperCase() : char.toLowerCase()))
    .join("");
}

function makeMemberRow(overrides: Partial<Parameters<typeof mapMember>[0]> = {}): Parameters<typeof mapMember>[0] {
  return {
    id: aliceMemberIdA,
    user_id: aliceAuthId,
    budget_id: budgetA,
    display_name: "Alice",
    email: "alice@example.com",
    initials: "AL",
    color: "#3B8FE2",
    auth_user_id: aliceAuthId,
    role: "owner",
    invite_status: "active",
    joined_date: "2026-07-01T12:00:00Z",
    created_date: "2026-07-01T12:00:00Z",
    ...overrides
  };
}

function makeTransactionRow(
  overrides: Partial<Parameters<typeof mapTransaction>[0]> = {}
): Parameters<typeof mapTransaction>[0] {
  return {
    id: txId,
    user_id: aliceAuthId,
    created_by_user_id: aliceAuthId,
    budget_id: budgetA,
    title: "Dinner",
    amount: 100,
    amount_minor_units: 10000,
    currency_code: "USD",
    type: "expense",
    category: "restaurant",
    payment_method: "card",
    created_by_member_id: aliceMemberIdA,
    date: "2026-07-15T12:00:00Z",
    occurred_on: "2026-07-15",
    row_version: 1,
    created_at: "2026-07-15T12:00:00Z",
    recurrence_rule: null,
    splits: [
      { id: splitAliceId, member_id: aliceMemberIdA, amount: 50 },
      { id: splitBobId, member_id: bobMemberIdA, amount: 50 }
    ],
    splits_minor_units: [
      { id: splitAliceId, member_id: aliceMemberIdA, amount_minor_units: 5000, currency_code: "USD" },
      { id: splitBobId, member_id: bobMemberIdA, amount_minor_units: 5000, currency_code: "USD" }
    ],
    ...overrides
  };
}

function makeSettlementRow(
  overrides: Partial<Parameters<typeof mapSettlement>[0]> = {}
): Parameters<typeof mapSettlement>[0] {
  return {
    id: settlementId,
    user_id: bobAuthId,
    created_by_user_id: bobAuthId,
    budget_id: budgetA,
    from_member_id: bobMemberIdA,
    to_member_id: aliceMemberIdA,
    amount: 20,
    amount_minor_units: 2000,
    currency_code: "USD",
    date: "2026-07-16T12:00:00Z",
    occurred_on: "2026-07-16",
    row_version: 1,
    ...overrides
  };
}

function decodeHouseholdSnapshot(input: {
  memberRows: Parameters<typeof mapMember>[0][];
  membershipRows?: Parameters<typeof applyMembershipRoles>[1];
  transactionRows: Parameters<typeof mapTransaction>[0][];
  settlementRows?: Parameters<typeof mapSettlement>[0][];
  userId: string;
  userEmail?: string;
}) {
  const mappedMembers = input.memberRows.map(mapMember);
  const membersWithRoles = applyMembershipRoles(mappedMembers, input.membershipRows ?? []);
  const canonicalMembers = deduplicateMembersForBudget(membersWithRoles);
  const scopes = memberIdentityScopesByBudget(membersWithRoles, canonicalMembers, input.userId, input.userEmail);

  const transactions = input.transactionRows.map(mapTransaction).map((transaction) => {
    const scope = scopes.get(transaction.budgetId);
    return scope ? remapTransactionMembers(transaction, scope.aliases, scope.validMemberIds) : transaction;
  });

  const settlements = (input.settlementRows ?? []).map(mapSettlement).map((settlement) => {
    const scope = scopes.get(settlement.budgetId);
    return scope ? remapSettlementMembers(settlement, scope.aliases) : settlement;
  });

  return { members: canonicalMembers, scopes, transactions, settlements };
}

class MemoryStorage implements Storage {
  private readonly store = new Map<string, string>();

  get length(): number {
    return this.store.size;
  }

  clear(): void {
    this.store.clear();
  }

  getItem(key: string): string | null {
    return this.store.get(key) ?? null;
  }

  key(index: number): string | null {
    return Array.from(this.store.keys())[index] ?? null;
  }

  removeItem(key: string): void {
    this.store.delete(key);
  }

  setItem(key: string, value: string): void {
    this.store.set(key, value);
  }
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("cloud UUID normalization and local identifier preservation", () => {
  it("normalizes lowercase, uppercase, and mixed-case UUIDs while preserving non-UUID local identifiers", () => {
    expect(normalizeCloudId(bobMemberIdA)).toBe(bobMemberIdA);
    expect(normalizeCloudId(bobMemberIdA.toUpperCase())).toBe(bobMemberIdA);
    expect(normalizeCloudId(mixUuidCase(bobMemberIdA))).toBe(bobMemberIdA);
    expect(normalizeCloudId(`  ${bobMemberIdA.toUpperCase()}  `)).toBe(bobMemberIdA);

    expect(normalizeCloudId("Local-Member-Alice")).toBe("Local-Member-Alice");
    expect(normalizeCloudId("Household_Budget_01")).toBe("Household_Budget_01");
    expect(normalizeCloudId("not-a-uuid-1234")).toBe("not-a-uuid-1234");
    expect(normalizeCloudId("")).toBe("");
  });
});

describe("legacy and exact split decoding across UUID casing", () => {
  it("joins lower, upper, and mixed UUID split IDs and nested member_id/memberId into one share per member with exact-money precedence", () => {
    const mapped = mapTransaction(
      makeTransactionRow({
        id: txId.toUpperCase(),
        budget_id: mixUuidCase(budgetA),
        user_id: aliceAuthId.toUpperCase(),
        created_by_user_id: mixUuidCase(aliceAuthId),
        created_by_member_id: aliceMemberIdA.toUpperCase(),
        amount: 99.98,
        amount_minor_units: 10000,
        splits: [
          { id: splitAliceId.toUpperCase(), member_id: aliceMemberIdA.toUpperCase(), amount: 49.99 },
          { id: mixUuidCase(splitBobId), memberId: bobMemberIdA.toUpperCase(), amount: 49.99 }
        ],
        splits_minor_units: [
          { id: splitAliceId, member_id: aliceMemberIdA, amount_minor_units: 5000, currency_code: "USD" },
          { id: splitBobId, memberId: mixUuidCase(bobMemberIdA), amount_minor_units: 5000, currency_code: "USD" }
        ]
      })
    );

    expect(mapped.id).toBe(txId);
    expect(mapped.budgetId).toBe(budgetA);
    expect(mapped.userId).toBe(aliceAuthId);
    expect(mapped.createdByUserId).toBe(aliceAuthId);
    expect(mapped.createdByMemberId).toBe(aliceMemberIdA);
    expect(mapped.amount).toBe(100);
    expect(mapped.amountMinorUnits).toBe(10000);
    expect(mapped.splits).toEqual([
      {
        id: splitAliceId,
        memberId: aliceMemberIdA,
        amount: 50,
        amountMinorUnits: 5000,
        currencyCode: "USD"
      },
      {
        id: splitBobId,
        memberId: bobMemberIdA,
        amount: 50,
        amountMinorUnits: 5000,
        currencyCode: "USD"
      }
    ]);
  });

  it("decodes exact-only splits and avoids duplicate shares from casing differences", () => {
    const exactOnly = mapTransaction(
      makeTransactionRow({
        splits: null,
        splits_minor_units: [
          { id: splitAliceId.toUpperCase(), member_id: aliceMemberIdA.toUpperCase(), amount_minor_units: 5000, currency_code: "usd" },
          { id: mixUuidCase(splitBobId), memberId: mixUuidCase(bobMemberIdA), amount_minor_units: 5000, currency_code: "USD" }
        ]
      })
    );

    expect(exactOnly.splits).toHaveLength(2);
    expect(exactOnly.splits).toEqual([
      { id: splitAliceId, memberId: aliceMemberIdA, amount: 50, amountMinorUnits: 5000, currencyCode: "USD" },
      { id: splitBobId, memberId: bobMemberIdA, amount: 50, amountMinorUnits: 5000, currencyCode: "USD" }
    ]);

    const duplicateCasingLegacy = mapTransaction(
      makeTransactionRow({
        splits: [
          { id: splitAliceId.toUpperCase(), member_id: aliceMemberIdA.toUpperCase(), amount: 50 },
          { id: splitAliceId, member_id: aliceMemberIdA, amount: 50 },
          { id: splitBobId.toUpperCase(), memberId: bobMemberIdA.toUpperCase(), amount: 50 }
        ],
        splits_minor_units: [
          { id: splitAliceId, member_id: aliceMemberIdA, amount_minor_units: 5000, currency_code: "USD" },
          { id: splitBobId, member_id: bobMemberIdA, amount_minor_units: 5000, currency_code: "USD" }
        ]
      })
    );

    expect(duplicateCasingLegacy.splits).toHaveLength(2);
    expect(duplicateCasingLegacy.splits.map((split) => split.memberId)).toEqual([aliceMemberIdA, bobMemberIdA]);
  });

  it("produces $50 spending and $50 debt for Bob on a $100 split across lower, upper, and mixed UUID payloads", () => {
    const baseMembers = [
      makeMemberRow({ id: aliceMemberIdA, display_name: "Alice", email: "alice@example.com", auth_user_id: aliceAuthId, role: "owner" }),
      makeMemberRow({ id: bobMemberIdA, display_name: "Bob", email: "bob@example.com", auth_user_id: bobAuthId, role: "member" })
    ];

    const variants: Array<{ name: string; row: Parameters<typeof mapTransaction>[0] }> = [
      {
        name: "lowercase UUIDs",
        row: makeTransactionRow()
      },
      {
        name: "uppercase nested split UUIDs (legacy iOS)",
        row: makeTransactionRow({
          splits: [
            { id: splitAliceId.toUpperCase(), member_id: aliceMemberIdA.toUpperCase(), amount: 50 },
            { id: splitBobId.toUpperCase(), member_id: bobMemberIdA.toUpperCase(), amount: 50 }
          ],
          splits_minor_units: null
        })
      },
      {
        name: "mixed legacy/exact UUID casing",
        row: makeTransactionRow({
          created_by_member_id: mixUuidCase(aliceMemberIdA),
          splits: [
            { id: splitAliceId.toUpperCase(), member_id: aliceMemberIdA.toUpperCase(), amount: 50 },
            { id: mixUuidCase(splitBobId), memberId: bobMemberIdA.toUpperCase(), amount: 50 }
          ],
          splits_minor_units: [
            { id: splitAliceId, member_id: aliceMemberIdA, amount_minor_units: 5000, currency_code: "USD" },
            { id: splitBobId, member_id: bobMemberIdA, amount_minor_units: 5000, currency_code: "USD" }
          ]
        })
      }
    ];

    for (const variant of variants) {
      const snapshot = decodeHouseholdSnapshot({
        memberRows: baseMembers,
        transactionRows: [variant.row],
        userId: aliceAuthId,
        userEmail: "alice@example.com"
      });

      expect(snapshot.transactions).toHaveLength(1);
      expect(snapshot.transactions[0].splits).toHaveLength(2);
      expect(consumedExpense(snapshot.transactions[0], aliceMemberIdA)).toBe(50);
      expect(consumedExpense(snapshot.transactions[0], bobMemberIdA)).toBe(50);

      const totalsById = new Map(
        memberExpenseTotals(snapshot.transactions, snapshot.members).map((entry) => [entry.member.id, entry.amount])
      );
      expect(totalsById.get(aliceMemberIdA)).toBe(50);
      expect(totalsById.get(bobMemberIdA)).toBe(50);

      const suggestions = settlementSuggestions(snapshot.transactions, snapshot.settlements, snapshot.members);
      expect(suggestions).toHaveLength(1);
      expect(suggestions[0].from.id).toBe(bobMemberIdA);
      expect(suggestions[0].to.id).toBe(aliceMemberIdA);
      expect(suggestions[0].amount).toBe(50);
    }
  });

  it("keeps spending and settlement totals unchanged after refresh with differently cased UUID payloads", () => {
    const firstLoad = decodeHouseholdSnapshot({
      memberRows: [
        makeMemberRow({ id: aliceMemberIdA, display_name: "Alice", auth_user_id: aliceAuthId, role: "owner" }),
        makeMemberRow({ id: bobMemberIdA, display_name: "Bob", email: "bob@example.com", auth_user_id: bobAuthId, role: "member" })
      ],
      transactionRows: [makeTransactionRow()],
      settlementRows: [makeSettlementRow({ amount: 20, amount_minor_units: 2000 })],
      userId: aliceAuthId,
      userEmail: "alice@example.com"
    });

    const refreshedLoad = decodeHouseholdSnapshot({
      memberRows: [
        makeMemberRow({
          id: aliceMemberIdA.toUpperCase(),
          budget_id: budgetA.toUpperCase(),
          display_name: "Alice",
          auth_user_id: mixUuidCase(aliceAuthId),
          role: "owner"
        }),
        makeMemberRow({
          id: mixUuidCase(bobMemberIdA),
          budget_id: mixUuidCase(budgetA),
          display_name: "Bob",
          email: "bob@example.com",
          auth_user_id: bobAuthId.toUpperCase(),
          role: "member"
        })
      ],
      transactionRows: [
        makeTransactionRow({
          id: txId.toUpperCase(),
          budget_id: budgetA.toUpperCase(),
          created_by_member_id: aliceAuthId.toUpperCase(),
          splits: [
            { id: splitAliceId.toUpperCase(), member_id: aliceAuthId.toUpperCase(), amount: 50 },
            { id: splitBobId.toUpperCase(), memberId: bobAuthId.toUpperCase(), amount: 50 }
          ],
          splits_minor_units: [
            { id: splitAliceId, member_id: aliceMemberIdA, amount_minor_units: 5000, currency_code: "USD" },
            { id: splitBobId, member_id: bobMemberIdA, amount_minor_units: 5000, currency_code: "USD" }
          ]
        })
      ],
      settlementRows: [
        makeSettlementRow({
          id: settlementId.toUpperCase(),
          budget_id: budgetA.toUpperCase(),
          from_member_id: bobAuthId.toUpperCase(),
          to_member_id: aliceAuthId.toUpperCase(),
          amount: 20,
          amount_minor_units: 2000
        })
      ],
      userId: aliceAuthId.toUpperCase(),
      userEmail: "alice@example.com"
    });

    const firstSpending = memberExpenseTotals(firstLoad.transactions, firstLoad.members).map((entry) => ({
      id: entry.member.id,
      amount: entry.amount
    }));
    const refreshedSpending = memberExpenseTotals(refreshedLoad.transactions, refreshedLoad.members).map((entry) => ({
      id: entry.member.id,
      amount: entry.amount
    }));

    expect(refreshedSpending).toEqual(firstSpending);
    expect(refreshedSpending).toEqual([
      { id: aliceMemberIdA, amount: 50 },
      { id: bobMemberIdA, amount: 50 }
    ]);

    const firstSuggestions = settlementSuggestions(firstLoad.transactions, firstLoad.settlements, firstLoad.members);
    const refreshedSuggestions = settlementSuggestions(refreshedLoad.transactions, refreshedLoad.settlements, refreshedLoad.members);

    expect(firstSuggestions).toHaveLength(1);
    expect(refreshedSuggestions).toHaveLength(1);
    expect(refreshedSuggestions[0].from.id).toBe(bobMemberIdA);
    expect(refreshedSuggestions[0].to.id).toBe(aliceMemberIdA);
    expect(refreshedSuggestions[0].amount).toBe(30);
    expect(refreshedSuggestions[0].amount).toBe(firstSuggestions[0].amount);
  });
});

describe("budget-scoped identity resolution, settlement endpoints, isolation, and compatibility", () => {
  it("normalizes membership roles, aliases, stale payer fallback, and settlement endpoints", () => {
    const members = [
      mapMember(
        makeMemberRow({
          id: aliceMemberIdA.toUpperCase(),
          budget_id: budgetA.toUpperCase(),
          auth_user_id: aliceAuthId.toUpperCase(),
          role: "member"
        })
      ),
      mapMember(
        makeMemberRow({
          id: aliceAuthId.toUpperCase(),
          budget_id: budgetA,
          auth_user_id: aliceAuthId,
          role: "member",
          joined_date: null
        })
      ),
      mapMember(
        makeMemberRow({
          id: bobMemberIdA.toUpperCase(),
          budget_id: budgetA.toUpperCase(),
          display_name: "Bob",
          email: "bob@example.com",
          auth_user_id: bobAuthId.toUpperCase(),
          role: "member"
        })
      )
    ];

    const withRoles = applyMembershipRoles(members, [
      { budget_id: mixUuidCase(budgetA), user_id: mixUuidCase(aliceAuthId), role: "owner", status: "active" }
    ]);
    const canonical = deduplicateMembersForBudget(withRoles);

    expect(canonical).toHaveLength(2);
    expect(canonical.find((member) => member.id === aliceMemberIdA)?.role).toBe("owner");

    const scope = memberIdentityScopesByBudget(withRoles, canonical, aliceAuthId.toUpperCase(), "alice@example.com").get(budgetA);
    expect(scope).toBeDefined();

    const remappedTx = remapTransactionMembers(
      {
        id: txId.toUpperCase(),
        budgetId: budgetA.toUpperCase(),
        userId: aliceAuthId.toUpperCase(),
        createdByUserId: aliceAuthId.toUpperCase(),
        title: "Groceries",
        amount: 100,
        type: "expense",
        category: "groceries",
        createdByMemberId: "99999999-9999-4999-8999-999999999999",
        date: "2026-07-15T12:00:00Z",
        createdAt: "2026-07-15T12:00:00Z",
        splits: [
          { id: splitAliceId.toUpperCase(), memberId: aliceAuthId.toUpperCase(), amount: 50 },
          { id: splitBobId.toUpperCase(), memberId: bobAuthId.toUpperCase(), amount: 50 }
        ]
      },
      scope!.aliases,
      scope!.validMemberIds
    );

    expect(remappedTx.createdByMemberId).toBe(aliceMemberIdA);
    expect(remappedTx.splits.map((split) => split.memberId)).toEqual([aliceMemberIdA, bobMemberIdA]);

    const remappedSettlement = remapSettlementMembers(
      {
        id: settlementId.toUpperCase(),
        budgetId: budgetA.toUpperCase(),
        userId: bobAuthId.toUpperCase(),
        fromMemberId: bobAuthId.toUpperCase(),
        toMemberId: aliceAuthId.toUpperCase(),
        amount: 50,
        date: "2026-07-16T12:00:00Z"
      },
      scope!.aliases
    );

    expect(remappedSettlement.fromMemberId).toBe(bobMemberIdA);
    expect(remappedSettlement.toMemberId).toBe(aliceMemberIdA);

    const normalizedWithEmptyAliases = remapSettlementMembers(
      {
        id: settlementId.toUpperCase(),
        budgetId: budgetA.toUpperCase(),
        userId: bobAuthId.toUpperCase(),
        fromMemberId: bobMemberIdA.toUpperCase(),
        toMemberId: aliceMemberIdA.toUpperCase(),
        amount: 50,
        date: "2026-07-16T12:00:00Z"
      },
      new Map()
    );
    expect(normalizedWithEmptyAliases.fromMemberId).toBe(bobMemberIdA);
    expect(normalizedWithEmptyAliases.toMemberId).toBe(aliceMemberIdA);
  });

  it("isolates member identities and aliases across budgets", () => {
    const snapshot = decodeHouseholdSnapshot({
      memberRows: [
        makeMemberRow({ id: aliceMemberIdA.toUpperCase(), budget_id: budgetA.toUpperCase(), auth_user_id: aliceAuthId.toUpperCase(), role: "owner" }),
        makeMemberRow({ id: bobMemberIdA.toUpperCase(), budget_id: budgetA.toUpperCase(), display_name: "Bob", email: "bob@example.com", auth_user_id: bobAuthId.toUpperCase(), role: "member" }),
        makeMemberRow({ id: aliceMemberIdB.toUpperCase(), budget_id: budgetB.toUpperCase(), auth_user_id: mixUuidCase(aliceAuthId), role: "owner" }),
        makeMemberRow({ id: bobMemberIdB.toUpperCase(), budget_id: budgetB.toUpperCase(), display_name: "Bob", email: "bob@example.com", auth_user_id: mixUuidCase(bobAuthId), role: "member" })
      ],
      transactionRows: [
        makeTransactionRow({
          id: "cccccccc-cccc-4ccc-8ccc-ccccccccccc2",
          budget_id: budgetB.toUpperCase(),
          created_by_member_id: aliceAuthId.toUpperCase(),
          splits: [
            { id: splitAliceId.toUpperCase(), member_id: aliceAuthId.toUpperCase(), amount: 50 },
            { id: splitBobId.toUpperCase(), member_id: bobAuthId.toUpperCase(), amount: 50 }
          ],
          splits_minor_units: null
        })
      ],
      settlementRows: [
        makeSettlementRow({
          id: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee2",
          budget_id: budgetB.toUpperCase(),
          from_member_id: bobAuthId.toUpperCase(),
          to_member_id: aliceAuthId.toUpperCase(),
          amount: 15,
          amount_minor_units: 1500
        })
      ],
      userId: aliceAuthId.toUpperCase(),
      userEmail: "alice@example.com"
    });

    expect(snapshot.members).toHaveLength(4);
    expect(snapshot.scopes.size).toBe(2);
    expect(snapshot.transactions[0].budgetId).toBe(budgetB);
    expect(snapshot.transactions[0].createdByMemberId).toBe(aliceMemberIdB);
    expect(snapshot.transactions[0].splits.map((split) => split.memberId)).toEqual([aliceMemberIdB, bobMemberIdB]);
    expect(snapshot.settlements[0].fromMemberId).toBe(bobMemberIdB);
    expect(snapshot.settlements[0].toMemberId).toBe(aliceMemberIdB);
  });

  it("preserves non-UUID local identifiers verbatim across decoding and identity remapping", () => {
    const localBudgetId = "Local-Budget-Main";
    const localAliceAuth = "Local-User-Alice";
    const localAliceMember = "Local-Member-Alice";
    const localBobMember = "Local-Member-Bob";
    const localTxId = "Local-Tx-01";
    const localSplitA = "Local-Split-Alice";
    const localSplitB = "Local-Split-Bob";
    const localSettlementId = "Local-Settlement-01";

    const members: BudgetMember[] = [
      mapMember(
        makeMemberRow({
          id: localAliceMember,
          user_id: localAliceAuth,
          budget_id: localBudgetId,
          auth_user_id: localAliceAuth
        })
      ),
      mapMember(
        makeMemberRow({
          id: localBobMember,
          user_id: localAliceAuth,
          budget_id: localBudgetId,
          display_name: "Bob",
          email: "bob@example.com",
          auth_user_id: null,
          role: "member"
        })
      )
    ];

    const canonical = deduplicateMembersForBudget(members);
    const scope = memberIdentityScopesByBudget(members, canonical, localAliceAuth, "alice@example.com").get(localBudgetId);
    expect(scope).toBeDefined();

    const mappedTx: BudgetTransaction = remapTransactionMembers(
      mapTransaction(
        makeTransactionRow({
          id: localTxId,
          budget_id: localBudgetId,
          user_id: localAliceAuth,
          created_by_user_id: localAliceAuth,
          created_by_member_id: localAliceAuth,
          splits: [
            { id: localSplitA, member_id: localAliceMember, amount: 50 },
            { id: localSplitB, memberId: localBobMember, amount: 50 }
          ],
          splits_minor_units: [
            { id: localSplitA, member_id: localAliceMember, amount_minor_units: 5000, currency_code: "USD" },
            { id: localSplitB, member_id: localBobMember, amount_minor_units: 5000, currency_code: "USD" }
          ]
        })
      ),
      scope!.aliases,
      scope!.validMemberIds
    );

    const mappedSettlement: Settlement = remapSettlementMembers(
      mapSettlement(
        makeSettlementRow({
          id: localSettlementId,
          budget_id: localBudgetId,
          user_id: localAliceAuth,
          created_by_user_id: localAliceAuth,
          from_member_id: localBobMember,
          to_member_id: localAliceAuth
        })
      ),
      scope!.aliases
    );

    expect(mappedTx.id).toBe(localTxId);
    expect(mappedTx.budgetId).toBe(localBudgetId);
    expect(mappedTx.createdByMemberId).toBe(localAliceMember);
    expect(mappedTx.splits.map((split) => [split.id, split.memberId])).toEqual([
      [localSplitA, localAliceMember],
      [localSplitB, localBobMember]
    ]);
    expect(mappedSettlement.id).toBe(localSettlementId);
    expect(mappedSettlement.fromMemberId).toBe(localBobMember);
    expect(mappedSettlement.toMemberId).toBe(localAliceMember);
    expect(selectCloudBudgetId(localAliceAuth, [localAliceAuth, localBudgetId])).toBe(localBudgetId);
  });

  it("preserves Gate C outbox construction, pending lookup, and cloud budget selection behavior", async () => {
    vi.stubGlobal("window", { localStorage: new MemoryStorage() });

    expect(selectCloudBudgetId(aliceAuthId.toUpperCase(), [aliceAuthId, budgetA, budgetB], budgetB.toUpperCase(), budgetA)).toBe(budgetB);
    expect(selectCloudBudgetId(aliceAuthId, [aliceAuthId, budgetA], aliceAuthId, budgetA.toUpperCase())).toBe(budgetA);
    expect(selectCloudBudgetId(aliceAuthId, [aliceAuthId, budgetA])).toBe(budgetA);
    expect(selectCloudBudgetId(aliceAuthId, [aliceAuthId])).toBe(aliceAuthId);

    const txMutation = buildTransactionGateCMutation(
      {
        id: txId,
        budgetId: budgetA,
        userId: aliceAuthId,
        title: "Dinner",
        amount: 100,
        amountMinorUnits: 10000,
        currencyCode: "USD",
        type: "expense",
        category: "restaurant",
        createdByMemberId: aliceMemberIdA,
        date: "2026-07-15T12:00:00Z",
        createdAt: "2026-07-15T12:00:00Z",
        splits: [
          { id: splitAliceId, memberId: aliceMemberIdA, amount: 50, amountMinorUnits: 5000, currencyCode: "USD" },
          { id: splitBobId, memberId: bobMemberIdA, amount: 50, amountMinorUnits: 5000, currencyCode: "USD" }
        ]
      },
      aliceAuthId,
      "ffffffff-ffff-4fff-8fff-fffffffffff1"
    );
    const settlementMutation = buildSettlementGateCMutation(
      {
        id: settlementId,
        budgetId: budgetA,
        userId: bobAuthId,
        fromMemberId: bobMemberIdA,
        toMemberId: aliceMemberIdA,
        amount: 50,
        amountMinorUnits: 5000,
        currencyCode: "USD",
        date: "2026-07-16T12:00:00Z",
        rowVersion: 2
      },
      bobAuthId,
      "ffffffff-ffff-4fff-8fff-fffffffffff2"
    );

    expect(txMutation.rpcName).toBe("mutate_budget_transaction");
    expect(txMutation.parameters.p_operation).toBe("insert");
    expect(settlementMutation.rpcName).toBe("mutate_budget_settlement");
    expect(settlementMutation.parameters.p_operation).toBe("update");
    expect(await pendingGateCFinancialMutations(aliceAuthId)).toEqual([]);
  });
});
