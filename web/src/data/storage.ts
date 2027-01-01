import { createSeedState } from "./seedData";
import { defaultBudgetSettings } from "../domain/defaults";
import { uniqueTransactions } from "../domain/budgetMath";
import { amountFromMinorUnits, currencyOptions } from "../domain/currency";
import { parseMonthlyRecurrence } from "../domain/recurrence";
import type {
  AppState,
  Appearance,
  Budget,
  BudgetMember,
  BudgetSettings,
  BudgetTransaction,
  InviteStatus,
  MemberRole,
  PaymentMethod,
  Settlement,
  TransactionSplit,
  TransactionType
} from "../domain/types";

const baseStorageKey = "budgetmate-web-state-v1";
export const localStateStorageKey = `${baseStorageKey}:local`;
export const localImportRollbackStorageKey = `${baseStorageKey}:local-import-rollback`;

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const isoDatePattern = /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?$/i;
const validCurrencyCodes = new Set(currencyOptions.map((option) => option.code));
const validAppearances = new Set<Appearance>(["system", "light", "dark"]);
const validMemberRoles = new Set<MemberRole>(["owner", "member"]);
const validInviteStatuses = new Set<InviteStatus>(["active", "invited", "pending"]);
const validTransactionTypes = new Set<TransactionType>(["income", "expense"]);
const validPaymentMethods = new Set<PaymentMethod>(["cash", "card", "paypal"]);

export function cloudStateStorageKey(userId: string): string {
  return `${baseStorageKey}:cloud:${userId}`;
}

export function cloudSelectedBudgetStorageKey(userId: string): string {
  return `${baseStorageKey}:cloud-selected-budget:${userId}`;
}

function cloudUserIdForStorageKey(storageKey: string): string | undefined {
  const prefix = `${baseStorageKey}:cloud:`;
  if (!storageKey.startsWith(prefix)) return undefined;
  const userId = storageKey.slice(prefix.length);
  return userId && !userId.includes(":") ? userId : undefined;
}

export function loadCloudState(userId: string): AppState {
  const cached = loadState(cloudStateStorageKey(userId));
  if (cached.currentUserId === userId) {
    const selectionKey = cloudSelectedBudgetStorageKey(userId);
    const storedSelection = window.localStorage.getItem(selectionKey);
    // Migrate pre-selection caches without treating a brand-new account's
    // seed placeholder as a user choice.
    if (!storedSelection && cached.budgets.some((budget) => budget.id === cached.currentBudgetId)) {
      window.localStorage.setItem(selectionKey, cached.currentBudgetId);
    }
    const selectedBudgetId = storedSelection ?? cached.currentBudgetId;
    return selectedBudgetId && cached.budgets.some((budget) => budget.id === selectedBudgetId)
      ? { ...cached, currentBudgetId: selectedBudgetId }
      : cached;
  }

  const now = new Date().toISOString();
  return {
    budgets: [{ id: userId, ownerUserId: userId, name: "My Budget", createdAt: now, updatedAt: now }],
    currentBudgetId: userId,
    currentUserId: userId,
    members: [],
    transactions: [],
    settlements: [],
    settingsByBudgetId: { [userId]: defaultBudgetSettings(userId) }
  };
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return false;
  }
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function isNonEmptyString(value: unknown): value is string {
  return typeof value === "string" && value.trim().length > 0;
}

function isOptionalNonEmptyString(value: unknown): value is string | undefined {
  return value === undefined || isNonEmptyString(value);
}

function canonicalIdentityKey(value: string): string {
  const trimmed = value.trim();
  return uuidPattern.test(trimmed) ? trimmed.toLowerCase() : value;
}

function isValidDateString(value: unknown): value is string {
  if (typeof value !== "string") {
    return false;
  }
  const trimmed = value.trim();
  const match = isoDatePattern.exec(trimmed);
  if (!match) {
    return false;
  }
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const calendarCheck = new Date(Date.UTC(year, month - 1, day));
  if (
    calendarCheck.getUTCFullYear() !== year ||
    calendarCheck.getUTCMonth() !== month - 1 ||
    calendarCheck.getUTCDate() !== day
  ) {
    return false;
  }
  if (match[4] !== undefined) {
    const hour = Number(match[4]);
    const minute = Number(match[5]);
    const second = Number(match[6]);
    if (hour > 23 || minute > 59 || second > 59) {
      return false;
    }
  }
  return Number.isFinite(Date.parse(trimmed));
}

