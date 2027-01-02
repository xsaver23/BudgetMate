import { describe, expect, it, vi } from "vitest";
import {
  buildSettlementDeleteGateCMutation,
  buildSettlementGateCMutation,
  buildTransactionDeleteGateCMutation,
  buildTransactionGateCMutation,
  mapTransaction,
  memberIdentityScopesByBudget,
  remapTransactionMembers
} from "./cloudRepository";
import {
  GateCFinancialOutbox,
  GateCFinancialOutboxStorageError,
  listGateCConflicts,
  resolveGateCConflict,
  type GateCConflictResolution,
  type GateCMutationResult,
  type GateCOutboxLock,
  type GateCOutboxStorage,
  type QueuedGateCFinancialMutation
} from "./gateCFinancialOutbox";

const userA = "00000000-0000-0000-0000-000000000001";
const userB = "00000000-0000-0000-0000-000000000002";
const budgetId = "00000000-0000-0000-0000-000000000003";
const recordId = "00000000-0000-0000-0000-000000000004";
const memberId = "00000000-0000-0000-0000-000000000005";

class MemoryStorage implements GateCOutboxStorage {
  private readonly values = new Map<string, string>();
  failNextWrite = false;

  getItem(key: string) {
    return this.values.get(key) ?? null;
  }

  setItem(key: string, value: string) {
    if (this.failNextWrite) {
      this.failNextWrite = false;
      throw new Error("quota exceeded");
    }
    this.values.set(key, value);
  }
}

class SharedOriginStorage {
  private readonly values = new Map<string, string>();
  failNextWrite = false;

  getItem(key: string): string | null {
    return this.values.get(key) ?? null;
  }

  setItem(key: string, value: string): void {
    if (this.failNextWrite) {
      this.failNextWrite = false;
      throw new Error("quota exceeded");
    }
    this.values.set(key, value);
  }

  createTabStorage(options?: {
    onGetItem?: (key: string) => void;
    onSetItem?: (key: string, value: string) => void;
  }): TabStorageFacade {
    return new TabStorageFacade(this, options);
  }
}

class TabStorageFacade implements GateCOutboxStorage {
  failNextWrite = false;
  getCount = 0;
  setCount = 0;

  constructor(
    private readonly backing: SharedOriginStorage,
    private readonly options?: {
      onGetItem?: (key: string) => void;
      onSetItem?: (key: string, value: string) => void;
    }
  ) {}

  getItem(key: string): string | null {
    this.getCount += 1;
    this.options?.onGetItem?.(key);
    return this.backing.getItem(key);
  }

  setItem(key: string, value: string): void {
    this.setCount += 1;
    this.options?.onSetItem?.(key, value);
    if (this.failNextWrite) {
      this.failNextWrite = false;
      throw new Error("quota exceeded");
    }
    this.backing.setItem(key, value);
  }
}

type LockPauseGate = {
  entered: Promise<void>;
  release: () => void;
};

class ControlledLockBroker {
  private readonly held = new Set<string>();
  private readonly waiters = new Map<string, Array<() => void>>();
  private readonly activeCountByName = new Map<string, number>();
  private readonly maxConcurrencyByName = new Map<string, number>();
  private readonly acquireHooks = new Map<string, Array<() => Promise<void>>>();
  private readonly releaseHooks = new Map<string, Array<() => Promise<void>>>();
  readonly acquisitions: string[] = [];

  pauseNextAcquire(name: string): LockPauseGate {
    const entered = deferred<void>();
    const release = deferred<void>();
    const queue = this.acquireHooks.get(name) ?? [];
    queue.push(async () => {
      entered.resolve(undefined);
      await release.promise;
    });
    this.acquireHooks.set(name, queue);
    return {
      entered: entered.promise,
      release: () => release.resolve(undefined)
    };
  }

  pauseNextRelease(name: string): LockPauseGate {
    const entered = deferred<void>();
    const release = deferred<void>();
    const queue = this.releaseHooks.get(name) ?? [];
    queue.push(async () => {
      entered.resolve(undefined);
      await release.promise;
    });
    this.releaseHooks.set(name, queue);
    return {
      entered: entered.promise,
      release: () => release.resolve(undefined)
    };
  }

  activeHolders(name?: string): number {
    if (name !== undefined) {
      return this.activeCountByName.get(name) ?? 0;
    }
    let total = 0;
    for (const count of this.activeCountByName.values()) {
      total += count;
    }
    return total;
  }

  maxConcurrency(name: string): number {
    return this.maxConcurrencyByName.get(name) ?? 0;
  }

  async request<T>(name: string, callback: () => Promise<T> | T): Promise<T> {
    if (this.held.has(name)) {
      const wait = deferred<void>();
      const queue = this.waiters.get(name) ?? [];
      queue.push(() => wait.resolve(undefined));
      this.waiters.set(name, queue);
      await wait.promise;
    }

    this.held.add(name);
    this.acquisitions.push(name);
    const active = (this.activeCountByName.get(name) ?? 0) + 1;
    this.activeCountByName.set(name, active);
    this.maxConcurrencyByName.set(name, Math.max(this.maxConcurrencyByName.get(name) ?? 0, active));

    try {
      const acquireQueue = this.acquireHooks.get(name);
      const acquireHook = acquireQueue?.shift();
      if (acquireQueue && acquireQueue.length === 0) {
        this.acquireHooks.delete(name);
      }
      if (acquireHook) {
        await acquireHook();
      }
      const result = await callback();
      const releaseQueue = this.releaseHooks.get(name);
      const releaseHook = releaseQueue?.shift();
      if (releaseQueue && releaseQueue.length === 0) {
        this.releaseHooks.delete(name);
      }
      if (releaseHook) {
        await releaseHook();
      }
      return result;
    } finally {
      const nextActive = (this.activeCountByName.get(name) ?? 1) - 1;
      if (nextActive <= 0) {
        this.activeCountByName.delete(name);
      } else {
        this.activeCountByName.set(name, nextActive);
      }
      const nextWaiter = this.waiters.get(name)?.shift();
      if (this.waiters.get(name)?.length === 0) {
        this.waiters.delete(name);
      }
      if (nextWaiter) {
        nextWaiter();
      } else {
        this.held.delete(name);
      }
    }
  }

  createTabLock(): GateCOutboxLock {
    return {
      request: <T>(name: string, callback: () => Promise<T> | T) => this.request(name, callback)
    };
  }

  createWebLockManager() {
    return {
      request: <T>(
        name: string,
        optionsOrCallback: { mode?: "exclusive" | "shared" } | ((lock: { name: string; mode: string }) => Promise<T> | T),
        maybeCallback?: (lock: { name: string; mode: string }) => Promise<T> | T
      ): Promise<T> => {
        const callback = typeof optionsOrCallback === "function" ? optionsOrCallback : maybeCallback;
        const mode = typeof optionsOrCallback === "function" ? "exclusive" : optionsOrCallback.mode ?? "exclusive";
        if (!callback) {
          return Promise.reject(new TypeError("Missing Web Locks callback"));
        }
        return this.request(name, () => callback({ name, mode }));
      }
    };
  }
}

function createOutbox(
  storage: GateCOutboxStorage = new MemoryStorage(),
  broker: ControlledLockBroker = new ControlledLockBroker()
) {
  return new GateCFinancialOutbox(storage, broker.createTabLock());
}

async function flushMicrotasks(turns = 8) {
  for (let i = 0; i < turns; i += 1) {
    await Promise.resolve();
  }
}

function transaction(rowVersion?: number) {
  return {
    id: recordId,
    budgetId,
    userId: userA,
    title: "Lunch",
    amount: 12.5,
    amountMinorUnits: 1250,
    currencyCode: "USD",
    type: "expense" as const,
    category: "food",
    createdByMemberId: memberId,
    date: "2026-07-30T12:00:00Z",
    createdAt: "2026-07-30T12:00:00Z",
    splits: [],
    rowVersion
  };
}

