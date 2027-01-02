import { transactJournal } from "./financialJournalStore";

export type GateCOperation = "insert" | "update" | "delete";
export type GateCRpcName = "mutate_budget_transaction" | "mutate_budget_settlement";

export type GateCMutationParameters = {
  p_budget_id: string;
  p_record_id: string;
  p_expected_row_version: number;
  p_client_mutation_id: string;
  p_operation: GateCOperation;
  p_payload: Record<string, unknown>;
};

export type QueuedGateCFinancialMutation = {
  userId: string;
  rpcName: GateCRpcName;
  parameters: GateCMutationParameters;
  queuedAt: string;
};

export type GateCMutationResult = {
  record_id: string;
  row_version: number;
  deleted: boolean;
  replayed: boolean;
};

const conflictReasons = [
  "version-conflict", "already-exists", "record-not-found", "remote-deleted", "predecessor-conflict",
  "idempotency-mismatch", "member-unavailable", "permission-denied"
] as const;

export type GateCConflictReason = (typeof conflictReasons)[number];

export type GateCConflict = {
  mutation: QueuedGateCFinancialMutation;
  reason: GateCConflictReason;
  /** The expected version sent to the server. Absent for successors held for review. */
  attemptedRowVersion?: number;
};

export type GateCConflictResolution =
  | { action: "accept-remote" }
  | { action: "replace"; mutation: QueuedGateCFinancialMutation };

export type GateCOutboxStorage = Pick<Storage, "getItem" | "setItem">;

export type GateCOutboxLock = {
  request<T>(name: string, callback: () => Promise<T> | T): Promise<T>;
};

export class GateCFinancialOutboxStorageError extends Error {
  constructor(message = "Financial changes could not be queued safely on this device.") {
    super(message);
    this.name = "GateCFinancialOutboxStorageError";
  }
}

type BrowserLockManager = {
  request<T>(
    name: string,
    options: { mode: "exclusive" },
    callback: (lock: unknown) => Promise<T> | T
  ): Promise<T>;
};

type JournalEntry = {
  mutation: QueuedGateCFinancialMutation;
  sendVersion?: number;
  conflict?: GateCConflictReason;
  reviewedReplacement?: true;
};

type Journal = {
  version: 2;
  entries: JournalEntry[];
  retiredMutationIds: string[];
};

const uuidPattern = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const inFlightByStorage = new WeakMap<GateCOutboxStorage, Map<string, Promise<GateCMutationResult[]>>>();
const coordinationUnavailableMessage =
  "Financial changes could not be coordinated safely across tabs on this device.";

function idKey(id: string) {
  // PostgreSQL treats both cases of a UUID as the same identity.
  return uuidPattern.test(id) ? id.toLowerCase() : id;
}

function mutationId(mutation: QueuedGateCFinancialMutation) {
  return idKey(mutation.parameters.p_client_mutation_id);
}

function recordKey({ userId, rpcName, parameters }: QueuedGateCFinancialMutation) {
  return JSON.stringify([userId, parameters.p_budget_id, rpcName, parameters.p_record_id].map(idKey));
}