function isValidPositiveAmount(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value) && value > 0;
}

function isValidCurrencyCode(value: unknown): value is string {
  if (typeof value !== "string") {
    return false;
  }
  const normalized = value.trim().toUpperCase();
  return normalized.length === 3 && validCurrencyCodes.has(normalized);
}

function isValidPositiveMinorUnits(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0;
}

function isValidOptionalRowVersion(value: unknown): value is number | undefined {
  return value === undefined || (typeof value === "number" && Number.isSafeInteger(value) && value >= 0);
}

function exactAmountMatches(amount: number, amountMinorUnits: number, currencyCode: string): boolean {
  const expected = amountFromMinorUnits(amountMinorUnits, currencyCode);
  return Math.abs(expected - amount) <= 1e-6;
}

function isValidBudget(value: unknown): value is Budget {
  if (!isPlainObject(value)) {
    return false;
  }
  const { id, ownerUserId, name, createdAt, updatedAt } = value;
  return (
    isNonEmptyString(id) &&
    isNonEmptyString(ownerUserId) &&
    isNonEmptyString(name) &&
    isValidDateString(createdAt) &&
    isValidDateString(updatedAt)
  );
}

function isValidBudgetSettings(value: unknown, expectedBudgetId: string): value is BudgetSettings {
  if (!isPlainObject(value)) {
    return false;
  }
  const { budgetId, currencyCode, appearance, categoryBudgets, categoryEmojis } = value;
  if (
    !isNonEmptyString(budgetId) ||
    budgetId !== expectedBudgetId ||
    !isValidCurrencyCode(currencyCode) ||
    typeof appearance !== "string" ||
    !validAppearances.has(appearance as Appearance) ||
    !isPlainObject(categoryBudgets) ||
    !isPlainObject(categoryEmojis)
  ) {
    return false;
  }

  for (const [categoryKey, budgetAmount] of Object.entries(categoryBudgets)) {
    if (
      !isNonEmptyString(categoryKey) ||
      typeof budgetAmount !== "number" ||
      !Number.isFinite(budgetAmount) ||
      budgetAmount < 0
    ) {
      return false;
    }
  }

  for (const [categoryKey, emoji] of Object.entries(categoryEmojis)) {
    if (!isNonEmptyString(categoryKey) || !isNonEmptyString(emoji)) {
      return false;
    }
  }

  return true;
}

function isValidBudgetMember(value: unknown): value is BudgetMember {
  if (!isPlainObject(value)) {
    return false;
  }
  const {
    id,
    budgetId,
    displayName,
    email,
    initials,
    color,
    authUserId,
    role,
    inviteStatus,
    joinedDate,
    createdDate
  } = value;
  return (
    isNonEmptyString(id) &&
    isNonEmptyString(budgetId) &&
    isNonEmptyString(displayName) &&
    isOptionalNonEmptyString(email) &&
    isNonEmptyString(initials) &&
    isNonEmptyString(color) &&
    isOptionalNonEmptyString(authUserId) &&
    typeof role === "string" &&
    validMemberRoles.has(role as MemberRole) &&
    typeof inviteStatus === "string" &&
    validInviteStatuses.has(inviteStatus as InviteStatus) &&
    (joinedDate === undefined || isValidDateString(joinedDate)) &&
    isValidDateString(createdDate)
  );
}