function receipt(mutation: QueuedGateCFinancialMutation) {
  return {
    record_id: mutation.parameters.p_record_id,
    row_version: mutation.parameters.p_expected_row_version + 1,
    deleted: mutation.parameters.p_operation === "delete",
    replayed: false
  };
}

const userAKey = `budgetmate.gate-c-financial-outbox.v1:${userA}`;
const userALock = `budgetmate.gate-c-financial-outbox.v1:lock:${userA}`;
const userBLock = `budgetmate.gate-c-financial-outbox.v1:lock:${userB}`;
const otherBudgetId = "00000000-0000-0000-0000-000000000098";
const otherRecordId = "00000000-0000-0000-0000-000000000099";
const thirdRecordId = "00000000-0000-0000-0000-000000000100";
const versionConflict = { code: "PT409", message: "The transaction changed on another device." };

function changeId(sequence: number): ReturnType<typeof crypto.randomUUID> {
  return `aaaaaaaa-0000-0000-0000-${String(sequence).padStart(12, "0")}`;
}

function edit(sequence: number, rowVersion = 1) {
  const mutation = buildTransactionGateCMutation({ ...transaction(rowVersion), title: `Change ${sequence}` }, userA, changeId(sequence));
  return { ...mutation, queuedAt: "2026-07-30T12:00:00.000Z" };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((resolvePromise, rejectPromise) => {
    resolve = resolvePromise;
    reject = rejectPromise;
  });
  return { promise, resolve, reject };
}

describe("Gate C durable financial outbox", () => {
  it("builds the exact transaction RPC, operation, CAS value, UUID, and payload", () => {
    const insert = buildTransactionGateCMutation(transaction(), userA, "00000000-0000-0000-0000-000000000006");
    const update = buildTransactionGateCMutation(transaction(7), userA, "00000000-0000-0000-0000-000000000007");
    const deletion = buildTransactionDeleteGateCMutation(transaction(8), userA, "00000000-0000-0000-0000-000000000008");

    expect(insert.rpcName).toBe("mutate_budget_transaction");
    expect(insert.parameters).toMatchObject({
      p_budget_id: budgetId,
      p_record_id: recordId,
      p_expected_row_version: 0,
      p_client_mutation_id: "00000000-0000-0000-0000-000000000006",
      p_operation: "insert",
      p_payload: {
        title: "Lunch",
        created_by_member_id: memberId,
        amount: 12.5,
        amount_minor_units: 1250,
        currency_code: "USD"
      }
    });
    expect(update.parameters).toMatchObject({ p_expected_row_version: 7, p_operation: "update" });
    expect(deletion.parameters).toEqual({
      p_budget_id: budgetId,
      p_record_id: recordId,
      p_expected_row_version: 8,
      p_client_mutation_id: "00000000-0000-0000-0000-000000000008",
      p_operation: "delete",
      p_payload: {}
    });
  });

  it("dual-writes exact split units while preserving the legacy split payload", () => {
    const mutation = buildTransactionGateCMutation({
      ...transaction(),
      amount: 10.01,
      amountMinorUnits: 1001,
      splits: [
        { id: "00000000-0000-0000-0000-000000000013", memberId, amount: 3.34, amountMinorUnits: 334, currencyCode: "USD" },
        { id: "00000000-0000-0000-0000-000000000014", memberId: userB, amount: 6.67, amountMinorUnits: 667, currencyCode: "USD" }
      ]
    }, userA, "00000000-0000-0000-0000-000000000015");

    expect(mutation.parameters.p_payload).toMatchObject({
      splits: [
        { id: "00000000-0000-0000-0000-000000000013", member_id: memberId, amount: 3.34 },
        { id: "00000000-0000-0000-0000-000000000014", member_id: userB, amount: 6.67 }
      ],
      splits_minor_units: [
        { id: "00000000-0000-0000-0000-000000000013", member_id: memberId, amount_minor_units: 334, currency_code: "USD" },
        { id: "00000000-0000-0000-0000-000000000014", member_id: userB, amount_minor_units: 667, currency_code: "USD" }
      ]
    });
  });

  it("prefers exact transaction and split amounts when legacy values differ", () => {
    const mapped = mapTransaction({
      id: recordId,
      user_id: userA,
      budget_id: budgetId,
      title: "Lunch",
      amount: 99,
      amount_minor_units: 1001,
      currency_code: "USD",
      type: "expense",
      category: "food",
      payment_method: "card",
      created_by_member_id: memberId,
      date: "2026-07-30T12:00:00Z",
      created_at: "2026-07-30T12:00:00Z",
      recurrence_rule: null,
      splits: [{ id: recordId, member_id: memberId, amount: 88 }],
      splits_minor_units: [{ id: recordId, member_id: memberId, amount_minor_units: 1001, currency_code: "USD" }]
    });

    expect(mapped.amount).toBe(10.01);
    expect(mapped.splits[0].amount).toBe(10.01);
  });

  it("falls back to the row user member when a stale payer ID has no aliases", () => {
    const currentMemberId = "00000000-0000-0000-0000-000000000016";
    const mapped = remapTransactionMembers(
      {
        ...transaction(),
        userId: currentMemberId,
        createdByMemberId: "00000000-0000-0000-0000-000000000017"
      },
      new Map(),
      new Set([currentMemberId])
    );

    expect(mapped.createdByMemberId).toBe(currentMemberId);
  });

  it("resolves the same user to the member in the transaction budget", () => {
    const personalBudgetId = userA;
    const householdBudgetId = budgetId;
    const personalMemberId = "00000000-0000-0000-0000-000000000018";
    const householdMemberId = "00000000-0000-0000-0000-000000000019";
    const members = [
      {
        id: personalMemberId,
        budgetId: personalBudgetId,
        displayName: "Avery",
        initials: "AM",
        color: "#000000",
        authUserId: userA,
        role: "owner" as const,
        inviteStatus: "active" as const,
        createdDate: "2026-07-30T12:00:00Z"
      },
      {
        id: householdMemberId,
        budgetId: householdBudgetId,
        displayName: "Avery",
        initials: "AM",
        color: "#000000",
        authUserId: userA,
        role: "member" as const,
        inviteStatus: "active" as const,
        createdDate: "2026-07-30T12:00:00Z"
      }
    ];
    const householdScope = memberIdentityScopesByBudget(members, members, userA).get(householdBudgetId);
    const mapped = remapTransactionMembers(
      { ...transaction(), createdByMemberId: personalMemberId },
      householdScope?.aliases ?? new Map(),
      householdScope?.validMemberIds
    );

    expect(mapped.createdByMemberId).toBe(householdMemberId);
  });

  it("builds settlement RPC requests with the same CAS/delete contract", () => {
    const settlement = {
      id: recordId,
      budgetId,
      userId: userA,
      fromMemberId: memberId,
      toMemberId: userB,
      amount: 3.75,
      amountMinorUnits: 375,
      currencyCode: "CAD",
      date: "2026-07-30T12:00:00Z",
      rowVersion: 4
    };
    const update = buildSettlementGateCMutation(settlement, userA, "00000000-0000-0000-0000-000000000012");
    const deletion = buildSettlementDeleteGateCMutation(settlement, userA, "00000000-0000-0000-0000-000000000013");

    expect(update).toMatchObject({
      rpcName: "mutate_budget_settlement",
      parameters: {
        p_budget_id: budgetId,
        p_record_id: recordId,
        p_expected_row_version: 4,
        p_client_mutation_id: "00000000-0000-0000-0000-000000000012",
        p_operation: "update",
        p_payload: {
          from_member_id: memberId,
          to_member_id: userB,
          amount: 3.75,
          amount_minor_units: 375,
          currency_code: "CAD"
        }
      }
    });
    expect(deletion.parameters).toMatchObject({
      p_operation: "delete",
      p_expected_row_version: 4,
      p_payload: {}
    });
  });

  it("retains a failed request and rehydrates the identical RPC after reload", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const firstOutbox = createOutbox(storage, broker);
    const mutation = buildTransactionGateCMutation(transaction(), userA, "00000000-0000-0000-0000-000000000009");
    await firstOutbox.enqueue(mutation);

    await expect(firstOutbox.flush(userA, async () => {
      throw new Error("offline");
    })).rejects.toThrow("offline");
    expect(await firstOutbox.pending(userA)).toEqual([mutation]);

    const rehydratedOutbox = createOutbox(storage, broker);
    const delivered: QueuedGateCFinancialMutation[] = [];
    await rehydratedOutbox.flush(userA, async (request) => {
      delivered.push(request);
      return receipt(request);
    });

    expect(delivered).toEqual([mutation]);
    expect(delivered[0].parameters.p_client_mutation_id).toBe("00000000-0000-0000-0000-000000000009");
    expect(await rehydratedOutbox.pending(userA)).toEqual([]);
  });

  it("removes only a confirmed success and never crosses user scopes", async () => {
    const outbox = createOutbox();
    const a = buildTransactionGateCMutation(transaction(), userA, "00000000-0000-0000-0000-000000000010");
    const b = buildTransactionGateCMutation({ ...transaction(), userId: userB }, userB, "00000000-0000-0000-0000-000000000011");
    await outbox.enqueue(a);
    await outbox.enqueue(b);

    const delivered: string[] = [];
    await outbox.flush(userA, async (request) => {
      delivered.push(request.userId);
      return receipt(request);
    });

    expect(delivered).toEqual([userA]);
    expect(await outbox.pending(userA)).toEqual([]);
    expect(await outbox.pending(userB)).toEqual([b]);
  });
});

