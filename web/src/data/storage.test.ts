import { afterEach, describe, expect, it, vi } from "vitest";
import { createSeedState } from "./seedData";
import {
  appStatesEqual,
  cloudSelectedBudgetStorageKey,
  cloudStateStorageKey,
  commitLocalImport,
  exportState,
  importState,
  loadCloudState,
  loadState,
  localImportRollbackStorageKey,
  localStateStorageKey,
  saveState
} from "./storage";
import type { AppState } from "../domain/types";

class MemoryStorage implements Storage {
  private readonly store = new Map<string, string>();
  public setCalls: Array<{ key: string; value: string }> = [];
  public removeCalls: string[] = [];
  private readonly onSetItem?: (key: string, value: string, store: Map<string, string>) => void;

  constructor(options?: {
    onSetItem?: (key: string, value: string, store: Map<string, string>) => void;
  }) {
    this.onSetItem = options?.onSetItem;
  }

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
    this.removeCalls.push(key);
    this.store.delete(key);
  }

  setItem(key: string, value: string): void {
    this.setCalls.push({ key, value });
    this.onSetItem?.(key, value, this.store);
    this.store.set(key, value);
  }
}

function installMemoryStorage(options?: {
  onSetItem?: (key: string, value: string, store: Map<string, string>) => void;
}) {
  const storage = new MemoryStorage(options);
  vi.stubGlobal("window", { localStorage: storage });
  return storage;
}

function cloneState<T>(value: T): T {
  return JSON.parse(JSON.stringify(value)) as T;
}