function isValidTransactionSplit(
  value: unknown,
  budgetMemberIds: Set<string>,
  transactionCurrencyCode?: string
): value is TransactionSplit {
  if (!isPlainObject(value)) {
    return false;
  }
  const { id, memberId, amount, currencyCode, amountMinorUnits } = value;
  if (
    !isNonEmptyString(id) ||
    !isNonEmptyString(memberId) ||
    !budgetMemberIds.has(memberId) ||
    !isValidPositiveAmount(amount)
  ) {
    return false;
  }

  let splitCurrencyCode: string | undefined;
  if (currencyCode !== undefined) {
    if (!isValidCurrencyCode(currencyCode)) {
      return false;
    }
    splitCurrencyCode = currencyCode.trim().toUpperCase();
  }
  if (
    splitCurrencyCode !== undefined &&
    transactionCurrencyCode !== undefined &&
    splitCurrencyCode !== transactionCurrencyCode
  ) {
    return false;
  }

  const effectiveCurrencyCode = splitCurrencyCode ?? transactionCurrencyCode;
  if (amountMinorUnits !== undefined) {
    if (
      !isValidPositiveMinorUnits(amountMinorUnits) ||
      !effectiveCurrencyCode ||
      !exactAmountMatches(amount, amountMinorUnits, effectiveCurrencyCode)
    ) {
      return false;
    }
  }

  return true;
}

function isValidBudgetTransaction(
  value: unknown,
  memberIdsByBudget: Map<string, Set<string>>
): value is BudgetTransaction {
  if (!isPlainObject(value)) {
    return false;
  }
  const {
    id,
    budgetId,
    userId,
    createdByUserId,
    title,
    amount,
    type,
    category,
    paymentMethod,
    createdByMemberId,
    date,
    createdAt,
    recurrenceRule,
    rowVersion,
    splits,
    currencyCode,
    amountMinorUnits
  } = value;
  if (
    !isNonEmptyString(id) ||
    !isNonEmptyString(budgetId) ||
    !isNonEmptyString(userId) ||
    !isOptionalNonEmptyString(createdByUserId) ||
    !isNonEmptyString(title) ||
    !isValidPositiveAmount(amount) ||
    typeof type !== "string" ||
    !validTransactionTypes.has(type as TransactionType) ||
    !isNonEmptyString(category) ||
    !isNonEmptyString(createdByMemberId) ||
    !isValidDateString(date) ||
    !isValidDateString(createdAt) ||
    !isValidOptionalRowVersion(rowVersion) ||
    !Array.isArray(splits)
  ) {
    return false;
  }

  const budgetMemberIds = memberIdsByBudget.get(budgetId);
  if (!budgetMemberIds || !budgetMemberIds.has(createdByMemberId)) {
    return false;
  }

  if (
    paymentMethod !== undefined &&
    (typeof paymentMethod !== "string" || !validPaymentMethods.has(paymentMethod as PaymentMethod))
  ) {
    return false;
  }

  if (
    recurrenceRule !== undefined &&
    (typeof recurrenceRule !== "string" || parseMonthlyRecurrence(recurrenceRule) === undefined)
  ) {
    return false;
  }

  let txCurrencyCode: string | undefined;
  if (currencyCode !== undefined) {
    if (!isValidCurrencyCode(currencyCode)) {
      return false;
    }
    txCurrencyCode = currencyCode.trim().toUpperCase();
  }

  let txAmountMinorUnits: number | undefined;
  if (amountMinorUnits !== undefined) {
    if (
      !isValidPositiveMinorUnits(amountMinorUnits) ||
      !txCurrencyCode ||
      !exactAmountMatches(amount, amountMinorUnits, txCurrencyCode)
    ) {
      return false;
    }
    txAmountMinorUnits = amountMinorUnits;
  }

  if (type === "income" && splits.length > 0) {
    return false;
  }

  const seenSplitIds = new Set<string>();
  const seenSplitMemberIds = new Set<string>();
  const validatedSplits: TransactionSplit[] = [];

  for (const split of splits) {
    if (!isValidTransactionSplit(split, budgetMemberIds, txCurrencyCode)) {
      return false;
    }
    const canonicalSplitId = canonicalIdentityKey(split.id);
    const canonicalSplitMemberId = canonicalIdentityKey(split.memberId);
    if (seenSplitIds.has(canonicalSplitId) || seenSplitMemberIds.has(canonicalSplitMemberId)) {
      return false;
    }
    seenSplitIds.add(canonicalSplitId);
    seenSplitMemberIds.add(canonicalSplitMemberId);
    validatedSplits.push(split);
  }

  if (validatedSplits.length > 0) {
    const splitAmountSum = validatedSplits.reduce((sum, split) => sum + split.amount, 0);
    if (!Number.isFinite(splitAmountSum) || Math.abs(splitAmountSum - amount) > 1e-6) {
      return false;
    }
    if (
      txAmountMinorUnits !== undefined &&
      validatedSplits.every((split) => split.amountMinorUnits !== undefined)
    ) {
      const splitMinorSum = validatedSplits.reduce((sum, split) => sum + (split.amountMinorUnits as number), 0);
      if (splitMinorSum !== txAmountMinorUnits) {
        return false;
      }
    }
  }

  return true;
}

