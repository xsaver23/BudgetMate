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
const otherBudgetId = "00000000-0000-0000-0000-000000000098";
const otherRecordId = "00000000-0000-0000-0000-000000000099";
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
    const firstOutbox = new GateCFinancialOutbox(storage);
    const mutation = buildTransactionGateCMutation(transaction(), userA, "00000000-0000-0000-0000-000000000009");
    firstOutbox.enqueue(mutation);

    await expect(firstOutbox.flush(userA, async () => {
      throw new Error("offline");
    })).rejects.toThrow("offline");
    expect(firstOutbox.pending(userA)).toEqual([mutation]);

    const rehydratedOutbox = new GateCFinancialOutbox(storage);
    const delivered: QueuedGateCFinancialMutation[] = [];
    await rehydratedOutbox.flush(userA, async (request) => {
      delivered.push(request);
      return receipt(request);
    });

    expect(delivered).toEqual([mutation]);
    expect(delivered[0].parameters.p_client_mutation_id).toBe("00000000-0000-0000-0000-000000000009");
    expect(rehydratedOutbox.pending(userA)).toEqual([]);
  });

  it("removes only a confirmed success and never crosses user scopes", async () => {
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const a = buildTransactionGateCMutation(transaction(), userA, "00000000-0000-0000-0000-000000000010");
    const b = buildTransactionGateCMutation({ ...transaction(), userId: userB }, userB, "00000000-0000-0000-0000-000000000011");
    outbox.enqueue(a);
    outbox.enqueue(b);

    const delivered: string[] = [];
    await outbox.flush(userA, async (request) => {
      delivered.push(request.userId);
      return receipt(request);
    });

    expect(delivered).toEqual([userA]);
    expect(outbox.pending(userA)).toEqual([]);
    expect(outbox.pending(userB)).toEqual([b]);
  });
});