function makeRichMultiBudgetState(): AppState {
  const budgetLocal = "local-home-budget";
  const budgetShared = "20000000-0000-4000-8000-000000000201";
  const userAlice = "local-user-alice";

  return {
    budgets: [
      {
        id: budgetLocal,
        ownerUserId: userAlice,
        name: "Local Home",
        createdAt: "2026-07-01T12:00:00Z",
        updatedAt: "2026-07-20T12:00:00Z"
      },
      {
        id: budgetShared,
        ownerUserId: userAlice,
        name: "Tokyo Trip",
        createdAt: "2026-07-02T12:00:00Z",
        updatedAt: "2026-07-21T12:00:00Z"
      }
    ],
    currentBudgetId: budgetLocal,
    currentUserId: userAlice,
    members: [
      {
        id: "member-alice",
        budgetId: budgetLocal,
        displayName: "Alice",
        email: "alice@example.com",
        initials: "AL",
        color: "#3B8FE2",
        authUserId: userAlice,
        role: "owner",
        inviteStatus: "active",
        joinedDate: "2026-07-01T12:00:00Z",
        createdDate: "2026-07-01T12:00:00Z"
      },
      {
        id: "member-bob",
        budgetId: budgetLocal,
        displayName: "Bob",
        initials: "BO",
        color: "#E2572E",
        role: "member",
        inviteStatus: "invited",
        createdDate: "2026-07-01T12:00:00Z"
      },
      {
        id: "20000000-0000-4000-8000-000000000301",
        budgetId: budgetShared,
        displayName: "Alice",
        email: "alice@example.com",
        initials: "AL",
        color: "#3B8FE2",
        authUserId: userAlice,
        role: "owner",
        inviteStatus: "active",
        joinedDate: "2026-07-02T12:00:00Z",
        createdDate: "2026-07-02T12:00:00Z"
      },
      {
        id: "20000000-0000-4000-8000-000000000302",
        budgetId: budgetShared,
        displayName: "Carol",
        email: "carol@example.com",
        initials: "CA",
        color: "#1FA37D",
        role: "member",
        inviteStatus: "active",
        joinedDate: "2026-07-03T12:00:00Z",
        createdDate: "2026-07-03T12:00:00Z"
      }
    ],
    transactions: [
      {
        id: "tx-local-1",
        budgetId: budgetLocal,
        userId: userAlice,
        createdByUserId: userAlice,
        title: "Coffee beans",
        amount: 12.34,
        amountMinorUnits: 1234,
        currencyCode: "USD",
        type: "expense",
        category: "groceries",
        paymentMethod: "card",
        createdByMemberId: "member-alice",
        date: "2026-07-10T12:00:00Z",
        createdAt: "2026-07-10T12:00:00Z",
        recurrenceRule: "monthly|until=2026-12-31",
        splits: [
          { id: "split-1", memberId: "member-alice", amount: 6.17, amountMinorUnits: 617, currencyCode: "USD" },
          { id: "split-2", memberId: "member-bob", amount: 6.17, amountMinorUnits: 617, currencyCode: "USD" }
        ]
      },
      {
        id: "tx-local-2",
        budgetId: budgetLocal,
        userId: userAlice,
        title: "Salary",
        amount: 2500,
        type: "income",
        category: "work",
        createdByMemberId: "member-alice",
        date: "2026-07-05T12:00:00Z",
        createdAt: "2026-07-05T12:00:00Z",
        splits: []
      },
      {
        id: "20000000-0000-4000-8000-000000000401",
        budgetId: budgetShared,
        userId: userAlice,
        title: "Ramen",
        amount: 1800,
        amountMinorUnits: 1800,
        currencyCode: "JPY",
        type: "expense",
        category: "restaurant",
        paymentMethod: "cash",
        createdByMemberId: "20000000-0000-4000-8000-000000000301",
        date: "2026-07-12T12:00:00Z",
        createdAt: "2026-07-12T12:00:00Z",
        rowVersion: 3,
        splits: [
          { id: "20000000-0000-4000-8000-000000000501", memberId: "20000000-0000-4000-8000-000000000301", amount: 900, amountMinorUnits: 900 },
          { id: "20000000-0000-4000-8000-000000000502", memberId: "20000000-0000-4000-8000-000000000302", amount: 900, amountMinorUnits: 900 }
        ]
      }
    ],
    settlements: [
      {
        id: "settlement-local-1",
        budgetId: budgetLocal,
        userId: userAlice,
        fromMemberId: "member-bob",
        toMemberId: "member-alice",
        amount: 6.17,
        amountMinorUnits: 617,
        currencyCode: "USD",
        date: "2026-07-11T12:00:00Z"
      },
      {
        id: "20000000-0000-4000-8000-000000000601",
        budgetId: budgetShared,
        userId: userAlice,
        fromMemberId: "20000000-0000-4000-8000-000000000302",
        toMemberId: "20000000-0000-4000-8000-000000000301",
        amount: 900,
        amountMinorUnits: 900,
        currencyCode: "JPY",
        date: "2026-07-13T12:00:00Z",
        rowVersion: 1
      }
    ],
    settingsByBudgetId: {
      [budgetLocal]: {
        budgetId: budgetLocal,
        currencyCode: "USD",
        appearance: "dark",
        categoryBudgets: {
          groceries: 400,
          "__monthBudget__:2026-07:groceries": 450,
          __hiddenCategory__rent: 1,
          other: 0
        },
        categoryEmojis: { groceries: "🥦" }
      },
      [budgetShared]: {
        budgetId: budgetShared,
        currencyCode: "JPY",
        appearance: "light",
        categoryBudgets: { restaurant: 15000 },
        categoryEmojis: {}
      }
    }
  };
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("importState strict validation and round-trip compatibility", () => {
  it("rejects an empty backup with a missing current budget without modifying storage", () => {
    const storage = installMemoryStorage();
    const initial = createSeedState();
    saveState(initial, localStateStorageKey);
    storage.setCalls = [];
    storage.removeCalls = [];

    const invalidReviewPlanPayload = JSON.stringify({
      budgets: [],
      currentBudgetId: "missing-budget",
      currentUserId: "test-user",
      members: [],
      transactions: [],
      settlements: [],
      settingsByBudgetId: {}
    });

    expect(importState(invalidReviewPlanPayload)).toBeNull();
    expect(storage.setCalls).toEqual([]);
    expect(storage.removeCalls).toEqual([]);
    expect(appStatesEqual(loadState(), initial)).toBe(true);
  });

  it("round-trips valid seed, legacy local, and exact-money multi-budget exports with reconciled counts", () => {
    const seed = createSeedState();
    const importedSeed = importState(exportState(seed));

    expect(importedSeed).not.toBeNull();
    expect(importedSeed!.budgets).toHaveLength(seed.budgets.length);
    expect(importedSeed!.members).toHaveLength(seed.members.length);
    expect(importedSeed!.transactions).toHaveLength(seed.transactions.length);
    expect(importedSeed!.settlements).toHaveLength(seed.settlements.length);
    expect(appStatesEqual(importedSeed!, seed)).toBe(true);

    const rich = makeRichMultiBudgetState();
    const importedRich = importState(exportState(rich));

    expect(importedRich).not.toBeNull();
    expect(importedRich!.budgets).toHaveLength(2);
    expect(importedRich!.members).toHaveLength(4);
    expect(importedRich!.transactions).toHaveLength(3);
    expect(importedRich!.settlements).toHaveLength(2);
    expect(Object.keys(importedRich!.settingsByBudgetId)).toHaveLength(2);
    expect(appStatesEqual(importedRich!, rich)).toBe(true);
  });

  it("rejects malformed JSON and invalid nested fields, amounts, exact units, dates, enums, and settings", () => {
    expect(importState("{not-json")).toBeNull();
    expect(importState("null")).toBeNull();
    expect(importState("[]")).toBeNull();

    const base = makeRichMultiBudgetState();
    const mutateAndImport = (mutate: (draft: AppState) => void) => {
      const draft = cloneState(base);
      mutate(draft);
      return importState(JSON.stringify(draft));
    };

    expect(mutateAndImport((draft) => {
      draft.transactions[0].amount = 0;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].amount = -12.34;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].amountMinorUnits = 9999;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      delete draft.transactions[0].currencyCode;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].splits[0].amountMinorUnits = 617.5;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].splits[0].currencyCode = "EUR";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].splits[0].amount = 5;
      draft.transactions[0].splits[0].amountMinorUnits = 500;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[1].splits = [
        { id: "income-split", memberId: "member-alice", amount: 2500 }
      ];
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].date = "2026-02-30T12:00:00Z";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].createdAt = "not-a-date";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].recurrenceRule = "weekly";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].recurrenceRule = "monthly|until=2026-02-30";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].rowVersion = -1;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      (draft.transactions[0] as unknown as { type: string }).type = "transfer";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      (draft.transactions[0] as unknown as { paymentMethod: string }).paymentMethod = "crypto";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      (draft.members[0] as unknown as { role: string }).role = "admin";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      (draft.members[0] as unknown as { inviteStatus: string }).inviteStatus = "revoked";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.members[0].joinedDate = "2026-13-01T12:00:00Z";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settlements[0].toMemberId = draft.settlements[0].fromMemberId;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settlements[0].amountMinorUnits = 999;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settingsByBudgetId[draft.budgets[0].id].currencyCode = "ZZZ";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      (draft.settingsByBudgetId[draft.budgets[0].id] as unknown as { appearance: string }).appearance = "neon";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settingsByBudgetId[draft.budgets[0].id].categoryBudgets.groceries = -50;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settingsByBudgetId[draft.budgets[0].id].categoryEmojis.groceries = "   ";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settingsByBudgetId[draft.budgets[0].id].budgetId = draft.budgets[1].id;
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      delete draft.settingsByBudgetId[draft.budgets[1].id];
    })).toBeNull();
  });

  it("rejects dangling and cross-budget references", () => {
    const base = makeRichMultiBudgetState();
    const mutateAndImport = (mutate: (draft: AppState) => void) => {
      const draft = cloneState(base);
      mutate(draft);
      return importState(JSON.stringify(draft));
    };

    expect(mutateAndImport((draft) => {
      draft.currentBudgetId = "missing-budget";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settingsByBudgetId["orphan-budget"] = {
        budgetId: "orphan-budget",
        currencyCode: "USD",
        appearance: "system",
        categoryBudgets: {},
        categoryEmojis: {}
      };
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.members[0].budgetId = "missing-budget";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].budgetId = "missing-budget";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.transactions[0].createdByMemberId = "missing-member";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      // Cross-budget payer reference (member belongs to budgetShared, not budgetLocal)
      draft.transactions[0].createdByMemberId = "20000000-0000-4000-8000-000000000301";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      // Cross-budget split member reference
      draft.transactions[0].splits[1].memberId = "20000000-0000-4000-8000-000000000302";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      draft.settlements[0].fromMemberId = "missing-member";
    })).toBeNull();
    expect(mutateAndImport((draft) => {
      // Cross-budget settlement endpoint reference
      draft.settlements[0].toMemberId = "20000000-0000-4000-8000-000000000301";
    })).toBeNull();
  });

  it("rejects duplicate identities without silently dropping records", () => {
    const base = makeRichMultiBudgetState();
    const mutateAndImport = (mutate: (draft: AppState) => void) => {
      const draft = cloneState(base);
      mutate(draft);
      return importState(JSON.stringify(draft));
    };

    // Duplicate budget ID (UUID casing duplicate)
    expect(mutateAndImport((draft) => {
      const duplicateBudget = cloneState(draft.budgets[1]);
      duplicateBudget.id = duplicateBudget.id.toUpperCase();
      draft.budgets.push(duplicateBudget);
      draft.settingsByBudgetId[duplicateBudget.id] = {
        ...cloneState(draft.settingsByBudgetId[draft.budgets[1].id]),
        budgetId: duplicateBudget.id
      };
    })).toBeNull();

    // Duplicate member ID in same budget (UUID casing duplicate)
    expect(mutateAndImport((draft) => {
      draft.members.push({
        ...cloneState(draft.members[2]),
        id: draft.members[2].id.toUpperCase(),
        email: "other@example.com",
        authUserId: "other-auth"
      });
    })).toBeNull();

    // Duplicate authUserId in same budget
    expect(mutateAndImport((draft) => {
      draft.members.push({
        ...cloneState(draft.members[1]),
        id: "member-dup-auth",
        authUserId: draft.members[0].authUserId,
        email: "unique@example.com"
      });
    })).toBeNull();

    // Duplicate email (case-insensitive) in same budget
    expect(mutateAndImport((draft) => {
      draft.members.push({
        ...cloneState(draft.members[1]),
        id: "member-dup-email",
        email: "ALICE@EXAMPLE.COM"
      });
    })).toBeNull();

    // Member authUserId colliding with another member's id in same budget
    expect(mutateAndImport((draft) => {
      draft.members.push({
        ...cloneState(draft.members[1]),
        id: "member-shadow",
        authUserId: "member-bob"
      });
    })).toBeNull();

    // Duplicate transaction ID must be rejected instead of silently dropped by uniqueTransactions
    expect(mutateAndImport((draft) => {
      draft.transactions.push(cloneState(draft.transactions[0]));
    })).toBeNull();

    // Duplicate transaction UUID differing only in case
    expect(mutateAndImport((draft) => {
      const duplicateTx = cloneState(draft.transactions[2]);
      duplicateTx.id = duplicateTx.id.toUpperCase();
      draft.transactions.push(duplicateTx);
    })).toBeNull();

    // Duplicate split ID in a transaction
    expect(mutateAndImport((draft) => {
      draft.transactions[0].splits[1].id = draft.transactions[0].splits[0].id;
    })).toBeNull();

    // Duplicate split memberId in a transaction
    expect(mutateAndImport((draft) => {
      draft.transactions[0].splits[1].memberId = draft.transactions[0].splits[0].memberId;
    })).toBeNull();

    // Duplicate settlement ID
    expect(mutateAndImport((draft) => {
      draft.settlements.push(cloneState(draft.settlements[0]));
    })).toBeNull();
  });
});