function isValidSettlement(
  value: unknown,
  memberIdsByBudget: Map<string, Set<string>>
): value is Settlement {
  if (!isPlainObject(value)) {
    return false;
  }
  const {
    id,
    budgetId,
    userId,
    createdByUserId,
    fromMemberId,
    toMemberId,
    amount,
    date,
    rowVersion,
    currencyCode,
    amountMinorUnits
  } = value;
  if (
    !isNonEmptyString(id) ||
    !isNonEmptyString(budgetId) ||
    !isNonEmptyString(userId) ||
    !isOptionalNonEmptyString(createdByUserId) ||
    !isNonEmptyString(fromMemberId) ||
    !isNonEmptyString(toMemberId) ||
    !isValidPositiveAmount(amount) ||
    !isValidDateString(date) ||
    !isValidOptionalRowVersion(rowVersion)
  ) {
    return false;
  }

  const budgetMemberIds = memberIdsByBudget.get(budgetId);
  if (
    !budgetMemberIds ||
    !budgetMemberIds.has(fromMemberId) ||
    !budgetMemberIds.has(toMemberId) ||
    canonicalIdentityKey(fromMemberId) === canonicalIdentityKey(toMemberId)
  ) {
    return false;
  }

  let settlementCurrencyCode: string | undefined;
  if (currencyCode !== undefined) {
    if (!isValidCurrencyCode(currencyCode)) {
      return false;
    }
    settlementCurrencyCode = currencyCode.trim().toUpperCase();
  }
  if (amountMinorUnits !== undefined) {
    if (
      !isValidPositiveMinorUnits(amountMinorUnits) ||
      !settlementCurrencyCode ||
      !exactAmountMatches(amount, amountMinorUnits, settlementCurrencyCode)
    ) {
      return false;
    }
  }

  return true;
}