describe("Gate C conflict review and replay", () => {
  it("quarantines A across reload while other records, budgets, RPCs and users remain independent", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const a = edit(1);
    const successor = edit(2);
    const b = buildTransactionGateCMutation({ ...transaction(1), id: otherRecordId }, userA, changeId(3));
    const otherBudget = buildTransactionGateCMutation({ ...transaction(1), budgetId: otherBudgetId }, userA, changeId(4));
    const otherEntity: QueuedGateCFinancialMutation = { ...edit(5), rpcName: "mutate_budget_settlement" };
    const otherUser = buildTransactionGateCMutation(transaction(1), userB, changeId(6));
    [a, successor, b, otherBudget, otherEntity, otherUser].forEach((mutation) => outbox.enqueue(mutation));

    const delivered: QueuedGateCFinancialMutation[] = [];
    const results = await outbox.flush(userA, async (request) => {
      delivered.push(request);
      if (request.parameters.p_client_mutation_id === changeId(1)) throw versionConflict;
      return receipt(request);
    });

    expect(delivered).toEqual([a, b, otherBudget, otherEntity]);
    expect(results).toEqual([receipt(b), receipt(otherBudget), receipt(otherEntity)]);
    const reloaded = new GateCFinancialOutbox(storage);
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    expect(await reloaded.flush(userA, execute)).toEqual([]);
    expect(execute).not.toHaveBeenCalled();
    expect(reloaded.pending(userA)).toEqual([a, successor]);
    expect(reloaded.enqueue({ ...a, queuedAt: "later" })).toEqual(a);
    expect(reloaded.listGateCConflicts(userA)).toEqual([{
      mutation: a, reason: "version-conflict", attemptedRowVersion: 1
    }]);
    expect(reloaded.listGateCConflicts(userB)).toEqual([]);
    expect(reloaded.pending(userB)).toEqual([otherUser]);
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
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const expectedVersion = operation === "insert" ? 0 : 1;
    const mutation = edit(1, expectedVersion);
    mutation.rpcName = "mutate_budget_settlement";
    mutation.parameters.p_operation = operation;
    outbox.enqueue(mutation);

    expect(await outbox.flush(userA, async () => { throw { code, message }; })).toEqual([]);
    expect(outbox.listGateCConflicts(userA)).toEqual([{ mutation, reason, attemptedRowVersion: expectedVersion }]);
    expect(outbox.pending(userA)).toEqual([mutation]);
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
    const outbox = new GateCFinancialOutbox(storage);
    const mutation = error.message === "The settlement changed on another device." ||
      error.message === "The transaction changed on another device."
      ? edit(1)
      : { ...edit(1), parameters: { ...edit(1).parameters, p_operation: "insert" as const } };
    outbox.enqueue(mutation);

    await expect(outbox.flush(userA, async () => { throw error; })).rejects.toBe(error);
    const reloaded = new GateCFinancialOutbox(storage);
    expect(reloaded.pending(userA)).toEqual([mutation]);
    expect(reloaded.listGateCConflicts(userA)).toEqual([]);
  });

  it("loads a v1 array and advances an edit's dependent delete from a replayed acknowledgement", async () => {
    const storage = new MemoryStorage();
    const update = edit(1);
    const deletion = buildTransactionDeleteGateCMutation(transaction(1), userA, changeId(2));
    const before = JSON.stringify([update, deletion]);
    storage.setItem(userAKey, before);
    const outbox = new GateCFinancialOutbox(storage);

    expect(outbox.pending(userA)).toEqual([update, deletion]);
    expect(storage.getItem(userAKey)).toBe(before);
    const editReceipt = { ...receipt(update), replayed: true };
    const sentDelete = { ...deletion, parameters: { ...deletion.parameters, p_expected_row_version: 2 } };
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) =>
      request.parameters.p_operation === "update" ? editReceipt : receipt(request)
    );

    expect(await outbox.flush(userA, execute)).toEqual([editReceipt, receipt(sentDelete)]);
    expect(execute.mock.calls).toEqual([[update], [sentDelete]]);
    expect(new GateCFinancialOutbox(storage).pending(userA)).toEqual([]);
  });

  it("retries an adjusted request with the same expected version and ID after cancellation and reload", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const update = edit(1);
    const successor = edit(2);
    outbox.enqueue(update);
    outbox.enqueue(successor);
    const aborted = Object.assign(new Error("request cancelled"), { name: "AbortError" });
    const firstAttempt = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      if (request.parameters.p_client_mutation_id === changeId(2)) throw aborted;
      return receipt(request);
    });

    await expect(outbox.flush(userA, firstAttempt)).rejects.toBe(aborted);
    const sent = firstAttempt.mock.calls[1][0];
    expect(sent.parameters).toEqual({ ...successor.parameters, p_expected_row_version: 2 });
    const reloaded = new GateCFinancialOutbox(storage);
    expect(reloaded.pending(userA)).toEqual([successor]);
    expect(reloaded.listGateCConflicts(userA)).toEqual([]);
    const replayed = { ...receipt(sent), replayed: true };
    const retry = vi.fn(async () => replayed);
    expect(await reloaded.flush(userA, retry)).toEqual([replayed]);
    expect(retry).toHaveBeenCalledExactlyOnceWith(sent);
  });

  it("does not rebase an older unrelated base or overwrite a remote edit after a local acknowledgement", async () => {
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const update = edit(1, 4);
    const successor = edit(2, 4);
    const other = { ...edit(3, 7), parameters: { ...edit(3, 7).parameters, p_record_id: otherRecordId } };
    const older = { ...edit(4, 5), parameters: { ...edit(4, 5).parameters, p_record_id: otherRecordId } };
    [update, successor, other, older].forEach((mutation) => outbox.enqueue(mutation));
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      // The first row changes remotely again after the local receipt for v5.
      if (request.parameters.p_client_mutation_id === changeId(2) || request.parameters.p_client_mutation_id === changeId(4)) throw versionConflict;
      return receipt(request);
    });

    expect(await outbox.flush(userA, execute)).toEqual([receipt(update), receipt(other)]);
    expect(execute.mock.calls.map(([request]) => request.parameters.p_expected_row_version)).toEqual([4, 5, 7, 5]);
    expect(outbox.listGateCConflicts(userA)).toEqual([
      { mutation: successor, reason: "version-conflict", attemptedRowVersion: 5 },
      { mutation: older, reason: "version-conflict", attemptedRowVersion: 5 }
    ]);
  });

  it("uses a receipt only for the next change in the same budget and RPC", async () => {
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const update = edit(1);
    const otherBudget = buildTransactionGateCMutation({ ...transaction(1), budgetId: otherBudgetId }, userA, changeId(2));
    const otherEntity: QueuedGateCFinancialMutation = { ...edit(3), rpcName: "mutate_budget_settlement" };
    const successor = edit(4);
    [update, otherBudget, otherEntity, successor].forEach((mutation) => outbox.enqueue(mutation));
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));

    expect(await outbox.flush(userA, execute)).toEqual([
      receipt(update), receipt(otherBudget), receipt(otherEntity), { ...receipt(successor), row_version: 3 }
    ]);
    expect(execute.mock.calls.map(([request]) => request.parameters.p_expected_row_version)).toEqual([1, 1, 1, 2]);
  });

  it("serializes overlapping flushes across instances without losing enqueues during an outstanding RPC", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const secondInstance = new GateCFinancialOutbox(storage);
    const update = edit(1);
    const successor = edit(2);
    const otherUser = buildTransactionGateCMutation(transaction(1), userB, changeId(3));
    outbox.enqueue(update);
    outbox.enqueue(otherUser);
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

    secondInstance.enqueue(successor);
    const secondExecute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    const second = secondInstance.flush(userA, secondExecute);
    expect(await secondInstance.flush(userB, async (request) => receipt(request))).toEqual([receipt(otherUser)]);
    expect(secondExecute).not.toHaveBeenCalled();
    expect(secondInstance.pending(userA)).toEqual([update, successor]);

    response.resolve(receipt(update));
    expect(await first).toEqual([receipt(update), { ...receipt(successor), row_version: 3 }]);
    expect(await second).toEqual([]);
    expect(firstExecute.mock.calls.map(([request]) => request.parameters.p_client_mutation_id)).toEqual([changeId(1), changeId(2)]);
    expect(firstExecute.mock.calls[1][0].parameters.p_expected_row_version).toBe(2);
    expect(secondExecute).not.toHaveBeenCalled();
    expect(secondInstance.pending(userA)).toEqual([]);
  });

  it("ignores a late conflict response when the request no longer owns the record head", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const otherContext = new GateCFinancialOutbox({
      getItem: (key) => storage.getItem(key),
      setItem: (key, value) => storage.setItem(key, value)
    });
    const original = edit(1, 2);
    outbox.enqueue(original);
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
    expect(outbox.pending(userA)).toEqual([]);
    expect(outbox.listGateCConflicts(userA)).toEqual([]);
  });

  it("accepts remote for one change and keeps its successors held for separate review", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const original = edit(1);
    const successor = edit(2);
    const last = edit(3);
    [original, successor, last].forEach((mutation) => outbox.enqueue(mutation));
    await outbox.flush(userA, async () => { throw versionConflict; });

    expect(() => outbox.resolveGateCConflict(userA, changeId(2), { action: "accept-remote" })).toThrow(GateCFinancialOutboxStorageError);
    outbox.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
    const reloaded = new GateCFinancialOutbox(storage);
    const execute = vi.fn(async (mutation: QueuedGateCFinancialMutation) => receipt(mutation));
    expect(reloaded.pending(userA)).toEqual([successor, last]);
    expect(reloaded.listGateCConflicts(userA)).toEqual([{ mutation: successor, reason: "predecessor-conflict" }]);
    expect(await reloaded.flush(userA, execute)).toEqual([]);
    expect(execute).not.toHaveBeenCalled();
    expect(() => reloaded.enqueue(original)).toThrow("retired mutation id");
    expect(() => reloaded.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" })).toThrow("no longer available");

    reloaded.resolveGateCConflict(userA, changeId(2), { action: "accept-remote" });
    expect(reloaded.listGateCConflicts(userA)).toEqual([{ mutation: last, reason: "predecessor-conflict" }]);
  });

  it("persists a reviewed replacement ahead of its successors and sends its reviewed CAS unchanged", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const original = edit(1);
    const successor = edit(2, 3);
    const replacement = edit(3, 3);
    [original, successor].forEach((mutation) => outbox.enqueue(mutation));
    await outbox.flush(userA, async () => { throw versionConflict; });

    outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    const reloaded = new GateCFinancialOutbox(storage);
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    expect(reloaded.pending(userA)).toEqual([replacement, successor]);
    expect(reloaded.listGateCConflicts(userA)).toEqual([]);
    expect(await reloaded.flush(userA, execute)).toEqual([receipt(replacement)]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(replacement);
    expect(reloaded.pending(userA)).toEqual([successor]);
    expect(reloaded.listGateCConflicts(userA)).toEqual([{ mutation: successor, reason: "predecessor-conflict" }]);
  });

  it("quarantines the replacement under its fresh identity if the reviewed version becomes stale", async () => {
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const original = edit(1);
    const replacement = edit(2, 3);
    outbox.enqueue(original);
    await outbox.flush(userA, async () => { throw versionConflict; });

    outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    const execute = vi.fn(async () => { throw versionConflict; });
    expect(await outbox.flush(userA, execute)).toEqual([]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(replacement);
    expect(outbox.listGateCConflicts(userA)).toEqual([{
      mutation: replacement, reason: "version-conflict", attemptedRowVersion: 3
    }]);
    expect(() => outbox.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" })).toThrow("no longer available");
    expect(outbox.pending(userA)).toEqual([replacement]);
  });

  it("does not use a reviewed replacement to rebase a newly queued edit", async () => {
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const original = edit(1);
    const replacement = edit(2, 3);
    const newEdit = edit(3, 3);
    outbox.enqueue(original);
    await outbox.flush(userA, async () => { throw versionConflict; });
    outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: replacement });
    outbox.enqueue(newEdit);

    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => {
      if (request.parameters.p_client_mutation_id === changeId(3)) throw versionConflict;
      return receipt(request);
    });
    expect(await outbox.flush(userA, execute)).toEqual([receipt(replacement)]);
    expect(execute.mock.calls).toEqual([[replacement], [newEdit]]);
    expect(outbox.listGateCConflicts(userA)).toEqual([{
      mutation: newEdit, reason: "version-conflict", attemptedRowVersion: 3
    }]);
  });

  it("rejects invalid, cross-scope, and reused replacement identities without changing storage", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const confirmed = { ...edit(1), parameters: { ...edit(1).parameters, p_record_id: otherRecordId } };
    const original = edit(2);
    const successor = edit(3);
    outbox.enqueue(confirmed);
    outbox.enqueue(original);
    outbox.enqueue(successor);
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
      expect(() => outbox.resolveGateCConflict(userA, changeId(2), { action: "replace", mutation }))
        .toThrow(GateCFinancialOutboxStorageError);
      expect(storage.getItem(userAKey)).toBe(before);
    }
    expect(() => outbox.resolveGateCConflict(userB, changeId(2), { action: "accept-remote" })).toThrow("no longer available");
    expect(() => outbox.resolveGateCConflict(userA, changeId(2), { action: "retry" } as unknown as GateCConflictResolution))
      .toThrow("decision is invalid");
    expect(storage.getItem(userAKey)).toBe(before);
  });

  it("uses the same browser journal for module review functions and a default outbox instance", async () => {
    const storage = new MemoryStorage();
    vi.stubGlobal("window", { localStorage: storage });
    try {
      const repositoryOutbox = new GateCFinancialOutbox();
      const mutation = edit(1);
      repositoryOutbox.enqueue(mutation);
      await repositoryOutbox.flush(userA, async () => { throw versionConflict; });
      expect(listGateCConflicts(userA)).toEqual([{ mutation, reason: "version-conflict", attemptedRowVersion: 1 }]);
      resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
      expect(repositoryOutbox.pending(userA)).toEqual([]);
      expect(listGateCConflicts(userA)).toEqual([]);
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
    const outbox = new GateCFinancialOutbox(new MemoryStorage());
    const original = edit(1);
    const successor = edit(2);
    outbox.enqueue(original);
    outbox.enqueue(successor);
    const execute = vi.fn(async () => badReceipt as GateCMutationResult);

    await expect(outbox.flush(userA, execute)).rejects.toThrow("valid server receipt");
    expect(execute).toHaveBeenCalledExactlyOnceWith(original);
    expect(outbox.pending(userA)).toEqual([original, successor]);
    expect(outbox.listGateCConflicts(userA)).toEqual([]);
  });

  it.each([
    "",
    "{bad JSON",
    '[{"userId":"wrong-user"}]',
    '{"version":2,"entries":[],"retiredMutationIds":[{}]}',
    '{"version":3,"entries":[],"retiredMutationIds":[]}'
  ])("leaves corrupt storage untouched and sends no request (%j)", async (raw) => {
    const storage = new MemoryStorage();
    storage.setItem(userAKey, raw);
    const outbox = new GateCFinancialOutbox(storage);
    const execute = vi.fn(async (request: QueuedGateCFinancialMutation) => receipt(request));
    expect(() => outbox.pending(userA)).toThrow(GateCFinancialOutboxStorageError);
    expect(() => outbox.enqueue(edit(1))).toThrow(GateCFinancialOutboxStorageError);
    await expect(outbox.flush(userA, execute)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(execute).not.toHaveBeenCalled();
    expect(storage.getItem(userAKey)).toBe(raw);
  });

  it("leaves the original v1 requests intact on a failed acknowledgement write and recovers by exact replay", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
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
    const reloaded = new GateCFinancialOutbox(storage);
    const retry = vi.fn(async (request: QueuedGateCFinancialMutation) =>
      request.parameters.p_client_mutation_id === changeId(1) ? replayed : receipt(request)
    );
    expect(await reloaded.flush(userA, retry)).toEqual([replayed, { ...receipt(successor), row_version: 3 }]);
    expect(retry.mock.calls[0][0]).toEqual(original);
    expect(retry.mock.calls[1][0].parameters).toEqual({ ...successor.parameters, p_expected_row_version: 2 });
    expect(reloaded.pending(userA)).toEqual([]);
  });

  it("leaves the journal intact on failed enqueue, quarantine, and resolution writes", async () => {
    const storage = new MemoryStorage();
    const outbox = new GateCFinancialOutbox(storage);
    const original = edit(1);
    storage.failNextWrite = true;
    expect(() => outbox.enqueue(original)).toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBeNull();
    outbox.enqueue(original);

    const beforeQuarantine = storage.getItem(userAKey);
    const execute = vi.fn(async () => { throw versionConflict; });
    storage.failNextWrite = true;
    await expect(outbox.flush(userA, execute)).rejects.toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBe(beforeQuarantine);
    expect(outbox.listGateCConflicts(userA)).toEqual([]);
    expect(execute).toHaveBeenCalledExactlyOnceWith(original);
    await outbox.flush(userA, execute);
    expect(execute.mock.calls).toHaveLength(2);
    expect(execute).toHaveBeenLastCalledWith(original);

    const beforeResolution = storage.getItem(userAKey);
    storage.failNextWrite = true;
    expect(() => outbox.resolveGateCConflict(userA, changeId(1), { action: "replace", mutation: edit(2, 3) }))
      .toThrow(GateCFinancialOutboxStorageError);
    expect(storage.getItem(userAKey)).toBe(beforeResolution);
    const reloaded = new GateCFinancialOutbox(storage);
    expect(reloaded.listGateCConflicts(userA)).toEqual([{
      mutation: original, reason: "version-conflict", attemptedRowVersion: 1
    }]);
    reloaded.resolveGateCConflict(userA, changeId(1), { action: "accept-remote" });
    expect(reloaded.pending(userA)).toEqual([]);
  });
});