function recordHeads(entries: JournalEntry[]) {
  const seen = new Set<string>();
  return entries.filter(({ mutation }) => {
    const key = recordKey(mutation);
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

function isObject(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function isNonemptyString(value: unknown): value is string {
  return typeof value === "string" && value.trim().length > 0;
}

function isRowVersion(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function isMutation(value: unknown, userId: string): value is QueuedGateCFinancialMutation {
  if (!isObject(value) || !isObject(value.parameters)) return false;
  const parameters = value.parameters;
  return isNonemptyString(userId) && value.userId === userId &&
    (value.rpcName === "mutate_budget_transaction" || value.rpcName === "mutate_budget_settlement") &&
    isNonemptyString(value.queuedAt) &&
    isNonemptyString(parameters.p_budget_id) &&
    isNonemptyString(parameters.p_record_id) &&
    isRowVersion(parameters.p_expected_row_version) &&
    isNonemptyString(parameters.p_client_mutation_id) &&
    (parameters.p_operation === "insert" || parameters.p_operation === "update" || parameters.p_operation === "delete") &&
    isObject(parameters.p_payload);
}

function isEntry(value: unknown, userId: string): value is JournalEntry {
  if (!isObject(value) || !isMutation(value.mutation, userId)) return false;
  const parameters = value.mutation.parameters;
  return (value.sendVersion === undefined ||
    (isRowVersion(value.sendVersion) && value.sendVersion > parameters.p_expected_row_version &&
      parameters.p_operation !== "insert" && value.reviewedReplacement === undefined)) &&
    (value.conflict === undefined || conflictReasons.some((reason) => reason === value.conflict)) &&
    (value.reviewedReplacement === undefined || value.reviewedReplacement === true);
}

function emptyJournal(): Journal {
  return { version: 2, entries: [], retiredMutationIds: [] };
}

function parseJournal(value: unknown, userId: string): Journal {
  if (Array.isArray(value) && value.every((item) => isMutation(item, userId))) {
    // The original array has neither quarantine state nor version adjustments.
    value = { ...emptyJournal(), entries: value.map((mutation) => ({ mutation })) };
  }
  if (isObject(value) && value.version === 2 &&
    Array.isArray(value.entries) && value.entries.every((entry) => isEntry(entry, userId)) &&
    Array.isArray(value.retiredMutationIds) && value.retiredMutationIds.every(isNonemptyString)) {
    const retiredMutationIds = value.retiredMutationIds.map(idKey);
    const ids = [...value.entries.map(({ mutation }) => mutationId(mutation)), ...retiredMutationIds];
    if (new Set(ids).size === ids.length) {
      return { version: 2, entries: value.entries, retiredMutationIds };
    }
  }
  throw new GateCFinancialOutboxStorageError("Queued financial changes on this device are invalid and were not sent.");
}

function defaultStorage(): GateCOutboxStorage {
  try {
    if (typeof window !== "undefined" && window.localStorage) return window.localStorage;
  } catch {
    // Access to localStorage itself can fail in restricted browser contexts.
  }
  throw new GateCFinancialOutboxStorageError();
}

function resolveBrowserLockManager(): BrowserLockManager | undefined {
  try {
    if (typeof window !== "undefined") {
      const windowLocks = (window as unknown as { navigator?: { locks?: BrowserLockManager } }).navigator?.locks;
      if (windowLocks && typeof windowLocks.request === "function") return windowLocks;
    }
  } catch {
    // Access to window.navigator.locks can fail in restricted browser contexts.
  }
  try {
    if (typeof navigator !== "undefined") {
      const globalLocks = (navigator as unknown as { locks?: BrowserLockManager }).locks;
      if (globalLocks && typeof globalLocks.request === "function") return globalLocks;
    }
  } catch {
    // Access to navigator.locks can fail in restricted browser contexts.
  }
  return undefined;
}

function defaultLock(): GateCOutboxLock {
  const locks = resolveBrowserLockManager();
  if (!locks) {
    throw new GateCFinancialOutboxStorageError(coordinationUnavailableMessage);
  }
  return {
    request<T>(name: string, callback: () => Promise<T> | T): Promise<T> {
      return locks.request(name, { mode: "exclusive" }, async (lock) => {
        if (!lock) {
          throw new GateCFinancialOutboxStorageError(coordinationUnavailableMessage);
        }
        return await callback();
      });
    }
  };
}

function serverConflict(error: unknown, { rpcName, parameters }: QueuedGateCFinancialMutation): GateCConflictReason | undefined {
  if (!isObject(error)) return undefined;
  const entity = rpcName === "mutate_budget_transaction" ? "transaction" : "settlement";
  const insert = parameters.p_operation === "insert";

  // These RPC rejections apply to the submitted record. Do not classify
  // generic authorization or database failures as a decision on a change.
  if (error.code === "P0001" && error.message === "idempotency_mismatch") return "idempotency-mismatch";
  if ((error.code === "42501" && error.message === "member_reference_forbidden") ||
      (error.code === "22023" && error.message === "invalid_member_reference")) return "member-unavailable";
  if (error.code === "42501" && (error.message === "The caller is not an active household member." ||
      error.message === `Only the authenticated creator or household owner can mutate this ${entity}.`)) {
    return "permission-denied";
  }
  if (!insert && (error.code === "PT409" || error.code === "40001") &&
    error.message === `The ${entity} changed on another device.`) {
    return "version-conflict";
  }
  if (insert && error.code === "23505" &&
    (error.message === `The ${entity} already exists.` ||
      error.message === `duplicate key value violates unique constraint "budget_${entity}s_pkey"`)) {
    return "already-exists";
  }
  if (error.code === "P0002") {
    if (error.message === "remote_deleted") return "remote-deleted";
    if (!insert && error.message === "record_not_found") return "record-not-found";
  }
  return undefined;
}

function expectedVersion(entry: JournalEntry) {
  return entry.sendVersion ?? entry.mutation.parameters.p_expected_row_version;
}

function isReceipt(value: unknown, entry: JournalEntry): value is GateCMutationResult {
  const request = entry.mutation.parameters;
  return isObject(value) &&
    typeof value.record_id === "string" && idKey(value.record_id) === idKey(request.p_record_id) &&
    isRowVersion(value.row_version) && value.row_version === expectedVersion(entry) + 1 &&
    value.deleted === (request.p_operation === "delete") &&
    typeof value.replayed === "boolean";
}

function acknowledge(entry: JournalEntry, successor: JournalEntry | undefined, result: GateCMutationResult) {
  if (!successor || successor.conflict || successor.sendVersion !== undefined ||
    entry.reviewedReplacement || result.deleted || successor.mutation.parameters.p_operation === "insert") return;

  const base = successor.mutation.parameters.p_expected_row_version;
  if (base === entry.mutation.parameters.p_expected_row_version || base === expectedVersion(entry)) {
    // Save this exact outgoing version with the queue before the first attempt.
    // Later retries must use it with the same mutation ID, even after reload.
    successor.sendVersion = result.row_version;
  }
}

/** User-scoped browser journal for idempotent RPC requests and explicit conflict review. */
export class GateCFinancialOutbox {
  constructor(
    private readonly configuredStorage?: GateCOutboxStorage,
    private readonly configuredLock?: GateCOutboxLock
  ) {}

  async enqueue(mutation: QueuedGateCFinancialMutation): Promise<QueuedGateCFinancialMutation> {
    const userId = mutation?.userId;
    if (!isMutation(mutation, userId)) {
      throw new GateCFinancialOutboxStorageError("This financial change is invalid.");
    }

    return this.withJournalLock(userId, (storage) => {
      const journal = this.load(userId, storage);
      const id = mutationId(mutation);
      const existing = journal.entries.find((entry) => mutationId(entry.mutation) === id)?.mutation;
      if (existing) {
        if (existing.rpcName !== mutation.rpcName ||
          JSON.stringify(existing.parameters) !== JSON.stringify(mutation.parameters)) {
          throw new GateCFinancialOutboxStorageError("A pending financial change has a conflicting mutation id.");
        }
        return existing;
      }
      if (journal.retiredMutationIds.includes(id)) {
        throw new GateCFinancialOutboxStorageError("This financial change uses a retired mutation id.");
      }

      journal.entries.push({ mutation });
      this.save(userId, journal, storage);
      return mutation;
    });
  }

  /** All unresolved original requests in journal order, including conflicts and held successors. */
  async pending(userId: string): Promise<QueuedGateCFinancialMutation[]> {
    return this.readJournal(userId).then(journal => journal.entries.map(({ mutation }) => mutation));
  }

  /** The first reviewable conflict per scoped record. Its successors remain visible through pending(). */
  listGateCConflicts(userId: string): Promise<GateCConflict[]> {
    return this.readJournal(userId).then(journal => recordHeads(journal.entries).flatMap((entry) => {
      if (!entry.conflict) return [];
      return [{
        mutation: entry.mutation,
        reason: entry.conflict,
        ...(entry.conflict === "predecessor-conflict" ? {} : { attemptedRowVersion: expectedVersion(entry) })
      }];
    }));
  }

  async resolveGateCConflict(userId: string, conflictMutationId: string, decision: GateCConflictResolution): Promise<void> {
    return this.withJournalLock(userId, (storage) => {
      const journal = this.load(userId, storage);
      const id = idKey(conflictMutationId);
      const entry = recordHeads(journal.entries).find(({ mutation, conflict }) => conflict && mutationId(mutation) === id);
      if (!entry) {
        throw new GateCFinancialOutboxStorageError("This financial conflict is no longer available for review.");
      }

      let replacement: JournalEntry | undefined;
      if (decision?.action === "replace") {
        const mutation = decision.mutation;
        if (!isMutation(mutation, userId) || recordKey(mutation) !== recordKey(entry.mutation) ||
          !uuidPattern.test(mutation.parameters.p_client_mutation_id) ||
          (mutation.parameters.p_operation === "insert") !== (mutation.parameters.p_expected_row_version === 0)) {
          throw new GateCFinancialOutboxStorageError("The reviewed change does not match this financial conflict.");
        }
        const newId = mutationId(mutation);
        if (journal.retiredMutationIds.includes(newId) ||
          journal.entries.some((candidate) => mutationId(candidate.mutation) === newId)) {
          throw new GateCFinancialOutboxStorageError("The reviewed change requires a fresh mutation id.");
        }
        replacement = { mutation, reviewedReplacement: true };
      } else if (decision?.action !== "accept-remote") {
        throw new GateCFinancialOutboxStorageError("This financial conflict decision is invalid.");
      }

      const index = journal.entries.indexOf(entry);
      const key = recordKey(entry.mutation);
      const successor = journal.entries.slice(index + 1).find(({ mutation }) => recordKey(mutation) === key);
      if (successor) {
        // A decision for this change does not approve the later intent.
        successor.conflict = "predecessor-conflict";
      }
      if (replacement) {
        journal.entries[index] = replacement;
      } else {
        journal.entries.splice(index, 1);
      }
      journal.retiredMutationIds.push(id);
      this.save(userId, journal, storage);
    });
  }

  /** Quarantines record conflicts and returns committed receipts. Other failures reject for retry. */
  async flush(
    userId: string,
    execute: (mutation: QueuedGateCFinancialMutation) => Promise<GateCMutationResult>
  ): Promise<GateCMutationResult[]> {
    const storage = this.storage();
    const scopeKey = idKey(userId);
    let inFlight = inFlightByStorage.get(storage);
    if (!inFlight) {
      inFlight = new Map();
      inFlightByStorage.set(storage, inFlight);
    }

    const afterPrevious = inFlight.get(scopeKey) ?? Promise.resolve([]);
    const run = afterPrevious.catch(() => []).then(() => this.drain(userId, execute));
    inFlight.set(scopeKey, run);
    try {
      return await run;
    } finally {
      if (inFlight.get(scopeKey) === run) inFlight.delete(scopeKey);
    }
  }

  private async drain(userId: string, execute: (mutation: QueuedGateCFinancialMutation) => Promise<GateCMutationResult>) {
    const results: GateCMutationResult[] = [];
    while (true) {
      const candidate = await this.withJournalLock(userId, (storage) => {
        const next = recordHeads(this.load(userId, storage).entries).find((entry) => !entry.conflict);
        if (!next) return undefined;
        const parameters = { ...next.mutation.parameters, p_expected_row_version: expectedVersion(next) };
        return {
          owner: JSON.stringify(next),
          key: recordKey(next.mutation),
          id: mutationId(next.mutation),
          request: { ...next.mutation, parameters }
        };
      });
      if (!candidate) return results;

      let outcome: { ok: true; receipt: GateCMutationResult } | { ok: false; error: unknown };
      try {
        outcome = { ok: true, receipt: await execute(candidate.request) };
      } catch (error) {
        outcome = { ok: false, error };
      }

      // Enqueue, review and other tabs can write while the RPC is outstanding.
      // Reacquire the journal lock and apply the outcome only if the entry still
      // owns this record's next update.
      const committed = await this.withJournalLock(userId, (storage) => {
        const journal = this.load(userId, storage);
        const entry = journal.entries.find(({ mutation }) => recordKey(mutation) === candidate.key);
        if (!entry || JSON.stringify(entry) !== candidate.owner) return undefined;
        if (!outcome.ok) {
          const conflict = serverConflict(outcome.error, entry.mutation);
          if (!conflict) throw outcome.error;
          entry.conflict = conflict;
          this.save(userId, journal, storage);
          return undefined;
        }
        const result = outcome.receipt;
        if (!isReceipt(result, entry)) {
          throw new Error("Financial change did not receive a valid server receipt.");
        }
        journal.entries.splice(journal.entries.indexOf(entry), 1);
        journal.retiredMutationIds.push(candidate.id);
        const successor = journal.entries.find(({ mutation }) => recordKey(mutation) === candidate.key);
        acknowledge(entry, successor, result);
        this.save(userId, journal, storage);
        return result;
      });
      if (committed) {
        results.push(committed);
      }
    }
  }

  private key(userId: string) {
    return `budgetmate.gate-c-financial-outbox.v1:${userId}`;
  }

  private lockName(userId: string) {
    return `budgetmate.gate-c-financial-outbox.v1:lock:${idKey(userId)}`;
  }

  private readJournal(userId: string): Promise<Journal> {
    return this.updateStore(userId, storage => this.load(userId, storage));
  }

  private async updateStore<T>(userId: string, operation: (storage: GateCOutboxStorage) => T): Promise<T> {
    const storage = this.storage();
    if (this.configuredStorage || typeof document === "undefined") return operation(storage);
    return transactJournal(this.key(userId), storage, operation);
  }

  private async withJournalLock<T>(userId: string, operation: (storage: GateCOutboxStorage) => T): Promise<T> {
    if (!isNonemptyString(userId)) {
      throw new GateCFinancialOutboxStorageError("This financial change is invalid.");
    }
    const lock = this.lock();
    let callbackRan = false;
    let callbackFailed = false;
    let callbackError: unknown;
    try {
      const result = await lock.request(this.lockName(userId), async () => {
        callbackRan = true;
        try {
          return await this.updateStore(userId, operation);
        } catch (error) {
          callbackFailed = true;
          callbackError = error;
          throw error;
        }
      });
      if (!callbackRan) {
        throw new GateCFinancialOutboxStorageError(coordinationUnavailableMessage);
      }
      return result;
    } catch (error) {
      if (callbackFailed) {
        throw callbackError;
      }
      if (error instanceof GateCFinancialOutboxStorageError) {
        throw error;
      }
      throw new GateCFinancialOutboxStorageError(coordinationUnavailableMessage);
    }
  }

  private load(userId: string, storage: GateCOutboxStorage): Journal {
    let raw: string | null;
    try {
      raw = storage.getItem(this.key(userId));
    } catch {
      throw new GateCFinancialOutboxStorageError();
    }
    if (raw === null) return emptyJournal();
    let parsed: unknown;
    try {
      parsed = JSON.parse(raw);
    } catch {
      throw new GateCFinancialOutboxStorageError("Queued financial changes on this device are invalid and were not sent.");
    }
    return parseJournal(parsed, userId);
  }

  private save(userId: string, journal: Journal, storage: GateCOutboxStorage) {
    try {
      storage.setItem(this.key(userId), JSON.stringify(journal));
    } catch {
      throw new GateCFinancialOutboxStorageError();
    }
  }

  private storage(): GateCOutboxStorage {
    return this.configuredStorage ?? defaultStorage();
  }

  private lock(): GateCOutboxLock {
    return this.configuredLock ?? defaultLock();
  }
}

const browserOutbox = new GateCFinancialOutbox();

export function listGateCConflicts(userId: string): Promise<GateCConflict[]> {
  return browserOutbox.listGateCConflicts(userId);
}

/**
 * Resolves the current journal entry locally. Supply a fresh UUID and the reviewed
 * expected version for a replacement. Replay remains under the caller's rollout gate.
 */
export async function resolveGateCConflict(
  userId: string,
  mutationId: string,
  decision: GateCConflictResolution
): Promise<void> {
  return browserOutbox.resolveGateCConflict(userId, mutationId, decision);
}