function isValidImportedAppState(value: unknown): value is AppState {
  if (!isPlainObject(value)) {
    return false;
  }

  const {
    budgets,
    currentBudgetId,
    currentUserId,
    members,
    transactions,
    settlements,
    settingsByBudgetId
  } = value;

  if (
    !Array.isArray(budgets) ||
    budgets.length === 0 ||
    !isNonEmptyString(currentBudgetId) ||
    !isNonEmptyString(currentUserId) ||
    !Array.isArray(members) ||
    !Array.isArray(transactions) ||
    !Array.isArray(settlements) ||
    !isPlainObject(settingsByBudgetId)
  ) {
    return false;
  }

  const budgetIds = new Set<string>();
  const canonicalBudgetIds = new Set<string>();
  for (const budget of budgets) {
    if (!isValidBudget(budget)) {
      return false;
    }
    const canonicalBudgetId = canonicalIdentityKey(budget.id);
    if (canonicalBudgetIds.has(canonicalBudgetId)) {
      return false;
    }
    canonicalBudgetIds.add(canonicalBudgetId);
    budgetIds.add(budget.id);
  }

  if (!budgetIds.has(currentBudgetId)) {
    return false;
  }

  for (const [settingsBudgetId, settings] of Object.entries(settingsByBudgetId)) {
    if (!budgetIds.has(settingsBudgetId) || !isValidBudgetSettings(settings, settingsBudgetId)) {
      return false;
    }
  }
  for (const budgetId of budgetIds) {
    if (!Object.prototype.hasOwnProperty.call(settingsByBudgetId, budgetId)) {
      return false;
    }
  }

  const memberIdsByBudget = new Map<string, Set<string>>();
  const canonicalMemberIdsByBudget = new Map<string, Set<string>>();
  const authUserIdsByBudget = new Map<string, Set<string>>();
  const emailsByBudget = new Map<string, Set<string>>();
  const membersByBudget = new Map<string, BudgetMember[]>();

  for (const budgetId of budgetIds) {
    memberIdsByBudget.set(budgetId, new Set<string>());
    canonicalMemberIdsByBudget.set(budgetId, new Set<string>());
    authUserIdsByBudget.set(budgetId, new Set<string>());
    emailsByBudget.set(budgetId, new Set<string>());
    membersByBudget.set(budgetId, []);
  }

  for (const member of members) {
    if (!isValidBudgetMember(member)) {
      return false;
    }
    const budgetMemberIds = memberIdsByBudget.get(member.budgetId);
    const canonicalMemberIds = canonicalMemberIdsByBudget.get(member.budgetId);
    const authUserIds = authUserIdsByBudget.get(member.budgetId);
    const emails = emailsByBudget.get(member.budgetId);
    const scopedMembers = membersByBudget.get(member.budgetId);
    if (!budgetMemberIds || !canonicalMemberIds || !authUserIds || !emails || !scopedMembers) {
      return false;
    }

    const canonicalMemberId = canonicalIdentityKey(member.id);
    if (canonicalMemberIds.has(canonicalMemberId)) {
      return false;
    }
    canonicalMemberIds.add(canonicalMemberId);
    budgetMemberIds.add(member.id);

    if (member.authUserId !== undefined) {
      const canonicalAuthUserId = canonicalIdentityKey(member.authUserId);
      if (authUserIds.has(canonicalAuthUserId)) {
        return false;
      }
      authUserIds.add(canonicalAuthUserId);
    }

    if (member.email !== undefined) {
      const normalizedEmail = member.email.trim().toLowerCase();
      if (emails.has(normalizedEmail)) {
        return false;
      }
      emails.add(normalizedEmail);
    }

    scopedMembers.push(member);
  }

  for (const [budgetId, scopedMembers] of membersByBudget.entries()) {
    const canonicalMemberIds = canonicalMemberIdsByBudget.get(budgetId);
    if (!canonicalMemberIds) {
      return false;
    }
    for (const member of scopedMembers) {
      if (member.authUserId !== undefined) {
        const canonicalAuthUserId = canonicalIdentityKey(member.authUserId);
        const canonicalMemberId = canonicalIdentityKey(member.id);
        if (canonicalAuthUserId !== canonicalMemberId && canonicalMemberIds.has(canonicalAuthUserId)) {
          return false;
        }
      }
    }
  }

  const seenTransactionIds = new Set<string>();
  for (const transaction of transactions) {
    if (!isValidBudgetTransaction(transaction, memberIdsByBudget)) {
      return false;
    }
    const canonicalTransactionId = canonicalIdentityKey(transaction.id);
    if (seenTransactionIds.has(canonicalTransactionId)) {
      return false;
    }
    seenTransactionIds.add(canonicalTransactionId);
  }

  const seenSettlementIds = new Set<string>();
  for (const settlement of settlements) {
    if (!isValidSettlement(settlement, memberIdsByBudget)) {
      return false;
    }
    const canonicalSettlementId = canonicalIdentityKey(settlement.id);
    if (seenSettlementIds.has(canonicalSettlementId)) {
      return false;
    }
    seenSettlementIds.add(canonicalSettlementId);
  }

  return true;
}

function isAppState(value: unknown): value is AppState {
  if (!isPlainObject(value)) {
    return false;
  }

  const candidate = value as Partial<AppState>;
  return (
    Array.isArray(candidate.budgets) &&
    typeof candidate.currentBudgetId === "string" &&
    typeof candidate.currentUserId === "string" &&
    Array.isArray(candidate.members) &&
    Array.isArray(candidate.transactions) &&
    Array.isArray(candidate.settlements) &&
    isPlainObject(candidate.settingsByBudgetId)
  );
}