describe("Gate C conflict review and replay", () => {
  it("quarantines A across reload while other records, budgets, RPCs and users remain independent", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const a = edit(1);
    const successor = edit(2);
    const b = buildTransactionGateCMutation({ ...transaction(1), id: otherRecordId }, userA, changeId(3));
    const otherBudget = buildTransactionGateCMutation({ ...transaction(1), budgetId: otherBudgetId }, userA, changeId(4));
    const otherEntity: QueuedGateCFinancialMutation = { ...edit(5), rpcName: "mutate_budget_settlement" };
    const otherUser = buildTransactionGateCMutation(transaction(1), userB, changeId(6));
    for (const mutation of [a, successor, b, otherBudget, otherEntity, otherUser]) {
      await outbox.enqueue(mutation);
    }

    const delivered: QueuedGateCFinancialMutation[] = [];
    const results = await outbox.flush(userA, async (request) => {
      delivered.push(request);
      if (request.parameters.p_client_mutation_id === changeId(1)) throw versionConflict;
      return receipt(request);
    });

    expect(delivered).toEqual([a, b, otherBudget, otherEntity]);
    expect(results).toEqual([receipt(b), receipt(otherBudget), receipt(otherEntity)]);
    const reloaded = createOutbox(storage, broker);
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    expect(await reloaded.flush(userA, execute)).toEqual([]);
    expect(execute).not.toHaveBeenCalled();
    expect(await reloaded.pending(userA)).toEqual([a, successor]);
    expect(await reloaded.enqueue({ ...a, queuedAt: "later" })).toEqual(a);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([{
      mutation: a, reason: "version-conflict", attemptedRowVersion: 1
    }]);
    expect(await reloaded.listGateCConflicts(userB)).toEqual([]);
    expect(await reloaded.pending(userB)).toEqual([otherUser]);
    expect(await reloaded.flush(userB, execute)).toEqual([receipt(otherUser)]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(otherUser);
  });

  it.each([
    { code: "P0001", message: "idempotency_mismatch", operation: "insert", reason: "idempotency-mismatch" },
    { code: "42501", message: "member_reference_forbidden", operation: "update", reason: "member-unavailable" },
    { code: "22023", message: "invalid_member_reference", operation: "insert", reason: "member-unavailable" },
    { code: "42501", message: "The caller is not an active household member.", operation: "delete", reason: "permission-denied" },
    { code: "42501", message: "Only the authenticated creator or household owner can mutate this settlement.", operation: "update", reason: "permission-denied" },
    { code: "40001", message: "The settlement changed on another device.", operation: "update", reason: "version-conflict" },
    { code: "23505", message: "The settlement already exists.", operation: "insert", reason: "already-exists" },
    {
      code: "23505", message: 'duplicate key value violates unique constraint "budget_settlements_pkey"',
      operation: "insert", reason: "already-exists"
    },
    { code: "P0002", message: "record_not_found", operation: "update", reason: "record-not-found" },
    { code: "P0002", message: "remote_deleted", operation: "delete", reason: "remote-deleted" },
    { code: "P0002", message: "remote_deleted", operation: "insert", reason: "remote-deleted" }
  ] as const)("recognizes $code $message for $operation", async ({ code, message, operation, reason }) => {
    const outbox = createOutbox();
    const expectedVersion = operation === "insert" ? 0 : 1;
    const mutation = edit(1, expectedVersion);
    mutation.rpcName = "mutate_budget_settlement";
    mutation.parameters.p_operation = operation;
    await outbox.enqueue(mutation);

    expect(await outbox.flush(userA, async () => { throw { code, message }; })).toEqual([]);
    expect(await outbox.listGateCConflicts(userA)).toEqual([{ mutation, reason, attemptedRowVersion: expectedVersion }]);
    expect(await outbox.pending(userA)).toEqual([mutation]);
  });

  it.each([
    { code: "40001", message: "could not serialize access due to concurrent update" },
    { code: "55P03", message: "canceling statement due to lock timeout" },
    { code: "PT409", message: "An insert must use row version zero." },
    { code: "23505", message: 'duplicate key value violates unique constraint "budget_mutation_receipts_pkey"' },
    { code: "42501", message: "permission denied for schema public" },
    { code: "PT409", message: "The settlement changed on another device." },
    { status: 409, message: "The transaction changed on another device." }
  ])("retains unclassified failures without treating $message as a record conflict", async (error) => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const mutation = error.message === "The settlement changed on another device." ||
      error.message === "The transaction changed on another device."
      ? edit(1)
      : { ...edit(1), parameters: { ...edit(1).parameters, p_operation: "insert" as const } };
    await outbox.enqueue(mutation);

    await expect(outbox.flush(userA, async () => { throw error; })).rejects.toBe(error);
    const reloaded = createOutbox(storage, broker);
    expect(await reloaded.pending(userA)).toEqual([mutation]);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([]);
  });

  it("loads a v1 array and advances an edit's dependent delete from a replayed acknowledgement", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const update = edit(1);
    const deletion = buildTransactionDeleteGateCMutation(transaction(1), userA, changeId(2));
    const before = JSON.stringify([update, deletion]);
    storage.setItem(userAKey, before);
    const outbox = createOutbox(storage, broker);

    expect(await outbox.pending(userA)).toEqual([update, deletion]);
    expect(storage.getItem(userAKey)).toBe(before);
    const editReceipt = { ...receipt(update), replayed: true };
    const sentDelete = { ...deletion, parameters: { ...deletion.parameters, p_expected_row_version: 2 } };
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) =>
      request.parameters.p_operation === "update" ? editReceipt : receipt(request)
    );

    expect(await outbox.flush(userA, execute)).toEqual([editReceipt, receipt(sentDelete)]);
    expect(execute.mock.calls).toEqual([[update], [sentDelete]]);
    expect(await createOutbox(storage, broker).pending(userA)).toEqual([]);
  });

  it("retries an adjusted request with the same expected version and ID after cancellation and reload", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const update = edit(1);
    const successor = edit(2);
    await outbox.enqueue(update);
    await outbox.enqueue(successor);
    const aborted = Object.assign(new Error("request cancelled"), { name: "AbortError" });
    const firstAttempt = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      if (request.parameters.p_client_mutation_id === changeId(2)) throw aborted;
      return receipt(request);
    });

    await expect(outbox.flush(userA, firstAttempt)).rejects.toBe(aborted);
    const sent = firstAttempt.mock.calls[1][0];
    expect(sent.parameters).toEqual({ ...successor.parameters, p_expected_row_version: 2 });
    const reloaded = createOutbox(storage, broker);
    expect(await reloaded.pending(userA)).toEqual([successor]);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([]);
    const replayed = { ...receipt(sent), replayed: true };
    const retry = vi.fn(async () => replayed);
    expect(await reloaded.flush(userA, retry)).toEqual([replayed]);
    expect(retry).toHaveBeenCalledExactlyOnceWith(sent);
  });

  it("does not rebase an older unrelated base or overwrite a remote edit after a local acknowledgement", async () => {
    const outbox = createOutbox();
    const update = edit(1, 4);
    const successor = edit(2, 4);
    const other = { ...edit(3, 7), parameters: { ...edit(3, 7).parameters, p_record_id: otherRecordId } };
    const older = { ...edit(4, 5), parameters: { ...edit(4, 5).parameters, p_record_id: otherRecordId } };
    for (const mutation of [update, successor, other, older]) {
      await outbox.enqueue(mutation);
    }
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      // The first row changes remotely again after the local receipt for v5.
      if (request.parameters.p_client_mutation_id === changeId(2) || request.parameters.p_client_mutation_id === changeId(4)) throw versionConflict;
      return receipt(request);
    });

    expect(await outbox.flush(userA, execute)).toEqual([receipt(update), receipt(other)]);
    expect(execute.mock.calls.map(([request]) => request.parameters.p_expected_row_version)).toEqual([4, 5, 7, 5]);
    expect(await outbox.listGateCConflicts(userA)).toEqual([
      { mutation: successor, reason: "version-conflict", attemptedRowVersion: 5 },
      { mutation: older, reason: "version-conflict", attemptedRowVersion: 5 }
    ]);
  });

  it("uses a receipt only for the next change in the same budget and RPC", async () => {
    const outbox = createOutbox();
    const update = edit(1);
    const otherBudget = buildTransactionGateCMutation({ ...transaction(1), budgetId: otherBudgetId }, userA, changeId(2));
    const otherEntity: QueuedGateCFinancialMutation = { ...edit(3), rpcName: "mutate_budget_settlement" };
    const successor = edit(4);
    for (const mutation of [update, otherBudget, otherEntity, successor]) {
      await outbox.enqueue(mutation);
    }
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));

    expect(await outbox.flush(userA, execute)).toEqual([
      receipt(update), receipt(otherBudget), receipt(otherEntity), { ...receipt(successor), row_version: 3 }
    ]);
    expect(execute.mock.calls.map(([request]) => request.parameters.p_expected_row_version)).toEqual([1, 1, 1, 2]);
  });

  it("serializes overlapping flushes across instances without losing enqueues during an outstanding RPC", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const secondInstance = createOutbox(storage, broker);
    const update = edit(1);
    const successor = edit(2);
    const otherUser = buildTransactionGateCMutation(transaction(1), userB, changeId(3));
    await outbox.enqueue(update);
    await outbox.enqueue(otherUser);
    const entered = deferred<void>();
    const response = deferred<GateCMutationResult>();
    const firstExecute = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      if (request.parameters.p_client_mutation_id === changeId(1)) {
        entered.resolve(undefined);
        return response.promise;
      }
      return receipt(request);
    });
    const first = outbox.flush(userA, firstExecute);
    await entered.promise;

    await secondInstance.enqueue(successor);
    const secondExecute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    const second = secondInstance.flush(userA, secondExecute);
    expect(await secondInstance.flush(userB, async (request) => receipt(request))).toEqual([receipt(otherUser)]);
    expect(secondExecute).not.toHaveBeenCalled();
    expect(await secondInstance.pending(userA)).toEqual([update, successor]);

    response.resolve(receipt(update));
    expect(await first).toEqual([receipt(update), { ...receipt(successor), row_version: 3 }]);
    expect(await second).toEqual([]);
    expect(firstExecute.mock.calls.map(([request]) => request.parameters.p_client_mutation_id)).toEqual([changeId(1), changeId(2)]);
    expect(firstExecute.mock.calls[1][0].parameters.p_expected_row_version).toBe(2);
    expect(secondExecute).not.toHaveBeenCalled();
    expect(await secondInstance.pending(userA)).toEqual([]);
  });

  it("ignores a late conflict response when the request no longer owns the record head", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(origin.createTabStorage(), broker);
    const otherContext = createOutbox(origin.createTabStorage(), broker);
    const original = edit(1, 2);
    await outbox.enqueue(original);
    const entered = deferred<void>();
    const response = deferred<GateCMutationResult>();
    const slow = outbox.flush(userA, () => {
      entered.resolve(undefined);
      return response.promise;
    });
    await entered.promise;
    expect(await otherContext.flush(userA, async (request) => receipt(request))).toEqual([receipt(original)]);
    response.reject(versionConflict);

    expect(await slow).toEqual([]);
    expect(await outbox.pending(userA)).toEqual([]);
    expect(await outbox.listGateCConflicts(userA)).toEqual([]);
  });

  it("accepts remote for one change and keeps its successors held for separate review", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const original = edit(1);
    const successor = edit(2);
    const last = edit(3);
    for (const mutation of [original, successor, last]) {
      await outbox.enqueue(mutation);
    }
    await outbox.flush(userA, async () => { throw versionConflict; });

    await expect(outbox.resolveGateCConflict(userA, changeId(2), { action: "accept-remote" })).rejects.toThrow(GateCFinancialOutboxStorageError);
    await outbox.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
    const reloaded = createOutbox(storage, broker);
    const execute = vi.fn(async (mutation: QueuedGateCFinancialMutation) => receipt(mutation));
    expect(await reloaded.pending(userA)).toEqual([successor, last]);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([{ mutation: successor, reason: "predecessor-conflict" }]);
    expect(await reloaded.flush(userA, execute)).toEqual([]);
    expect(execute).not.toHaveBeenCalled();
    await expect(reloaded.enqueue(original)).rejects.toThrow("retired mutation id");
    await expect(reloaded.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" })).rejects.toThrow("no longer available");

    await reloaded.resolveGateCConflict(userA, changeId(2), { action: "accept-remote" });
    expect(await reloaded.listGateCConflicts(userA)).toEqual([{ mutation: last, reason: "predecessor-conflict" }]);
  });

  it("persists a reviewed replacement ahead of its successors and sends its reviewed CAS unchanged", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const original = edit(1);
    const successor = edit(2, 3);
    const replacement = edit(3, 3);
    for (const mutation of [original, successor]) {
      await outbox.enqueue(mutation);
    }
    await outbox.flush(userA, async () => { throw versionConflict; });

    await outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    const reloaded = createOutbox(storage, broker);
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    expect(await reloaded.pending(userA)).toEqual([replacement, successor]);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([]);
    expect(await reloaded.flush(userA, execute)).toEqual([receipt(replacement)]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(replacement);
    expect(await reloaded.pending(userA)).toEqual([successor]);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([{ mutation: successor, reason: "predecessor-conflict" }]);
  });

  it("quarantines the replacement under its fresh identity if the reviewed version becomes stale", async () => {
    const outbox = createOutbox();
    const original = edit(1);
    const replacement = edit(2, 3);
    await outbox.enqueue(original);
    await outbox.flush(userA, async () => { throw versionConflict; });

    await outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    const execute = vi.fn(async () => { throw versionConflict; });
    expect(await outbox.flush(userA, execute)).toEqual([]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(replacement);
    expect(await outbox.listGateCConflicts(userA)).toEqual([{
      mutation: replacement, reason: "version-conflict", attemptedRowVersion: 3
    }]);
    await expect(outbox.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" })).rejects.toThrow("no longer available");
    expect(await outbox.pending(userA)).toEqual([replacement]);
  });

  it("does not use a reviewed replacement to rebase a newly queued edit", async () => {
    const outbox = createOutbox();
    const original = edit(1);
    const replacement = edit(2, 3);
    const newEdit = edit(3, 3);
    await outbox.enqueue(original);
    await outbox.flush(userA, async () => { throw versionConflict; });
    await outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    await outbox.enqueue(newEdit);

    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      if (request.parameters.p_client_mutation_id === changeId(3)) throw versionConflict;
      return receipt(request);
    });
    expect(await outbox.flush(userA, execute)).toEqual([receipt(replacement)]);
    expect(execute.mock.calls).toEqual([[replacement], [newEdit]]);
    expect(await outbox.listGateCConflicts(userA)).toEqual([{
      mutation: newEdit, reason: "version-conflict", attemptedRowVersion: 3
    }]);
  });

  it("rejects invalid, cross-scope, and reused replacement identities without changing storage", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const confirmed = { ...edit(1), parameters: { ...edit(1).parameters, p_record_id: otherRecordId } };
    const original = edit(2);
    const successor = edit(3);
    await outbox.enqueue(confirmed);
    await outbox.enqueue(original);
    await outbox.enqueue(successor);
    await outbox.flush(userA, async (request) => {
      if (request.parameters.p_client_mutation_id === changeId(2)) throw versionConflict;
      return receipt(request);
    });
    const before = storage.getItem(userAKey);
    const reviewed = edit(4, 3);
    const wrongParameters = (overrides: Partial<QueuedGateCFinancialMutation["parameters"]>) =>
      ({ ...reviewed, parameters: { ...reviewed.parameters, ...overrides } });
    const invalid = [
      { ...reviewed, userId: userB },
      { ...reviewed, rpcName: "mutate_budget_settlement" as const },
      wrongParameters({ p_budget_id: otherBudgetId }),
      wrongParameters({ p_record_id: otherRecordId }),
      wrongParameters({ p_client_mutation_id: changeId(1).toUpperCase() }),
      wrongParameters({ p_client_mutation_id: changeId(2) }),
      wrongParameters({ p_client_mutation_id: changeId(3) }),
      wrongParameters({ p_client_mutation_id: "invalid-uuid" }),
      wrongParameters({ p_expected_row_version: 0 }),
      wrongParameters({ p_expected_row_version: 1.5 }),
      wrongParameters({ p_operation: "insert" })
    ];
    for (const mutation of invalid) {
      await expect(outbox.resolveGateCConflict(userA, changeId(2), { action: "replace", mutation }))
        .rejects.toThrow(GateCFinancialOutboxStorageError);
      expect(storage.getItem(userAKey)).toBe(before);
    }
    await expect(outbox.resolveGateCConflict(userB, changeId(2), { action: "accept-remote" })).rejects.toThrow("no longer available");
    await expect(outbox.resolveGateCConflict(userA, changeId(2), { action: "retry" } as unknown as GateCConflictResolution))
      .rejects.toThrow("decision is invalid");
    expect(storage.getItem(userAKey)).toBe(before);
  });

  it("uses the same browser journal for module review functions and a default outbox instance", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    vi.stubGlobal("window", { localStorage: storage });
    vi.stubGlobal("navigator", { locks: broker.createWebLockManager() });
    try {
      const repositoryOutbox = new GateCFinancialOutbox();
      const mutation = edit(1);
      await repositoryOutbox.enqueue(mutation);
      await repositoryOutbox.flush(userA, async () => { throw versionConflict; });
      expect(await listGateCConflicts(userA)).toEqual([{ mutation, reason: "version-conflict", attemptedRowVersion: 1 }]);
      await resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
      expect(await repositoryOutbox.pending(userA)).toEqual([]);
      expect(await listGateCConflicts(userA)).toEqual([]);
      expect(broker.acquisitions).toContain(userALock);
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it.each([
    null,
    undefined,
    { record_id: otherRecordId, row_version: 2, deleted: false, replayed: false },
    { record_id: recordId, row_version: 3, deleted: false, replayed: false },
    { record_id: recordId, row_version: 2, deleted: true, replayed: false },
    { record_id: recordId, row_version: 2, deleted: false }
  ])("retains the request and successor for an empty or invalid receipt (%j)", async (badReceipt) => {
    const outbox = createOutbox();
    const original = edit(1);
    const successor = edit(2);
    await outbox.enqueue(original);
    await outbox.enqueue(successor);
    const execute = vi.fn(async () => badReceipt as GateCMutationResult);

    await expect(outbox.flush(userA, execute)).rejects.toThrow("valid server receipt");
    expect(execute).toHaveBeenCalledExactlyOnceWith(original);
    expect(await outbox.pending(userA)).toEqual([original, successor]);
    expect(await outbox.listGateCConflicts(userA)).toEqual([]);
  });

  it.each([
    "",
    "{bad JSON",
    '[{"userId":"wrong-user"}]',
    '{"version":2,"entries":[],"retiredMutationIds":[{}]}',
    '{"version":3,"entries":[],"retiredMutationIds":[]}'
  ])("leaves corrupt storage untouched and sends no request (%j)", async (raw) => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    storage.setItem(userAKey, raw);
    const outbox = createOutbox(storage, broker);
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    await expect(outbox.pending(userA)).rejects.toThrow(GateCFinancialOutboxStorageError);
    await expect(outbox.enqueue(edit(1))).rejects.toThrow(GateCFinancialOutboxStorageError);
    await expect(outbox.flush(userA, execute)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(execute).not.toHaveBeenCalled();
    expect(storage.getItem(userAKey)).toBe(raw);
  });

  it("leaves the original v1 requests intact on a failed acknowledgement write and recovers by exact replay", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const original = edit(1);
    const successor = edit(2);
    const before = JSON.stringify([original, successor]);
    storage.setItem(userAKey, before);
    storage.failNextWrite = true;
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    await expect(outbox.flush(userA, execute)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBe(before);
    expect(execute).toHaveBeenCalledExactlyOnceWith(original);

    const replayed = { ...receipt(original), replayed: true };
    const reloaded = createOutbox(storage, broker);
    const retry = vi.fn(async (request: QueuedGateCFinancialMutation) =>
      request.parameters.p_client_mutation_id === changeId(1) ? replayed : receipt(request)
    );
    expect(await reloaded.flush(userA, retry)).toEqual([replayed, { ...receipt(successor), row_version: 3 }]);
    expect(retry.mock.calls[0][0]).toEqual(original);
    expect(retry.mock.calls[1][0].parameters).toEqual({ ...successor.parameters, p_expected_row_version: 2 });
    expect(await reloaded.pending(userA)).toEqual([]);
  });

  it("leaves the journal intact on failed enqueue, quarantine, and resolution writes", async () => {
    const storage = new MemoryStorage();
    const broker = new ControlledLockBroker();
    const outbox = createOutbox(storage, broker);
    const original = edit(1);
    storage.failNextWrite = true;
    await expect(outbox.enqueue(original)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBeNull();
    await outbox.enqueue(original);

    const beforeQuarantine = storage.getItem(userAKey);
    const execute = vi.fn(async () => { throw versionConflict; });
    storage.failNextWrite = true;
    await expect(outbox.flush(userA, execute)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBe(beforeQuarantine);
    expect(await outbox.listGateCConflicts(userA)).toEqual([]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(original);
    await outbox.flush(userA, execute);
    expect(execute.mock.calls).toHaveLength(2);
    expect(execute).toHaveBeenLastCalledWith(original);

    const beforeResolution = storage.getItem(userAKey);
    storage.failNextWrite = true;
    await expect(outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: edit(2, 3) }))
      .rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBe(beforeResolution);
    const reloaded = createOutbox(storage, broker);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([{
      mutation: original, reason: "version-conflict", attemptedRowVersion: 1
    }]);
    await reloaded.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
    expect(await reloaded.pending(userA)).toEqual([]);
  });
});

describe("Gate C cross-tab mutual exclusion and durability regressions", () => {
  it("preserves concurrent same-user enqueues from separate tabs without lost writes", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabAStorage = origin.createTabStorage();
    const tabBStorage = origin.createTabStorage();
    expect(tabAStorage).not.toBe(tabBStorage);
    const tabA = new GateCFinancialOutbox(tabAStorage, broker.createTabLock());
    const tabB = new GateCFinancialOutbox(tabBStorage, broker.createTabLock());

    const first = edit(1);
    const second = buildTransactionGateCMutation({ ...transaction(1), id: otherRecordId, title: "Tab B edit" }, userA, changeId(2));

    const gate = broker.pauseNextAcquire(userALock);
    const enqueueA = tabA.enqueue(first);
    await gate.entered;

    const enqueueB = tabB.enqueue(second);
    await flushMicrotasks();
    // Tab B must wait for Tab A's exclusive lock before reading or writing storage.
    expect(tabBStorage.getCount).toBe(0);
    expect(tabBStorage.setCount).toBe(0);
    expect(broker.activeHolders(userALock)).toBe(1);

    gate.release();
    expect(await Promise.all([enqueueA, enqueueB])).toEqual([first, second]);
    expect(broker.maxConcurrency(userALock)).toBe(1);
    expect(broker.activeHolders(userALock)).toBe(0);

    const reloaded = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    expect(await reloaded.pending(userA)).toEqual([first, second]);
  });

  it("preserves a cross-tab enqueue arriving concurrently with receipt acknowledgement and advances its retry version", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabAStorage = origin.createTabStorage();
    const tabBStorage = origin.createTabStorage();
    const tabA = new GateCFinancialOutbox(tabAStorage, broker.createTabLock());
    const tabB = new GateCFinancialOutbox(tabBStorage, broker.createTabLock());

    const first = edit(1, 1);
    const successorDuringAck = edit(2, 1);
    const otherRecordDuringAck = buildTransactionGateCMutation(
      { ...transaction(1), id: otherRecordId, title: "Concurrent record" },
      userA,
      changeId(3)
    );
    await tabA.enqueue(first);

    const rpcStarted = deferred<void>();
    const firstResponse = deferred<GateCMutationResult>();
    const executed: QueuedGateCFinancialMutation[] = [];
    const flushA = tabA.flush(userA, async (request) => {
      executed.push(request);
      if (request.parameters.p_client_mutation_id === changeId(1)) {
        rpcStarted.resolve(undefined);
        return firstResponse.promise;
      }
      return receipt(request);
    });
    await rpcStarted.promise;

    // Enqueue successor while RPC is in flight, then pause Tab A's acknowledgement
    // critical section while Tab B concurrently enqueues another record.
    await tabB.enqueue(successorDuringAck);
    const ackGate = broker.pauseNextAcquire(userALock);
    firstResponse.resolve(receipt(first));
    await ackGate.entered;

    const enqueueOther = tabB.enqueue(otherRecordDuringAck);
    await flushMicrotasks();
    expect(broker.activeHolders(userALock)).toBe(1);

    ackGate.release();
    await enqueueOther;
    const results = await flushA;

    expect(broker.maxConcurrency(userALock)).toBe(1);
    expect(executed.map((request) => request.parameters.p_client_mutation_id)).toEqual([
      changeId(1),
      changeId(2),
      changeId(3)
    ]);
    expect(executed[1].parameters.p_expected_row_version).toBe(2);
    expect(results).toEqual([
      receipt(first),
      { ...receipt(successorDuringAck), row_version: 3 },
      receipt(otherRecordDuringAck)
    ]);
    expect(await new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock()).pending(userA)).toEqual([]);
  });

  it("preserves a cross-tab enqueue arriving concurrently with conflict quarantine", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const tabB = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    const conflicted = edit(1, 1);
    const successor = edit(2, 1);
    const independent = buildTransactionGateCMutation(
      { ...transaction(1), id: otherRecordId, title: "Independent record" },
      userA,
      changeId(3)
    );
    await tabA.enqueue(conflicted);

    const rpcStarted = deferred<void>();
    const rpcResponse = deferred<GateCMutationResult>();
    const flushA = tabA.flush(userA, async (request) => {
      // Only the original record conflicts. The same drain must still
      // commit the unrelated record once the other tab has enqueued it.
      if (request.parameters.p_record_id === otherRecordId) return receipt(request);
      rpcStarted.resolve(undefined);
      return rpcResponse.promise;
    });
    await rpcStarted.promise;

    const quarantineGate = broker.pauseNextAcquire(userALock);
    rpcResponse.reject(versionConflict);
    await quarantineGate.entered;

    const enqueueSuccessor = tabB.enqueue(successor);
    const enqueueIndependent = tabB.enqueue(independent);
    await flushMicrotasks();
    expect(broker.activeHolders(userALock)).toBe(1);

    quarantineGate.release();
    await Promise.all([enqueueSuccessor, enqueueIndependent]);
    expect(await flushA).toEqual([receipt(independent)]);
    expect(broker.maxConcurrency(userALock)).toBe(1);

    const reloaded = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    expect(await reloaded.listGateCConflicts(userA)).toEqual([{
      mutation: conflicted,
      reason: "version-conflict",
      attemptedRowVersion: 1
    }]);
    expect(await reloaded.pending(userA)).toEqual([conflicted, successor]);

    const tabBResults = await tabB.flush(userA, async (request) => receipt(request));
    expect(tabBResults).toEqual([]);
    expect(await reloaded.pending(userA)).toEqual([conflicted, successor]);
  });

  it("serializes competing cross-tab conflict review decisions so only the first wins and the second fails safely", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const tabB = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    const conflicted = edit(1, 1);
    const successor = edit(2, 1);
    const replacementA = edit(3, 4);
    await tabA.enqueue(conflicted);
    await tabA.enqueue(successor);
    await tabA.flush(userA, async () => { throw versionConflict; });

    const reviewGate = broker.pauseNextAcquire(userALock);
    const decisionA = tabA.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacementA });
    await reviewGate.entered;

    const decisionB = tabB.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
    await flushMicrotasks();
    expect(broker.activeHolders(userALock)).toBe(1);

    reviewGate.release();
    await decisionA;
    await expect(decisionB).rejects.toThrow("no longer available");

    expect(broker.maxConcurrency(userALock)).toBe(1);
    const reloaded = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    expect(await reloaded.pending(userA)).toEqual([replacementA, successor]);
    expect(await reloaded.listGateCConflicts(userA)).toEqual([]);
  });

  it("ignores stale cross-tab RPC receipt and conflict responses after another tab acknowledges or resolves the record head", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const tabB = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    // Case 1: Tab A receives a late receipt after Tab B already acknowledged the head and queued a successor.
    const original = edit(1, 2);
    const nextEdit = edit(2, 3);
    await tabA.enqueue(original);

    const slowStarted = deferred<void>();
    const slowReceipt = deferred<GateCMutationResult>();
    const slowCalls: string[] = [];
    const slowFlush = tabA.flush(userA, async (request) => {
      slowCalls.push(request.parameters.p_client_mutation_id);
      if (request.parameters.p_client_mutation_id === changeId(1)) {
        slowStarted.resolve(undefined);
        return slowReceipt.promise;
      }
      throw versionConflict;
    });
    await slowStarted.promise;

    expect(await tabB.flush(userA, async (request) => receipt(request))).toEqual([receipt(original)]);
    await tabB.enqueue(nextEdit);

    slowReceipt.resolve(receipt(original));
    expect(await slowFlush).toEqual([]);
    // Stale receipt for edit(1) was NOT counted or re-applied; next iteration processed nextEdit cleanly.
    expect(slowCalls).toEqual([changeId(1), changeId(2)]);
    expect(await tabB.listGateCConflicts(userA)).toEqual([{
      mutation: nextEdit,
      reason: "version-conflict",
      attemptedRowVersion: 3
    }]);

    // Case 2: Tab A receives a late conflict after Tab B quarantines and accepts remote.
    const otherRecordEdit = buildTransactionGateCMutation(
      { ...transaction(5), id: otherRecordId, title: "Other record stale conflict" },
      userA,
      changeId(3)
    );
    await tabB.enqueue(otherRecordEdit);

    const secondSlowStarted = deferred<void>();
    const secondSlowResponse = deferred<GateCMutationResult>();
    const secondCalls: string[] = [];
    const staleFlush = tabA.flush(userA, (request) => {
      secondCalls.push(request.parameters.p_client_mutation_id);
      secondSlowStarted.resolve(undefined);
      return secondSlowResponse.promise;
    });
    await secondSlowStarted.promise;

    expect(await tabB.flush(userA, async () => { throw versionConflict; })).toEqual([]);
    await tabB.resolveGateCConflict(userA, changeId(3), { action: "accept-remote" });
    const beforeStaleApply = origin.getItem(userAKey);

    secondSlowResponse.reject(versionConflict);
    expect(await staleFlush).toEqual([]);
    expect(secondCalls).toEqual([changeId(3)]);
    expect(origin.getItem(userAKey)).toBe(beforeStaleApply);
    expect(await tabB.listGateCConflicts(userA)).toEqual([{
      mutation: nextEdit,
      reason: "version-conflict",
      attemptedRowVersion: 3
    }]);
  });

  it("does not overwrite a reviewed replacement when a stale cross-tab RPC returns a receipt or error", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const tabB = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    const original = edit(1, 2);
    const replacement = edit(2, 5);
    await tabA.enqueue(original);

    const staleStarted = deferred<void>();
    const staleOutcome = deferred<GateCMutationResult>();
    const staleCalls: QueuedGateCFinancialMutation[] = [];
    const staleFlush = tabA.flush(userA, async (request) => {
      staleCalls.push(request);
      if (request.parameters.p_client_mutation_id === changeId(1)) {
        staleStarted.resolve(undefined);
        return staleOutcome.promise;
      }
      throw new Error("unexpected second send");
    });
    await staleStarted.promise;

    // Tab B quarantines original, replaces it with replacement, and quarantines replacement so no head is runnable.
    expect(await tabB.flush(userA, async () => { throw versionConflict; })).toEqual([]);
    await tabB.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    expect(await tabB.flush(userA, async () => { throw versionConflict; })).toEqual([]);
    const snapshotBeforeStaleReturn = origin.getItem(userAKey);

    // Tab A's stale RPC for original finally returns a receipt; ownership check must ignore it.
    staleOutcome.resolve(receipt(original));
    expect(await staleFlush).toEqual([]);
    expect(staleCalls).toHaveLength(1);
    expect(origin.getItem(userAKey)).toBe(snapshotBeforeStaleReturn);
    expect(await tabB.listGateCConflicts(userA)).toEqual([{
      mutation: replacement,
      reason: "version-conflict",
      attemptedRowVersion: 5
    }]);

    // Also verify a stale transient RPC error is ignored when another tab already committed the head.
    const thirdEdit = buildTransactionGateCMutation(
      { ...transaction(1), id: thirdRecordId, title: "Stale transient error" },
      userA,
      changeId(4)
    );
    await tabA.enqueue(thirdEdit);
    const errorStarted = deferred<void>();
    const errorOutcome = deferred<GateCMutationResult>();
    const staleErrorFlush = tabA.flush(userA, () => {
      errorStarted.resolve(undefined);
      return errorOutcome.promise;
    });
    await errorStarted.promise;

    expect(await tabB.flush(userA, async (request) => receipt(request))).toEqual([receipt(thirdEdit)]);
    errorOutcome.reject(new Error("stale timeout"));
    expect(await staleErrorFlush).toEqual([]);
    expect(await tabB.pending(userA)).toEqual([replacement]);
  });

  it("replays a reviewed replacement with its exact fresh identity and version across reload after a failed attempt", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    const original = edit(1, 1);
    const successor = edit(2, 1);
    const replacement = edit(3, 4);
    await tabA.enqueue(original);
    await tabA.enqueue(successor);
    await tabA.flush(userA, async () => { throw versionConflict; });
    await tabA.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });

    const reloadedOnce = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const firstAttempt = vi.fn(async () => { throw new Error("network timeout"); });
    await expect(reloadedOnce.flush(userA, firstAttempt)).rejects.toThrow("network timeout");
    expect(firstAttempt).toHaveBeenCalledExactlyOnceWith(replacement);
    expect(await reloadedOnce.pending(userA)).toEqual([replacement, successor]);

    const reloadedTwice = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const secondAttempt = vi.fn(async (request: QueuedGateCFinancialMutation) => ({
      ...receipt(request),
      replayed: true
    }));
    expect(await reloadedTwice.flush(userA, secondAttempt)).toEqual([{
      ...receipt(replacement),
      replayed: true
    }]);
    expect(secondAttempt).toHaveBeenCalledExactlyOnceWith(replacement);
    expect(await reloadedTwice.pending(userA)).toEqual([successor]);
    expect(await reloadedTwice.listGateCConflicts(userA)).toEqual([{
      mutation: successor,
      reason: "predecessor-conflict"
    }]);
    await expect(reloadedTwice.enqueue(replacement)).rejects.toThrow("retired mutation id");
  });

  it("fails safely without writing or sending RPCs when cross-tab coordination is unavailable or rejects", async () => {
    const origin = new SharedOriginStorage();
    const original = edit(1, 1);
    const existingConflictedJournal = JSON.stringify({
      version: 2,
      entries: [{ mutation: original, conflict: "version-conflict" }],
      retiredMutationIds: []
    });

    // Subcase 1: navigator.locks is unavailable in the browser environment.
    vi.stubGlobal("window", { localStorage: origin.createTabStorage() });
    vi.stubGlobal("navigator", {});
    try {
      const noLockOutbox = new GateCFinancialOutbox(origin.createTabStorage());
      const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
      await expect(noLockOutbox.enqueue(original)).rejects.toThrow(GateCFinancialOutboxStorageError);
      expect(origin.getItem(userAKey)).toBeNull();

      origin.setItem(userAKey, existingConflictedJournal);
      await expect(noLockOutbox.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" }))
        .rejects.toThrow(GateCFinancialOutboxStorageError);
      await expect(noLockOutbox.flush(userA, execute)).rejects.toThrow(GateCFinancialOutboxStorageError);
      expect(execute).not.toHaveBeenCalled();
      expect(origin.getItem(userAKey)).toBe(existingConflictedJournal);
    } finally {
      vi.unstubAllGlobals();
    }

    // Subcase 2: Web Locks request rejects (e.g. SecurityError in restricted origin).
    const rejectingLock: GateCOutboxLock = {
      request: async () => {
        throw new Error("SecurityError: locks unavailable");
      }
    };
    const rejectingOutbox = new GateCFinancialOutbox(origin.createTabStorage(), rejectingLock);
    const executeOnReject = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    await expect(rejectingOutbox.enqueue(edit(2, 1))).rejects.toThrow(GateCFinancialOutboxStorageError);
    await expect(rejectingOutbox.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" }))
      .rejects.toThrow(GateCFinancialOutboxStorageError);
    await expect(rejectingOutbox.flush(userA, executeOnReject)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(executeOnReject).not.toHaveBeenCalled();
    expect(origin.getItem(userAKey)).toBe(existingConflictedJournal);

    // Subcase 3: Misbehaving lock resolves without executing the critical section.
    const noopLock: GateCOutboxLock = {
      request: async () => undefined as never
    };
    const noopOutbox = new GateCFinancialOutbox(origin.createTabStorage(), noopLock);
    await expect(noopOutbox.enqueue(edit(3, 1))).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(origin.getItem(userAKey)).toBe(existingConflictedJournal);
  });

  it("preserves shared journal state across tabs and releases the lock on failed writes", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabAStorage = origin.createTabStorage();
    const tabBStorage = origin.createTabStorage();
    const tabA = new GateCFinancialOutbox(tabAStorage, broker.createTabLock());
    const tabB = new GateCFinancialOutbox(tabBStorage, broker.createTabLock());

    const first = edit(1, 1);
    const second = edit(2, 1);

    // Failed enqueue write on Tab A leaves backing store untouched and releases lock for Tab B.
    tabAStorage.failNextWrite = true;
    await expect(tabA.enqueue(first)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(broker.activeHolders(userALock)).toBe(0);
    expect(await tabB.pending(userA)).toEqual([]);
    await tabB.enqueue(first);

    // Failed quarantine write on Tab A leaves entry unquarantined and releases lock.
    const beforeQuarantine = origin.getItem(userAKey);
    tabAStorage.failNextWrite = true;
    await expect(tabA.flush(userA, async () => { throw versionConflict; }))
      .rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(broker.activeHolders(userALock)).toBe(0);
    expect(origin.getItem(userAKey)).toBe(beforeQuarantine);

    // Tab B succeeds in quarantining, then Tab A fails resolution write; conflict remains reviewable.
    await tabB.flush(userA, async () => { throw versionConflict; });
    const beforeResolution = origin.getItem(userAKey);
    tabAStorage.failNextWrite = true;
    await expect(tabA.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: edit(3, 2) }))
      .rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(broker.activeHolders(userALock)).toBe(0);
    expect(origin.getItem(userAKey)).toBe(beforeResolution);

    // Tab B resolves with replacement, then Tab A fails acknowledgement write; exact replay still succeeds on Tab B.
    const replacement = edit(3, 2);
    await tabB.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    const beforeAck = origin.getItem(userAKey);
    tabAStorage.failNextWrite = true;
    await expect(tabA.flush(userA, async (request) => receipt(request)))
      .rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(broker.activeHolders(userALock)).toBe(0);
    expect(origin.getItem(userAKey)).toBe(beforeAck);

    await tabB.enqueue(second);
    const replayed = { ...receipt(replacement), replayed: true };
    const delivered: QueuedGateCFinancialMutation[] = [];
    const results = await tabB.flush(userA, async (request) => {
      delivered.push(request);
      return request.parameters.p_client_mutation_id === changeId(3) ? replayed : receipt(request);
    });
    expect(delivered).toEqual([replacement, second]);
    expect(results).toEqual([replayed, receipt(second)]);
    expect(await tabA.pending(userA)).toEqual([]);
  });

  it("isolates cross-tab journal locks and storage completely between different users", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const tabB = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    const mutationA = edit(1, 1);
    const mutationB1 = buildTransactionGateCMutation({ ...transaction(1), userId: userB, title: "User B 1" }, userB, changeId(2));
    const mutationB2 = buildTransactionGateCMutation({ ...transaction(2), userId: userB, title: "User B 2" }, userB, changeId(3));

    const userAGate = broker.pauseNextAcquire(userALock);
    const enqueueA = tabA.enqueue(mutationA);
    await userAGate.entered;
    expect(broker.activeHolders(userALock)).toBe(1);

    // While User A's lock is held, User B can enqueue, quarantine, resolve and flush without blocking.
    await tabB.enqueue(mutationB1);
    expect(await tabB.flush(userB, async () => { throw versionConflict; })).toEqual([]);
    await tabB.resolveGateCConflict(userB, changeId(2), { action: "replace", mutation: mutationB2 });
    expect(await tabB.flush(userB, async (request) => receipt(request))).toEqual([receipt(mutationB2)]);
    expect(await tabB.pending(userB)).toEqual([]);
    expect(broker.activeHolders(userBLock)).toBe(0);
    expect(broker.activeHolders(userALock)).toBe(1);

    userAGate.release();
    await enqueueA;
    expect(await tabA.pending(userA)).toEqual([mutationA]);
    expect(await tabB.pending(userB)).toEqual([]);
  });

  it("releases the journal lock before RPC execution so a pending RPC does not block another tab's journal writes", async () => {
    const origin = new SharedOriginStorage();
    const broker = new ControlledLockBroker();
    const tabA = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());
    const tabB = new GateCFinancialOutbox(origin.createTabStorage(), broker.createTabLock());

    const recordOneEdit = edit(1, 1);
    const recordTwoConflicted = buildTransactionGateCMutation(
      { ...transaction(1), id: otherRecordId, title: "Record 2 conflict" },
      userA,
      changeId(2)
    );
    const recordThreeEdit = buildTransactionGateCMutation(
      { ...transaction(1), id: thirdRecordId, title: "Record 3 during RPC" },
      userA,
      changeId(3)
    );

    // Quarantine recordTwoConflicted first so it is reviewable while recordOneEdit's RPC is pending.
    await tabA.enqueue(recordTwoConflicted);
    await tabA.flush(userA, async () => { throw versionConflict; });
    await tabA.enqueue(recordOneEdit);

    const rpcEntered = deferred<void>();
    const rpcFinish = deferred<GateCMutationResult>();
    let rpcCalls = 0;
    const flushA = tabA.flush(userA, async (request) => {
      rpcCalls += 1;
      if (request.parameters.p_client_mutation_id === changeId(1)) {
        rpcEntered.resolve(undefined);
        return rpcFinish.promise;
      }
      return receipt(request);
    });
    await rpcEntered.promise;

    // Lock MUST be released while the RPC is pending.
    expect(broker.activeHolders(userALock)).toBe(0);

    // Tab B performs both an enqueue and a conflict resolution while Tab A's RPC is still in flight.
    await tabB.enqueue(recordThreeEdit);
    await tabB.resolveGateCConflict(userA, changeId(2), { action: "accept-remote" });

    expect(await tabB.pending(userA)).toEqual([recordOneEdit, recordThreeEdit]);
    expect(await tabB.listGateCConflicts(userA)).toEqual([]);
    expect(broker.activeHolders(userALock)).toBe(0);

    rpcFinish.resolve(receipt(recordOneEdit));
    expect(await flushA).toEqual([receipt(recordOneEdit), receipt(recordThreeEdit)]);
    expect(rpcCalls).toBe(2);
    expect(await tabA.pending(userA)).toEqual([]);
  });
});