describe("preview, cancellation, commitLocalImport, rollback retention, and failure handling", () => {
  it("performs no storage writes during preview or cancellation", () => {
    const storage = installMemoryStorage();
    const existing = createSeedState();
    existing.transactions.push({
      id: "00000000-0000-4000-8000-000000000399",
      budgetId: existing.currentBudgetId,
      userId: existing.currentUserId,
      title: "Local Coffee",
      amount: 12.34,
      amountMinorUnits: 1234,
      currencyCode: "USD",
      type: "expense",
      category: "food",
      paymentMethod: "card",
      createdByMemberId: existing.members[0].id,
      date: "2026-07-15T12:00:00Z",
      createdAt: "2026-07-15T12:00:00Z",
      splits: []
    });
    saveState(existing, localStateStorageKey);
    const savedSnapshotBeforePreview = storage.getItem(localStateStorageKey);
    storage.setCalls = [];
    storage.removeCalls = [];

    // Preview a valid replacement backup, then cancel (do not call commitLocalImport)
    const replacement = makeRichMultiBudgetState();
    const preview = importState(exportState(replacement));
    expect(preview).not.toBeNull();
    expect(preview!.budgets).toHaveLength(2);
    expect(preview!.transactions).toHaveLength(3);

    expect(storage.setCalls).toEqual([]);
    expect(storage.removeCalls).toEqual([]);
    expect(storage.getItem(localStateStorageKey)).toBe(savedSnapshotBeforePreview);
    expect(storage.getItem(localImportRollbackStorageKey)).toBeNull();

    // Reloading local storage still returns the original 6-entry ledger intact
    const reloaded = loadState();
    expect(reloaded.transactions).toHaveLength(6);
    expect(appStatesEqual(reloaded, existing)).toBe(true);
  });

  it("commits a validated local import, retains rollback across reload, avoids duplication on rerun, and leaves cloud storage untouched", () => {
    const storage = installMemoryStorage();
    const existing = createSeedState();
    existing.transactions.push({
      id: "00000000-0000-4000-8000-000000000399",
      budgetId: existing.currentBudgetId,
      userId: existing.currentUserId,
      title: "Saved $12.34 entry",
      amount: 12.34,
      amountMinorUnits: 1234,
      currencyCode: "USD",
      type: "expense",
      category: "food",
      paymentMethod: "card",
      createdByMemberId: existing.members[0].id,
      date: "2026-07-15T12:00:00Z",
      createdAt: "2026-07-15T12:00:00Z",
      splits: []
    });
    saveState(existing, localStateStorageKey);
    const previousPersistedRaw = storage.getItem(localStateStorageKey);

    const cloudUserId = "99999999-9999-4999-8999-999999999999";
    const cloudKey = cloudStateStorageKey(cloudUserId);
    const cloudSelectionKey = cloudSelectedBudgetStorageKey(cloudUserId);
    const cloudRaw = JSON.stringify({
      budgets: [
        {
          id: cloudUserId,
          ownerUserId: cloudUserId,
          name: "Cloud Budget",
          createdAt: "2026-07-01T12:00:00Z",
          updatedAt: "2026-07-01T12:00:00Z"
        }
      ],
      currentBudgetId: cloudUserId,
      currentUserId: cloudUserId,
      members: [],
      transactions: [],
      settlements: [],
      settingsByBudgetId: {
        [cloudUserId]: {
          budgetId: cloudUserId,
          currencyCode: "USD",
          appearance: "system",
          categoryBudgets: {},
          categoryEmojis: {}
        }
      }
    });
    storage.setItem(cloudKey, cloudRaw);
    storage.setItem(cloudSelectionKey, cloudUserId);

    const replacement = makeRichMultiBudgetState();
    const validated = importState(exportState(replacement));
    expect(validated).not.toBeNull();

    commitLocalImport(validated!);

    // Simulate reload
    const reloaded = loadState();
    expect(appStatesEqual(reloaded, replacement)).toBe(true);
    expect(reloaded.budgets).toHaveLength(2);
    expect(reloaded.transactions).toHaveLength(3);

    // Rollback copy retains the exact previous persisted local ledger after reload
    const rollbackRaw = storage.getItem(localImportRollbackStorageKey);
    expect(rollbackRaw).toBe(previousPersistedRaw);
    const restoredRollback = importState(rollbackRaw!);
    expect(restoredRollback).not.toBeNull();
    expect(restoredRollback!.transactions).toHaveLength(6);
    expect(appStatesEqual(restoredRollback!, existing)).toBe(true);

    // Cloud storage is never affected
    expect(storage.getItem(cloudKey)).toBe(cloudRaw);
    expect(storage.getItem(cloudSelectionKey)).toBe(cloudUserId);

    // Re-running commitLocalImport with the same replacement state does not duplicate records
    commitLocalImport(validated!);
    const reloadedAfterRerun = loadState();
    expect(reloadedAfterRerun.budgets).toHaveLength(2);
    expect(reloadedAfterRerun.transactions).toHaveLength(3);
    expect(reloadedAfterRerun.settlements).toHaveLength(2);
  });

  it("revalidates before writing in commitLocalImport and rejects non-finite or invalid state without modifying storage", () => {
    const storage = installMemoryStorage();
    const existing = createSeedState();
    saveState(existing, localStateStorageKey);
    const before = storage.getItem(localStateStorageKey);
    storage.setCalls = [];

    const invalidEmpty: AppState = {
      budgets: [],
      currentBudgetId: "missing-budget",
      currentUserId: "test-user",
      members: [],
      transactions: [],
      settlements: [],
      settingsByBudgetId: {}
    };
    const invalidNaN = cloneState(makeRichMultiBudgetState());
    invalidNaN.transactions[0].amount = Number.NaN;

    const duplicateTransactions = cloneState(makeRichMultiBudgetState());
    duplicateTransactions.transactions.push(cloneState(duplicateTransactions.transactions[0]));

    expect(() => commitLocalImport(invalidEmpty)).toThrow();
    expect(() => commitLocalImport(invalidNaN)).toThrow();
    expect(() => commitLocalImport(duplicateTransactions)).toThrow();

    expect(storage.setCalls).toEqual([]);
    expect(storage.getItem(localStateStorageKey)).toBe(before);
    expect(storage.getItem(localImportRollbackStorageKey)).toBeNull();
  });

  it("aborts safely and preserves the previous ledger when backup write fails", () => {
    let failBackup = false;
    const storage = installMemoryStorage({
      onSetItem: (key) => {
        if (failBackup && key === localImportRollbackStorageKey) {
          throw new Error("QuotaExceededError: rollback backup failed");
        }
      }
    });

    const existing = createSeedState();
    saveState(existing, localStateStorageKey);
    const before = storage.getItem(localStateStorageKey);

    failBackup = true;
    const replacement = makeRichMultiBudgetState();
    expect(() => commitLocalImport(replacement)).toThrow("rollback backup failed");

    expect(storage.getItem(localStateStorageKey)).toBe(before);
    expect(storage.getItem(localImportRollbackStorageKey)).toBeNull();
    expect(appStatesEqual(loadState(), existing)).toBe(true);
  });

  it("aborts safely and preserves the previous ledger when replacement write fails (atomic or partial)", () => {
    // Atomic failure on replacement write
    let failReplace = false;
    const atomicStorage = installMemoryStorage({
      onSetItem: (key) => {
        if (failReplace && key === localStateStorageKey) {
          throw new Error("QuotaExceededError: replacement write failed");
        }
      }
    });

    const existing = createSeedState();
    saveState(existing, localStateStorageKey);
    const before = atomicStorage.getItem(localStateStorageKey);

    failReplace = true;
    const replacement = makeRichMultiBudgetState();
    expect(() => commitLocalImport(replacement)).toThrow("replacement write failed");

    expect(atomicStorage.getItem(localStateStorageKey)).toBe(before);
    expect(atomicStorage.getItem(localImportRollbackStorageKey)).toBeNull();
    expect(appStatesEqual(loadState(), existing)).toBe(true);

    // Partial failure where replacement mutates localStateStorageKey before throwing
    let failOnceAfterPartialWrite = false;
    const partialStorage = installMemoryStorage({
      onSetItem: (key, _value, store) => {
        if (failOnceAfterPartialWrite && key === localStateStorageKey) {
          failOnceAfterPartialWrite = false;
          store.set(key, "{\"corrupted\":true}");
          throw new Error("Injected partial write error");
        }
      }
    });

    saveState(existing, localStateStorageKey);
    const beforePartial = partialStorage.getItem(localStateStorageKey);

    failOnceAfterPartialWrite = true;
    expect(() => commitLocalImport(replacement)).toThrow("Injected partial write error");

    expect(partialStorage.getItem(localStateStorageKey)).toBe(beforePartial);
    expect(appStatesEqual(loadState(), existing)).toBe(true);
  });

  it("keeps normal cloud cache loading non-destructive for minimal cloud caches", () => {
    const storage = installMemoryStorage();
    const userId = "88888888-8888-4888-8888-888888888888";
    const minimalCloudCache: AppState = {
      budgets: [
        {
          id: userId,
          ownerUserId: userId,
          name: "My Budget",
          createdAt: "2026-07-01T12:00:00Z",
          updatedAt: "2026-07-01T12:00:00Z"
        }
      ],
      currentBudgetId: userId,
      currentUserId: userId,
      members: [],
      transactions: [],
      settlements: [],
      settingsByBudgetId: {
        [userId]: {
          budgetId: userId,
          currencyCode: "USD",
          appearance: "system",
          categoryBudgets: {},
          categoryEmojis: {}
        }
      }
    };
    storage.setItem(cloudStateStorageKey(userId), JSON.stringify(minimalCloudCache));

    const loaded = loadCloudState(userId);
    expect(loaded.currentUserId).toBe(userId);
    expect(loaded.currentBudgetId).toBe(userId);
    expect(loaded.budgets).toHaveLength(1);
    expect(loaded.members).toEqual([]);
  });
});