export function loadState(storageKey = localStateStorageKey): AppState {
  const rawState = window.localStorage.getItem(storageKey);
  if (!rawState) {
    return createSeedState();
  }

  try {
    const parsed = JSON.parse(rawState) as unknown;
    return isAppState(parsed) ? sanitizeState(parsed) : createSeedState();
  } catch {
    return createSeedState();
  }
}

export function saveState(state: AppState, storageKey = localStateStorageKey): void {
  const sanitized = sanitizeState(state);
  window.localStorage.setItem(storageKey, JSON.stringify(sanitized));
  const userId = cloudUserIdForStorageKey(storageKey);
  if (userId && sanitized.currentUserId === userId && sanitized.budgets.some((budget) => budget.id === sanitized.currentBudgetId)) {
    const selectionKey = cloudSelectedBudgetStorageKey(userId);
    const priorSelection = window.localStorage.getItem(selectionKey);
    if (sanitized.currentBudgetId !== userId || priorSelection !== null) {
      window.localStorage.setItem(selectionKey, sanitized.currentBudgetId);
    }
  }
}

export function clearState(storageKey: string): void {
  window.localStorage.removeItem(storageKey);
  const userId = cloudUserIdForStorageKey(storageKey);
  if (userId) window.localStorage.removeItem(cloudSelectedBudgetStorageKey(userId));
}

export function resetState(storageKey = localStateStorageKey): AppState {
  const nextState = createSeedState();
  saveState(nextState, storageKey);
  return nextState;
}

export function exportState(state: AppState): string {
  return JSON.stringify(sanitizeState(state), null, 2);
}

function requireLocalStorage(): Storage {
  if (typeof window === "undefined" || !window.localStorage) {
    throw new Error("Local storage is unavailable on this device.");
  }
  return window.localStorage;
}

export function importState(rawState: string): AppState | null {
  if (typeof rawState !== "string") {
    return null;
  }
  try {
    const parsed = JSON.parse(rawState) as unknown;
    if (!isValidImportedAppState(parsed)) {
      return null;
    }
    return sanitizeState(parsed);
  } catch {
    return null;
  }
}

export function commitLocalImport(nextState: AppState): void {
  if (!isValidImportedAppState(nextState)) {
    throw new Error("Import data is invalid and cannot replace the local ledger.");
  }

  const storage = requireLocalStorage();
  const serializedNext = JSON.stringify(sanitizeState(nextState));
  const previousLocalRaw = storage.getItem(localStateStorageKey);
  const previousRollbackRaw = storage.getItem(localImportRollbackStorageKey);

  if (previousLocalRaw !== null) {
    storage.setItem(localImportRollbackStorageKey, previousLocalRaw);
  }

  try {
    storage.setItem(localStateStorageKey, serializedNext);
  } catch (error) {
    if (previousLocalRaw !== null) {
      let localLedgerPreserved = false;
      try {
        if (storage.getItem(localStateStorageKey) === previousLocalRaw) {
          localLedgerPreserved = true;
        } else {
          storage.setItem(localStateStorageKey, previousLocalRaw);
          localLedgerPreserved = storage.getItem(localStateStorageKey) === previousLocalRaw;
        }
      } catch {
        localLedgerPreserved = false;
      }

      if (localLedgerPreserved) {
        try {
          if (previousRollbackRaw === null) {
            storage.removeItem(localImportRollbackStorageKey);
          } else {
            storage.setItem(localImportRollbackStorageKey, previousRollbackRaw);
          }
        } catch {
          // Preserve the original replacement failure; localStateStorageKey is intact.
        }
      }
    }
    throw error;
  }
}

export function appStatesEqual(left: AppState, right: AppState): boolean {
  return JSON.stringify(sanitizeState(left)) === JSON.stringify(sanitizeState(right));
}

function sanitizeState(state: AppState): AppState {
  return {
    ...state,
    transactions: uniqueTransactions(state.transactions)
  };
}
