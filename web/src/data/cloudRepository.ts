import type { User } from "@supabase/supabase-js";
import { supabase } from "./supabaseClient";
import { defaultBudgetSettings } from "../domain/defaults";
import { monthlyBudget, uniqueTransactions } from "../domain/budgetMath";
import { localDateKey, localNoonISOString } from "../domain/dates";
import { amountFromMinorUnits, normalizedCurrencyCode } from "../domain/currency";
import { cloudSelectedBudgetStorageKey } from "./storage";
import { gateCFinancialWritesEnabled, gateCFinancialWritesReadOnlyMessage } from "./gateCRollout";
import {
  GateCFinancialOutbox,
  type GateCMutationParameters,
  type GateCMutationResult,
  type GateCOperation,
  type GateCRpcName,
  type QueuedGateCFinancialMutation
} from "./gateCFinancialOutbox";
import type {
  AppState,
  Budget,
  BudgetInvite,
  BudgetMember,
  BudgetSettings,
  BudgetTransaction,
  MemberRole,
  Settlement,
  TransactionSplit
} from "../domain/types";

type BudgetRow = {
  id: string;
  owner_user_id: string;
  name: string;
  created_at?: string;
  updated_at?: string;
};

type MembershipRow = {
  budget_id: string;
  user_id: string;
  role: "owner" | "member";
  status: "active" | "invited" | "pending";
};

type SettingsRow = {
  user_id: string;
  budget_id: string;
  monthly_budget: number | string;
  currency_code: string;
  appearance: "system" | "light" | "dark";
  category_budgets: Record<string, number> | null;
  category_emojis: Record<string, string> | null;
};

type MemberRow = {
  id: string;
  user_id: string;
  budget_id: string;
  display_name: string;
  email: string | null;
  initials: string;
  color: string;
  auth_user_id: string | null;
  role: "owner" | "member";
  invite_status: "active" | "invited" | "pending";
  joined_date: string | null;
  created_date: string;
};

type TransactionRow = {
  id: string;
  user_id: string;
  created_by_user_id?: string | null;
  budget_id: string;
  title: string;
  amount: number | string;
  amount_minor_units?: number | string | null;
  currency_code?: string | null;
  type: "income" | "expense";
  category: string;
  payment_method: "cash" | "card" | "paypal" | null;
  created_by_member_id: string;
  date: string;
  occurred_on?: string | null;
  row_version?: number | string | null;
  created_at: string;
  recurrence_rule: string | null;
  splits: Array<{ id: string; member_id?: string; memberId?: string; amount: number | string }> | null;
  splits_minor_units?: Array<{
    id: string;
    member_id?: string;
    memberId?: string;
    amount_minor_units: number | string;
    currency_code?: string | null;
  }> | null;
};

type SettlementRow = {
  id: string;
  user_id: string;
  created_by_user_id?: string | null;
  budget_id: string;
  from_member_id: string;
  to_member_id: string;
  amount: number | string;
  amount_minor_units?: number | string | null;
  currency_code?: string | null;
  date: string;
  occurred_on?: string | null;
  row_version?: number | string | null;
};

type InviteRow = {
  id: string;
  budget_id: string;
  invited_by_user_id: string;
  display_name: string;
  email: string;
  status: "pending" | "accepted" | "declined" | "cancelled";
  created_at: string;
};

const palette = ["#3B8FE2", "#E2572E", "#1FA37D", "#7B6EE6"];
const cloudPageSize = 1000;
const ensuredPersonalBudgets = new Map<string, Promise<void>>();
const gateCFinancialOutbox = new GateCFinancialOutbox();

export class GateCFinancialWritesDisabledError extends Error {
  constructor() {
    super(gateCFinancialWritesReadOnlyMessage);
    this.name = "GateCFinancialWritesDisabledError";
  }
}

function swiftISODate(value: string | Date = new Date()) {
  const date = value instanceof Date ? value : new Date(value);
  const safeDate = Number.isNaN(date.getTime()) ? new Date() : date;
  return safeDate.toISOString().replace(/\.\d{3}Z$/, "Z");
}

function requireSupabase() {
  if (!supabase) {
    throw new Error("Supabase is not configured for the web app.");
  }
  return supabase;
}

function requireGateCFinancialWrites() {
  if (!gateCFinancialWritesEnabled) {
    throw new GateCFinancialWritesDisabledError();
  }
}

function isRetriableMutationError(error: unknown) {
  if (!error || typeof error !== "object") return false;
  const candidate = error as { message?: string; status?: number; code?: string };
  if (candidate.status !== undefined && candidate.status >= 500) return true;
  const message = (candidate.message ?? "").toLowerCase();
  return candidate.code === "ECONNRESET" || message.includes("network") || message.includes("fetch") || message.includes("timeout");
}

/** Replays a logical operation once with its original UUID after a transport failure. */
export async function retryGateCMutation<T>(operation: () => Promise<T>): Promise<T> {
  let firstError: unknown;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      return await operation();
    } catch (error) {
      if (attempt === 1 || !isRetriableMutationError(error)) throw error;
      firstError = error;
    }
  }
  throw firstError;
}

function transactionMutationPayload(transaction: BudgetTransaction): Record<string, unknown> {
  const payload: Record<string, unknown> = {
    title: transaction.title,
    amount: transaction.amount,
    type: transaction.type,
    category: transaction.category,
    payment_method: transaction.paymentMethod ?? "",
    created_by_member_id: transaction.createdByMemberId,
    date: swiftISODate(transaction.date),
    occurred_on: localDateKey(new Date(transaction.date)),
    created_at: swiftISODate(transaction.createdAt),
    recurrence_rule: transaction.recurrenceRule ?? "",
    splits: transaction.splits.map((split) => ({
      id: split.id,
      member_id: split.memberId,
      amount: split.amount
    }))
  };
  if (transaction.amountMinorUnits !== undefined && transaction.currencyCode) {
    payload.amount_minor_units = transaction.amountMinorUnits;
    payload.currency_code = transaction.currencyCode;
  }
  const exactSplits = transaction.amountMinorUnits !== undefined && transaction.currencyCode && transaction.splits.every((split) =>
    Number.isSafeInteger(split.amountMinorUnits) &&
    (split.currencyCode === undefined || split.currencyCode === transaction.currencyCode)
  )
    ? transaction.splits.map((split) => ({
        id: split.id,
        member_id: split.memberId,
        amount_minor_units: split.amountMinorUnits,
        currency_code: split.currencyCode ?? transaction.currencyCode
      }))
    : undefined;
  if (exactSplits) {
    payload.splits_minor_units = exactSplits;
  }
  return payload;
}

function settlementMutationPayload(settlement: Settlement): Record<string, unknown> {
  const payload: Record<string, unknown> = {
    from_member_id: settlement.fromMemberId,
    to_member_id: settlement.toMemberId,
    amount: settlement.amount,
    date: swiftISODate(settlement.date),
    occurred_on: localDateKey(new Date(settlement.date))
  };
  if (settlement.amountMinorUnits !== undefined && settlement.currencyCode) {
    payload.amount_minor_units = settlement.amountMinorUnits;
    payload.currency_code = settlement.currencyCode;
  }
  return payload;
}

async function invokeGateCMutation(
  rpcName: GateCRpcName,
  parameters: GateCMutationParameters
): Promise<GateCMutationResult> {
  const client = requireSupabase();
  return retryGateCMutation(async () => {
    const { data, error } = await client.rpc(rpcName, parameters);
    if (error) throw error;
    return data as GateCMutationResult;
  });
}

function queuedGateCMutation(
  userId: string,
  rpcName: GateCRpcName,
  parameters: GateCMutationParameters
): QueuedGateCFinancialMutation {
  if (!userId) {
    throw new Error("An authenticated user is required to queue a financial change.");
  }
  return { userId, rpcName, parameters, queuedAt: new Date().toISOString() };
}

async function flushGateCFinancialOutbox(userId: string) {
  requireGateCFinancialWrites();
  return gateCFinancialOutbox.flush(userId, (mutation) =>
    invokeGateCMutation(mutation.rpcName, mutation.parameters)
  );
}

async function enqueueAndFlushGateCFinancialMutation(mutation: QueuedGateCFinancialMutation) {
  await queueGateCFinancialMutation(mutation);
  const results = await flushGateCFinancialOutbox(mutation.userId);
  const result = results.slice().reverse().find((candidate) => candidate.record_id === mutation.parameters.p_record_id);
  if (!result) {
    throw new Error("Financial change was queued but did not receive a server receipt.");
  }
  return result;
}

/** Persists the exact request before any caller starts network activity. */
export async function queueGateCFinancialMutation(mutation: QueuedGateCFinancialMutation) {
  requireGateCFinancialWrites();
  return gateCFinancialOutbox.enqueue(mutation);
}

export function pendingGateCFinancialMutations(userId: string) {
  return gateCFinancialOutbox.pending(userId);
}

/** Rehydrates and serially replays this user's exact persisted Gate C requests. */
export async function replayGateCFinancialMutations(userId: string) {
  return flushGateCFinancialOutbox(userId);
}

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function normalizeCloudId(value: string): string {
  const trimmed = value.trim();
  return uuidPattern.test(trimmed) ? trimmed.toLowerCase() : value;
}

function normalizeOptionalCloudId(value?: string | null): string | undefined {
  if (value == null) return undefined;
  return normalizeCloudId(value);
}

function normalizeMember(member: BudgetMember): BudgetMember {
  return {
    ...member,
    id: normalizeCloudId(member.id),
    budgetId: normalizeCloudId(member.budgetId),
    authUserId: normalizeOptionalCloudId(member.authUserId)
  };
}

function normalizeAliasMap(aliases: Map<string, string>): Map<string, string> {
  const normalized = new Map<string, string>();
  for (const [key, value] of aliases.entries()) {
    normalized.set(normalizeCloudId(key), normalizeCloudId(value));
  }
  return normalized;
}

function normalizeIdSet(ids: Set<string>): Set<string> {
  return new Set(Array.from(ids, (id) => normalizeCloudId(id)));
}

function normalizeEmail(email?: string | null) {
  const normalized = email?.trim().toLowerCase() ?? "";
  return normalized || undefined;
}

function initialsFromName(name: string) {
  const parts = name.trim().split(/\s+/).filter(Boolean);
  if (parts.length >= 2) {
    return `${parts[0][0]}${parts[1][0]}`.toUpperCase();
  }
  return parts[0]?.[0]?.toUpperCase() ?? "?";
}

function safeName(user: User) {
  const emailPrefix = user.email?.split("@")[0] ?? "You";
  const name = (user.user_metadata?.display_name as string | undefined) ?? emailPrefix;
  return name.trim() || "You";
}

function mapBudget(row: BudgetRow): Budget {
  return {
    id: normalizeCloudId(row.id),
    ownerUserId: normalizeCloudId(row.owner_user_id),
    name: row.name,
    createdAt: row.created_at ?? swiftISODate(),
    updatedAt: row.updated_at ?? row.created_at ?? swiftISODate()
  };
}

function mapSettings(row: SettingsRow): BudgetSettings {
  const categoryBudgets = row.category_budgets ?? {};
  const legacyMonthlyBudget = Number(row.monthly_budget);
  return {
    budgetId: normalizeCloudId(row.budget_id),
    currencyCode: normalizedCurrencyCode(row.currency_code ?? "USD"),
    appearance: row.appearance ?? "system",
    categoryBudgets:
      Object.keys(categoryBudgets).length === 0 && legacyMonthlyBudget > 0
        ? { other: legacyMonthlyBudget }
        : categoryBudgets,
    categoryEmojis: row.category_emojis ?? {}
  };
}

export function mapMember(row: MemberRow): BudgetMember {
  return {
    id: normalizeCloudId(row.id),
    budgetId: normalizeCloudId(row.budget_id),
    displayName: row.display_name,
    email: row.email ?? undefined,
    initials: row.initials,
    color: row.color,
    authUserId: normalizeOptionalCloudId(row.auth_user_id),
    role: row.role,
    inviteStatus: row.invite_status,
    joinedDate: row.joined_date ?? undefined,
    createdDate: row.created_date
  };
}

function memberRoleKey(budgetId: string, userId: string) {
  return `${normalizeCloudId(budgetId)}:${normalizeCloudId(userId)}`;
}

function memberIdentityKeys(member: BudgetMember) {
  const budgetId = normalizeCloudId(member.budgetId);
  const memberId = normalizeCloudId(member.id);
  const authUserId = normalizeOptionalCloudId(member.authUserId);
  const keys = [`id:${budgetId}:${memberId}`];
  const normalizedEmail = normalizeEmail(member.email);

  if (authUserId) {
    keys.push(`auth:${budgetId}:${authUserId}`);
  }
  if (normalizedEmail) {
    keys.push(`email:${budgetId}:${normalizedEmail}`);
  }

  return keys;
}

export function applyMembershipRoles(members: BudgetMember[], memberships: MembershipRow[]) {
  const rolesByBudgetUser = new Map<string, MemberRole>();

  memberships
    .filter((membership) => membership.status === "active")
    .forEach((membership) => {
      rolesByBudgetUser.set(memberRoleKey(membership.budget_id, membership.user_id), membership.role);
    });

  return members.map((rawMember) => {
    const member = normalizeMember(rawMember);
    const membershipRole = member.authUserId
      ? rolesByBudgetUser.get(memberRoleKey(member.budgetId, member.authUserId))
      : undefined;

    return membershipRole && membershipRole !== member.role
      ? { ...member, role: membershipRole }
      : member;
  });
}

function memberPreferenceScore(member: BudgetMember) {
  let score = 0;
  if (member.inviteStatus === "active") score += 100;
  if (member.authUserId) score += 80;
  if (usesDedicatedMemberId(member)) score += 60;
  if (member.joinedDate) score += 20;
  if (member.email) score += 10;
  if (member.role === "owner") score += 5;
  return score;
}

function usesDedicatedMemberId(member: BudgetMember) {
  const authUserId = normalizeOptionalCloudId(member.authUserId);
  return !!authUserId && normalizeCloudId(member.id) !== authUserId;
}

function representsSamePerson(left: BudgetMember, right: BudgetMember) {
  if (normalizeCloudId(left.budgetId) !== normalizeCloudId(right.budgetId)) return false;
  const leftId = normalizeCloudId(left.id);
  const rightId = normalizeCloudId(right.id);
  const leftAuthUserId = normalizeOptionalCloudId(left.authUserId);
  const rightAuthUserId = normalizeOptionalCloudId(right.authUserId);
  if (leftId === rightId) return true;
  if (leftAuthUserId && (leftAuthUserId === rightAuthUserId || leftAuthUserId === rightId)) return true;
  if (rightAuthUserId && rightAuthUserId === leftId) return true;
  const leftEmail = normalizeEmail(left.email);
  const rightEmail = normalizeEmail(right.email);
  return !!leftEmail && leftEmail === rightEmail;
}

function preferredMember(members: BudgetMember[]) {
  return members.reduce<BudgetMember | undefined>((best, member) => {
    if (!best) return member;
    const bestScore = memberPreferenceScore(best);
    const memberScore = memberPreferenceScore(member);
    if (memberScore !== bestScore) {
      return memberScore > bestScore ? member : best;
    }
    if (usesDedicatedMemberId(member) !== usesDedicatedMemberId(best)) {
      return usesDedicatedMemberId(member) ? member : best;
    }
    return new Date(member.createdDate).getTime() < new Date(best.createdDate).getTime() ? member : best;
  }, undefined);
}

function mergeMemberIdentity(left: BudgetMember, right: BudgetMember): BudgetMember {
  const normalizedLeft = normalizeMember(left);
  const normalizedRight = normalizeMember(right);
  const preferred = preferredMember([normalizedLeft, normalizedRight]) ?? normalizedLeft;
  const fallback = preferred === normalizedLeft ? normalizedRight : normalizedLeft;

  return {
    ...preferred,
    displayName: preferred.displayName.trim() || fallback.displayName,
    email: normalizeEmail(preferred.email) ?? normalizeEmail(fallback.email),
    initials: preferred.initials || fallback.initials,
    color: preferred.color || fallback.color,
    authUserId: preferred.authUserId ?? fallback.authUserId,
    inviteStatus: preferred.inviteStatus === "active" || fallback.inviteStatus === "active" ? "active" : preferred.inviteStatus,
    joinedDate: preferred.joinedDate ?? fallback.joinedDate,
    createdDate: preferred.createdDate || fallback.createdDate
  };
}

export function deduplicateMembersForBudget(members: BudgetMember[]) {
  const membersByKey = new Map<string, BudgetMember>();
  const primaryKeyByKey = new Map<string, string>();

  for (const rawMember of members) {
    const member = normalizeMember(rawMember);
    const keys = memberIdentityKeys(member);
    const existingPrimaryKey = keys.map((key) => primaryKeyByKey.get(key)).find(Boolean);

    if (!existingPrimaryKey) {
      const primaryKey = keys[0];
      membersByKey.set(primaryKey, member);
      keys.forEach((key) => primaryKeyByKey.set(key, primaryKey));
      continue;
    }

    const existing = membersByKey.get(existingPrimaryKey);
    const merged = existing ? mergeMemberIdentity(existing, member) : member;
    const mergedKeys = Array.from(new Set([...keys, ...memberIdentityKeys(merged)]));
    membersByKey.set(existingPrimaryKey, merged);
    mergedKeys.forEach((key) => primaryKeyByKey.set(key, existingPrimaryKey));
  }

  return Array.from(membersByKey.values()).sort((left, right) => {
    if (left.role !== right.role) {
      return left.role === "owner" ? -1 : 1;
    }
    if (left.inviteStatus !== right.inviteStatus) {
      return left.inviteStatus === "active" ? -1 : 1;
    }
    return left.displayName.localeCompare(right.displayName);
  });
}

function memberAliasMap(members: BudgetMember[], canonicalMembers: BudgetMember[], userId: string, userEmail?: string | null) {
  const aliases = new Map<string, string>();
  const normalizedMembers = members.map(normalizeMember);
  const normalizedCanonicalMembers = canonicalMembers.map(normalizeMember);
  const normalizedUserId = normalizeCloudId(userId);

  for (const member of normalizedMembers) {
    const canonical = normalizedCanonicalMembers.find((candidate) => representsSamePerson(candidate, member));
    if (canonical && canonical.id !== member.id) {
      aliases.set(member.id, canonical.id);
    }
    if (member.authUserId) {
      aliases.set(member.authUserId, canonical?.id ?? member.id);
    }
  }

  const normalizedUserEmail = normalizeEmail(userEmail);
  const signedInCanonical = normalizedCanonicalMembers.find((member) => {
    if (member.id === normalizedUserId || member.authUserId === normalizedUserId) return true;
    return !!normalizedUserEmail && normalizeEmail(member.email) === normalizedUserEmail;
  });
  if (signedInCanonical && signedInCanonical.id !== normalizedUserId) {
    aliases.set(normalizedUserId, signedInCanonical.id);
  }

  return aliases;
}

function knownMemberIds(members: BudgetMember[], aliases: Map<string, string>) {
  return new Set([
    ...members.map((member) => normalizeCloudId(member.id)),
    ...Array.from(aliases.values(), (id) => normalizeCloudId(id))
  ]);
}

export function memberIdentityScopesByBudget(
  members: BudgetMember[],
  canonicalMembers: BudgetMember[],
  userId: string,
  userEmail?: string | null
) {
  const normalizedMembers = members.map(normalizeMember);
  const normalizedCanonicalMembers = canonicalMembers.map(normalizeMember);
  const budgetIds = Array.from(
    new Set([
      ...normalizedMembers.map((member) => member.budgetId),
      ...normalizedCanonicalMembers.map((member) => member.budgetId)
    ])
  );

  return new Map(budgetIds.map((budgetId) => {
    const scopedMembers = normalizedMembers.filter((member) => member.budgetId === budgetId);
    const scopedCanonicalMembers = normalizedCanonicalMembers.filter((member) => member.budgetId === budgetId);
    const aliases = memberAliasMap(scopedMembers, scopedCanonicalMembers, userId, userEmail);
    return [budgetId, { aliases, validMemberIds: knownMemberIds(scopedMembers, aliases) }] as const;
  }));
}

export function remapTransactionMembers(
  transaction: BudgetTransaction,
  aliases: Map<string, string>,
  validMemberIds = new Set<string>()
): BudgetTransaction {
  const normalizedAliases = normalizeAliasMap(aliases);
  const normalizedValidMemberIds = normalizeIdSet(validMemberIds);
  const normalizedCreatedByMemberId = normalizeCloudId(transaction.createdByMemberId);
  const normalizedUserId = normalizeCloudId(transaction.userId);
  const resolvedCreatedByMemberId = normalizedAliases.get(normalizedCreatedByMemberId) ?? normalizedCreatedByMemberId;
  const resolvedUserMemberId = normalizedAliases.get(normalizedUserId) ?? normalizedUserId;
  const createdByMemberId =
    normalizedValidMemberIds.size > 0 &&
    !normalizedValidMemberIds.has(resolvedCreatedByMemberId) &&
    normalizedValidMemberIds.has(resolvedUserMemberId)
      ? resolvedUserMemberId
      : resolvedCreatedByMemberId;

  return {
    ...transaction,
    id: normalizeCloudId(transaction.id),
    budgetId: normalizeCloudId(transaction.budgetId),
    userId: normalizedUserId,
    createdByUserId: normalizeOptionalCloudId(transaction.createdByUserId),
    createdByMemberId,
    splits: transaction.splits.map((split) => {
      const normalizedSplitMemberId = normalizeCloudId(split.memberId);
      return {
        ...split,
        id: normalizeCloudId(split.id),
        memberId: normalizedAliases.get(normalizedSplitMemberId) ?? normalizedSplitMemberId
      };
    })
  };
}

export function remapSettlementMembers(settlement: Settlement, aliases: Map<string, string>): Settlement {
  const normalizedAliases = normalizeAliasMap(aliases);
  const normalizedFromMemberId = normalizeCloudId(settlement.fromMemberId);
  const normalizedToMemberId = normalizeCloudId(settlement.toMemberId);
  return {
    ...settlement,
    id: normalizeCloudId(settlement.id),
    budgetId: normalizeCloudId(settlement.budgetId),
    userId: normalizeCloudId(settlement.userId),
    createdByUserId: normalizeOptionalCloudId(settlement.createdByUserId),
    fromMemberId: normalizedAliases.get(normalizedFromMemberId) ?? normalizedFromMemberId,
    toMemberId: normalizedAliases.get(normalizedToMemberId) ?? normalizedToMemberId
  };
}

function mapSplits(
  splits: TransactionRow["splits"],
  exactSplits: TransactionRow["splits_minor_units"],
  currencyCode?: string
): TransactionSplit[] {
  const normalizedExactSplits = (exactSplits ?? []).map((split) => ({
    id: normalizeCloudId(split.id),
    memberId: normalizeCloudId(split.member_id ?? split.memberId ?? ""),
    amount_minor_units: split.amount_minor_units,
    currency_code: split.currency_code
  }));
  const exactById = new Map<string, (typeof normalizedExactSplits)[number]>();
  for (const exact of normalizedExactSplits) {
    if (!exactById.has(exact.id)) {
      exactById.set(exact.id, exact);
    }
  }

  const normalizedLegacySplits = (splits ?? []).map((split) => ({
    id: normalizeCloudId(split.id),
    memberId: normalizeCloudId(split.member_id ?? split.memberId ?? ""),
    amount: split.amount
  }));
  const matchedExactIdsById = new Set(
    normalizedLegacySplits.filter((split) => exactById.has(split.id)).map((split) => split.id)
  );
  const unmatchedExactByMemberId = new Map<string, (typeof normalizedExactSplits)[number]>();
  for (const exact of normalizedExactSplits) {
    if (!matchedExactIdsById.has(exact.id) && exact.memberId && !unmatchedExactByMemberId.has(exact.memberId)) {
      unmatchedExactByMemberId.set(exact.memberId, exact);
    }
  }

  const seenSplitIds = new Set<string>();
  const consumedExactIds = new Set<string>();
  const mapped: TransactionSplit[] = [];

  for (const split of normalizedLegacySplits) {
    if (seenSplitIds.has(split.id)) {
      continue;
    }
    seenSplitIds.add(split.id);

    const exactBySplitId = exactById.get(split.id);
    const fallbackExact = !exactBySplitId && split.memberId ? unmatchedExactByMemberId.get(split.memberId) : undefined;
    const exact = exactBySplitId ?? (fallbackExact && !consumedExactIds.has(fallbackExact.id) ? fallbackExact : undefined);
    if (exact) {
      consumedExactIds.add(exact.id);
    }

    const parsedAmountMinor = exact == null ? undefined : Number(exact.amount_minor_units);
    const amountMinor = parsedAmountMinor !== undefined && Number.isSafeInteger(parsedAmountMinor) ? parsedAmountMinor : undefined;
    const splitCurrencyCode = (exact?.currency_code ?? currencyCode)?.trim().toUpperCase() || undefined;
    const legacyAmount = Number(split.amount);
    const exactFields = amountMinor !== undefined && amountMinor > 0 ? { amountMinorUnits: amountMinor } : {};
    const exactAmount = amountMinor !== undefined && amountMinor > 0 && splitCurrencyCode
      ? amountFromMinorUnits(amountMinor, splitCurrencyCode)
      : undefined;

    mapped.push({
      id: split.id,
      memberId: split.memberId || exact?.memberId || "",
      amount: exactAmount ?? legacyAmount,
      ...exactFields,
      ...(splitCurrencyCode ? { currencyCode: splitCurrencyCode } : {})
    });
  }

  const exactOnly: TransactionSplit[] = [];
  for (const exact of normalizedExactSplits) {
    if (consumedExactIds.has(exact.id) || seenSplitIds.has(exact.id)) {
      continue;
    }
    seenSplitIds.add(exact.id);

    const amountMinor = Number(exact.amount_minor_units);
    const splitCurrencyCode = (exact.currency_code ?? currencyCode)?.trim().toUpperCase() || undefined;
    exactOnly.push({
      id: exact.id,
      memberId: exact.memberId,
      amount: Number.isSafeInteger(amountMinor) && amountMinor > 0 && splitCurrencyCode
        ? amountFromMinorUnits(amountMinor, splitCurrencyCode)
        : 0,
      ...(Number.isSafeInteger(amountMinor) && amountMinor > 0 ? { amountMinorUnits: amountMinor } : {}),
      ...(splitCurrencyCode ? { currencyCode: splitCurrencyCode } : {})
    });
  }

  return [...mapped, ...exactOnly].filter((split) => split.memberId && split.amount > 0);
}

export function mapTransaction(row: TransactionRow): BudgetTransaction {
  const occurredOnDate = row.occurred_on ? localNoonISOString(row.occurred_on) : undefined;
  const currencyCode = row.currency_code?.trim().toUpperCase() || undefined;
  const parsedAmountMinorUnits = row.amount_minor_units == null ? undefined : Number(row.amount_minor_units);
  const exactAmount = currencyCode && parsedAmountMinorUnits !== undefined && Number.isSafeInteger(parsedAmountMinorUnits)
    ? amountFromMinorUnits(parsedAmountMinorUnits, currencyCode)
    : undefined;
  return {
    id: normalizeCloudId(row.id),
    budgetId: normalizeCloudId(row.budget_id),
    userId: normalizeCloudId(row.user_id),
    createdByUserId: normalizeOptionalCloudId(row.created_by_user_id),
    title: row.title,
    amount: exactAmount ?? Number(row.amount),
    amountMinorUnits: exactAmount === undefined ? undefined : parsedAmountMinorUnits,
    currencyCode,
    type: row.type,
    category: row.category,
    paymentMethod: row.payment_method ?? undefined,
    createdByMemberId: normalizeCloudId(row.created_by_member_id),
    date: occurredOnDate ?? row.date,
    createdAt: row.created_at,
    recurrenceRule: row.recurrence_rule ?? undefined,
    splits: mapSplits(row.splits, row.splits_minor_units, currencyCode),
    rowVersion: row.row_version == null ? undefined : Number(row.row_version)
  };
}

export function mapSettlement(row: SettlementRow): Settlement {
  const occurredOnDate = row.occurred_on ? localNoonISOString(row.occurred_on) : undefined;
  const currencyCode = row.currency_code?.trim().toUpperCase() || undefined;
  const parsedAmountMinorUnits = row.amount_minor_units == null ? undefined : Number(row.amount_minor_units);
  const exactAmount = currencyCode && parsedAmountMinorUnits !== undefined && Number.isSafeInteger(parsedAmountMinorUnits)
    ? amountFromMinorUnits(parsedAmountMinorUnits, currencyCode)
    : undefined;
  return {
    id: normalizeCloudId(row.id),
    budgetId: normalizeCloudId(row.budget_id),
    userId: normalizeCloudId(row.user_id),
    createdByUserId: normalizeOptionalCloudId(row.created_by_user_id),
    fromMemberId: normalizeCloudId(row.from_member_id),
    toMemberId: normalizeCloudId(row.to_member_id),
    amount: exactAmount ?? Number(row.amount),
    amountMinorUnits: exactAmount === undefined ? undefined : parsedAmountMinorUnits,
    currencyCode,
    date: occurredOnDate ?? row.date,
    rowVersion: row.row_version == null ? undefined : Number(row.row_version)
  };
}

function mapInvite(row: InviteRow): BudgetInvite {
  return {
    id: normalizeCloudId(row.id),
    budgetId: normalizeCloudId(row.budget_id),
    invitedByUserId: normalizeCloudId(row.invited_by_user_id),
    displayName: row.display_name,
    email: row.email,
    status: row.status,
    createdAt: row.created_at
  };
}

function settingsRow(settings: BudgetSettings, userId: string): SettingsRow {
  return {
    user_id: userId,
    budget_id: settings.budgetId,
    monthly_budget: monthlyBudget(settings),
    currency_code: settings.currencyCode,
    appearance: settings.appearance,
    category_budgets: settings.categoryBudgets,
    category_emojis: settings.categoryEmojis
  };
}

function memberRow(member: BudgetMember, userId: string): MemberRow {
  return {
    id: member.id,
    user_id: userId,
    budget_id: member.budgetId,
    display_name: member.displayName,
    email: member.email ?? null,
    initials: member.initials,
    color: member.color,
    auth_user_id: member.authUserId ?? null,
    role: member.role,
    invite_status: member.inviteStatus,
    joined_date: member.joinedDate ? swiftISODate(member.joinedDate) : null,
    created_date: swiftISODate(member.createdDate)
  };
}

export async function signInWithEmail(email: string, password: string) {
  const client = requireSupabase();
  const { data, error } = await client.auth.signInWithPassword({
    email: email.trim().toLowerCase(),
    password
  });
  if (error) throw error;
  return data.session;
}

export async function signUpWithEmail(email: string, password: string, displayName: string) {
  const client = requireSupabase();
  const { data, error } = await client.auth.signUp({
    email: email.trim().toLowerCase(),
    password,
    options: {
      data: {
        display_name: displayName.trim()
      }
    }
  });
  if (error) throw error;
  return data.session;
}

export async function signOut() {
  const client = requireSupabase();
  const { error } = await client.auth.signOut();
  if (error) throw error;
}

export async function ensurePersonalBudget(user: User) {
  const userId = normalizeCloudId(user.id);
  const existingEnsure = ensuredPersonalBudgets.get(userId);
  if (existingEnsure) {
    return existingEnsure;
  }

  const ensure = performEnsurePersonalBudget(user).catch((error) => {
    ensuredPersonalBudgets.delete(userId);
    throw error;
  });
  ensuredPersonalBudgets.set(userId, ensure);
  return ensure;
}

async function performEnsurePersonalBudget(user: User) {
  const client = requireSupabase();
  const now = swiftISODate();
  const userId = normalizeCloudId(user.id);
  const email = normalizeEmail(user.email);

  const budget: BudgetRow = {
    id: userId,
    owner_user_id: userId,
    name: "My Budget",
    created_at: now
  };
  const membership: MembershipRow = {
    budget_id: userId,
    user_id: userId,
    role: "owner",
    status: "active"
  };
  const ownerMember: MemberRow = {
    id: userId,
    user_id: userId,
    budget_id: userId,
    display_name: safeName(user),
    email: email ?? null,
    initials: initialsFromName(safeName(user)),
    color: palette[0],
    auth_user_id: userId,
    role: "owner",
    invite_status: "active",
    joined_date: now,
    created_date: now
  };

  const { error: budgetError } = await client
    .from("budgets")
    .upsert(budget, { onConflict: "id", ignoreDuplicates: true });
  if (budgetError) throw budgetError;

  const { error: membershipError } = await client
    .from("budget_memberships")
    .upsert(membership, { onConflict: "budget_id,user_id" });
  if (membershipError) throw membershipError;

  const { data: existingMembers, error: memberFetchError } = await client
    .from("budget_members")
    .select("id,auth_user_id,email")
    .eq("budget_id", userId);
  if (memberFetchError) throw memberFetchError;

  const hasProfile = (existingMembers ?? []).some((member) => {
    const row = member as { id: string; auth_user_id: string | null; email: string | null };
    return (
      normalizeCloudId(row.id) === userId ||
      normalizeOptionalCloudId(row.auth_user_id) === userId ||
      normalizeEmail(row.email) === email
    );
  });

  if (!hasProfile) {
    const { error: memberError } = await client.from("budget_members").upsert(ownerMember, { onConflict: "id" });
    if (memberError) throw memberError;
  }
}

export async function fetchCloudPages<Row>(
  fetchPage: (afterId?: string) => PromiseLike<{
    data: Row[] | null;
    error: unknown;
    count?: number | null;
    nextCursor?: string | null;
  }>
): Promise<Row[]> {
  const rows: Row[] = [];
  let cursor: string | undefined;
  while (true) {
    // Keyset paging prevents inserts/deletes before the cursor from shifting later pages.
    // This is not an atomic snapshot: rows inserted behind the cursor or deleted after
    // being fetched reconcile on the next sync; strict snapshots need a server RPC.
    const { data, error, count, nextCursor } = await fetchPage(cursor);
    if (error) throw error;
    if (count === undefined || count === null || !Number.isInteger(count) || count < 0) {
      throw new Error("Cloud data could not be read completely.");
    }
    const page = data ?? [];
    rows.push(...page);
    // PostgREST counts rows remaining after the cursor's filter, not the original table.
    // Exhaust the cursor so a short server page cannot be mistaken for EOF.
    if (page.length === 0) {
      if (count !== 0) throw new Error("Cloud data could not be read completely.");
      return rows;
    }
    if (count < page.length) throw new Error("Cloud data could not be read completely.");
    if (!nextCursor || nextCursor === cursor) {
      throw new Error("Cloud data could not be read completely.");
    }
    cursor = nextCursor;
  }
}

export function selectCloudBudgetId(
  userId: string,
  budgetIds: string[],
  preferredBudgetId?: string,
  savedBudgetId?: string
): string {
  const normalizedUserId = normalizeCloudId(userId);
  const normalizedBudgetIds = budgetIds.map(normalizeCloudId);
  const normalizedPreferredBudgetId = normalizeOptionalCloudId(preferredBudgetId);
  const normalizedSavedBudgetId = normalizeOptionalCloudId(savedBudgetId);
  const sharedBudgetIds = normalizedBudgetIds.filter((budgetId) => budgetId !== normalizedUserId);
  const requestedBudgetId = normalizedPreferredBudgetId && normalizedPreferredBudgetId !== normalizedUserId
    ? normalizedPreferredBudgetId
    : normalizedSavedBudgetId;

  return requestedBudgetId && normalizedBudgetIds.includes(requestedBudgetId)
    ? requestedBudgetId
    : sharedBudgetIds.length === 1
      ? sharedBudgetIds[0]
      : normalizedBudgetIds.includes(normalizedUserId)
        ? normalizedUserId
        : normalizedBudgetIds[0] ?? normalizedUserId;
}

export async function fetchCloudState(user: User, preferredBudgetId?: string): Promise<AppState> {
  const client = requireSupabase();
  const userId = normalizeCloudId(user.id);
  await ensurePersonalBudget(user);

  const { data: membershipData, error: membershipError } = await client
    .from("budget_memberships")
    .select()
    .eq("user_id", userId)
    .eq("status", "active");
  if (membershipError) throw membershipError;

  const memberships = (membershipData ?? []) as MembershipRow[];
  const budgetIds = Array.from(new Set([userId, ...memberships.map((membership) => normalizeCloudId(membership.budget_id))]));

  const [budgetsResult, settingsResult, membersResult, membershipsResult, transactionRows, settlementRows] = await Promise.all([
    client.from("budgets").select().in("id", budgetIds),
    client.from("budget_settings").select().in("budget_id", budgetIds),
    client.from("budget_members").select().in("budget_id", budgetIds),
    client.from("budget_memberships").select().in("budget_id", budgetIds).eq("status", "active"),
    fetchCloudPages<TransactionRow>(async (afterId) => {
      let query = client.from("budget_transactions").select("*", { count: "exact" }).in("budget_id", budgetIds);
      if (afterId) query = query.gt("id", afterId);
      const response = await query.order("id", { ascending: true }).limit(cloudPageSize);
      return { ...response, nextCursor: response.data?.[response.data.length - 1]?.id };
    }),
    fetchCloudPages<SettlementRow>(async (afterId) => {
      let query = client.from("budget_settlements").select("*", { count: "exact" }).in("budget_id", budgetIds);
      if (afterId) query = query.gt("id", afterId);
      const response = await query.order("id", { ascending: true }).limit(cloudPageSize);
      return { ...response, nextCursor: response.data?.[response.data.length - 1]?.id };
    })
  ]);

  if (budgetsResult.error) throw budgetsResult.error;
  if (settingsResult.error) throw settingsResult.error;
  if (membersResult.error) throw membersResult.error;
  if (membershipsResult.error) throw membershipsResult.error;
  // Paged financial reads throw from fetchCloudPages when any page fails.

  const budgetsById = new Map(((budgetsResult.data ?? []) as BudgetRow[]).map((row) => {
    const budget = mapBudget(row);
    return [budget.id, budget] as const;
  }));
  if (!budgetsById.has(userId)) {
    budgetsById.set(userId, {
      id: userId,
      ownerUserId: userId,
      name: "My Budget",
      createdAt: swiftISODate(),
      updatedAt: swiftISODate()
    });
  }

  const settingsRows = (settingsResult.data ?? []) as SettingsRow[];
  const settingsByBudgetId = Object.fromEntries(settingsRows.map((row) => {
    const settings = mapSettings(row);
    return [settings.budgetId, settings] as const;
  }));
  for (const budgetId of budgetIds) {
    if (!settingsByBudgetId[budgetId]) {
      settingsByBudgetId[budgetId] = defaultBudgetSettings(budgetId);
    }
  }

  const budgets = [...budgetsById.values()].sort((left, right) => {
    if (left.id === userId) return -1;
    if (right.id === userId) return 1;
    return left.name.localeCompare(right.name);
  });

  const savedBudgetId = typeof window === "undefined"
    ? undefined
    : window.localStorage.getItem(cloudSelectedBudgetStorageKey(userId)) ??
      window.localStorage.getItem(cloudSelectedBudgetStorageKey(user.id)) ??
      undefined;
  const currentBudgetId = selectCloudBudgetId(userId, budgetIds, preferredBudgetId, savedBudgetId);

  const cloudMembers = ((membersResult.data ?? []) as MemberRow[]).map(mapMember);
  const allMemberships = (membershipsResult.data ?? []) as MembershipRow[];
  const membersWithRoles = applyMembershipRoles(cloudMembers, allMemberships);
  const normalizedMembers = deduplicateMembersForBudget(membersWithRoles);
  const memberScopes = memberIdentityScopesByBudget(membersWithRoles, normalizedMembers, userId, user.email);

  const transactions = uniqueTransactions(
    transactionRows
      .map(mapTransaction)
      .map((transaction) => {
        const scope = memberScopes.get(transaction.budgetId);
        return scope
          ? remapTransactionMembers(transaction, scope.aliases, scope.validMemberIds)
          : transaction;
      })
  );

  return {
    budgets,
    currentBudgetId,
    currentUserId: userId,
    members: normalizedMembers,
    transactions,
    settlements: settlementRows.map(mapSettlement).map((settlement) => {
      const scope = memberScopes.get(settlement.budgetId);
      return scope ? remapSettlementMembers(settlement, scope.aliases) : settlement;
    }),
    settingsByBudgetId
  };
}

export async function upsertCloudSettings(settings: BudgetSettings, userId: string) {
  const client = requireSupabase();
  const { error } = await client.from("budget_settings").upsert(settingsRow(settings, userId), { onConflict: "budget_id" });
  if (error) throw error;
}

export async function upsertCloudMember(member: BudgetMember, userId: string) {
  const client = requireSupabase();
  const normalizedMember = normalizeMember(member);
  const normalizedUserId = normalizeCloudId(userId);
  const { data: existingData, error: fetchError } = await client
    .from("budget_members")
    .select()
    .eq("budget_id", normalizedMember.budgetId);
  if (fetchError) throw fetchError;

  const existingMembers = ((existingData ?? []) as MemberRow[]).map(mapMember);
  const canonicalMembers = deduplicateMembersForBudget([...existingMembers, normalizedMember]);
  const aliases = memberAliasMap([...existingMembers, normalizedMember], canonicalMembers, normalizedUserId);
  const canonicalId = aliases.get(normalizedMember.id);
  if (canonicalId && canonicalId !== normalizedMember.id) {
    return;
  }

  const { error } = await client.from("budget_members").upsert(memberRow(normalizedMember, normalizedUserId), { onConflict: "id" });
  if (error) throw error;
}

export async function createCloudSharedBudget(name: string, user: User): Promise<string> {
  const client = requireSupabase();
  await ensurePersonalBudget(user);

  const budgetId = crypto.randomUUID();
  const ownerMemberId = crypto.randomUUID();
  const now = swiftISODate();
  const budgetName = name.trim() || "Shared Budget";

  const { data: rpcBudgetId, error: rpcError } = await client.rpc("create_budget_household", {
    p_name: budgetName,
    p_budget_id: budgetId,
    p_owner_member_id: ownerMemberId
  });
  if (!rpcError) {
    return typeof rpcBudgetId === "string" ? rpcBudgetId : budgetId;
  }
  if (!isMissingFunctionError(rpcError, "create_budget_household")) {
    throw rpcError;
  }

  const budget: BudgetRow = {
    id: budgetId,
    owner_user_id: user.id,
    name: budgetName,
    created_at: now,
    updated_at: now
  };
  const membership: MembershipRow = {
    budget_id: budgetId,
    user_id: user.id,
    role: "owner",
    status: "active"
  };
  const ownerMember: MemberRow = {
    id: ownerMemberId,
    user_id: user.id,
    budget_id: budgetId,
    display_name: safeName(user),
    email: normalizeEmail(user.email) ?? null,
    initials: initialsFromName(safeName(user)),
    color: palette[0],
    auth_user_id: user.id,
    role: "owner",
    invite_status: "active",
    joined_date: now,
    created_date: now
  };

  const { error: budgetError } = await client.from("budgets").insert(budget);
  if (budgetError) throw budgetError;

  const { error: membershipError } = await client
    .from("budget_memberships")
    .upsert(membership, { onConflict: "budget_id,user_id" });
  if (membershipError) throw membershipError;

  const { error: memberError } = await client.from("budget_members").upsert(ownerMember, { onConflict: "id" });
  if (memberError) throw memberError;

  const { error: settingsError } = await client
    .from("budget_settings")
    .upsert(settingsRow(defaultBudgetSettings(budgetId), user.id), { onConflict: "budget_id" });
  if (settingsError) throw settingsError;

  return budgetId;
}

export async function createCloudInvite(member: BudgetMember, userId: string) {
  const client = requireSupabase();
  const normalizedEmail = normalizeEmail(member.email);
  await upsertCloudMember(member, userId);

  if (!normalizedEmail) {
    return;
  }

  const invite: InviteRow = {
    id: crypto.randomUUID(),
    budget_id: member.budgetId,
    invited_by_user_id: userId,
    display_name: member.displayName,
    email: normalizedEmail,
    status: "pending",
    created_at: swiftISODate()
  };

  const { error } = await client.from("budget_invites").upsert(invite, { onConflict: "budget_id,email" });
  if (error) throw error;
}

export async function upsertCloudTransaction(transaction: BudgetTransaction, _userId: string, mutationId = crypto.randomUUID()) {
  const result = await enqueueAndFlushGateCFinancialMutation(buildTransactionGateCMutation(transaction, _userId, mutationId));
  transaction.rowVersion = result.row_version;
}

export function buildTransactionGateCMutation(
  transaction: BudgetTransaction,
  userId: string,
  mutationId = crypto.randomUUID()
): QueuedGateCFinancialMutation {
  return queuedGateCMutation(userId, "mutate_budget_transaction", {
    p_budget_id: transaction.budgetId,
    p_record_id: transaction.id,
    p_expected_row_version: transaction.rowVersion ?? 0,
    p_client_mutation_id: mutationId,
    p_operation: transaction.rowVersion === undefined ? "insert" : "update",
    p_payload: transactionMutationPayload(transaction)
  });
}

export async function upsertCloudSettlement(settlement: Settlement, userId: string, mutationId = crypto.randomUUID()) {
  const result = await enqueueAndFlushGateCFinancialMutation(buildSettlementGateCMutation(settlement, userId, mutationId));
  settlement.rowVersion = result.row_version;
}

export function buildSettlementGateCMutation(
  settlement: Settlement,
  userId: string,
  mutationId = crypto.randomUUID()
): QueuedGateCFinancialMutation {
  return queuedGateCMutation(userId, "mutate_budget_settlement", {
    p_budget_id: settlement.budgetId,
    p_record_id: settlement.id,
    p_expected_row_version: settlement.rowVersion ?? 0,
    p_client_mutation_id: mutationId,
    p_operation: settlement.rowVersion === undefined ? "insert" : "update",
    p_payload: settlementMutationPayload(settlement)
  });
}

export async function deleteCloudTransaction(transaction: BudgetTransaction, userId: string, mutationId = crypto.randomUUID()) {
  await enqueueAndFlushGateCFinancialMutation(buildTransactionDeleteGateCMutation(transaction, userId, mutationId));
}

export function buildTransactionDeleteGateCMutation(
  transaction: BudgetTransaction,
  userId: string,
  mutationId = crypto.randomUUID()
): QueuedGateCFinancialMutation {
  if (transaction.rowVersion === undefined) {
    throw new Error("Transaction is not ready to delete safely. Refresh cloud data and try again.");
  }
  return queuedGateCMutation(userId, "mutate_budget_transaction", {
    p_budget_id: transaction.budgetId,
    p_record_id: transaction.id,
    p_expected_row_version: transaction.rowVersion,
    p_client_mutation_id: mutationId,
    p_operation: "delete",
    p_payload: {}
  });
}

export async function deleteCloudSettlement(settlement: Settlement, userId: string, mutationId = crypto.randomUUID()) {
  await enqueueAndFlushGateCFinancialMutation(buildSettlementDeleteGateCMutation(settlement, userId, mutationId));
}

export function buildSettlementDeleteGateCMutation(
  settlement: Settlement,
  userId: string,
  mutationId = crypto.randomUUID()
): QueuedGateCFinancialMutation {
  if (settlement.rowVersion === undefined) {
    throw new Error("Settlement is not ready to delete safely. Refresh cloud data and try again.");
  }
  return queuedGateCMutation(userId, "mutate_budget_settlement", {
    p_budget_id: settlement.budgetId,
    p_record_id: settlement.id,
    p_expected_row_version: settlement.rowVersion,
    p_client_mutation_id: mutationId,
    p_operation: "delete",
    p_payload: {}
  });
}

export async function fetchPendingInvites(email: string): Promise<BudgetInvite[]> {
  const client = requireSupabase();
  const normalizedEmail = normalizeEmail(email);
  if (!normalizedEmail) {
    return [];
  }

  const { data, error } = await client
    .from("budget_invites")
    .select()
    .eq("email", normalizedEmail)
    .eq("status", "pending");
  if (error) throw error;
  return ((data ?? []) as InviteRow[]).map(mapInvite);
}

export async function acceptCloudInvite(invite: BudgetInvite, userId: string) {
  const client = requireSupabase();
  const now = swiftISODate();

  const { error: rpcError } = await client.rpc("accept_budget_invite", {
    p_invite_id: invite.id
  });
  if (!rpcError) {
    return;
  }
  if (!isMissingFunctionError(rpcError, "accept_budget_invite")) {
    throw rpcError;
  }

  const membership: MembershipRow = {
    budget_id: invite.budgetId,
    user_id: userId,
    role: "member",
    status: "active"
  };

  const { error: membershipError } = await client
    .from("budget_memberships")
    .upsert(membership, { onConflict: "budget_id,user_id" });
  if (membershipError) throw membershipError;

  const { error: memberError } = await client
    .from("budget_members")
    .update({
      auth_user_id: userId,
      invite_status: "active",
      joined_date: now
    })
    .eq("budget_id", invite.budgetId)
    .eq("email", invite.email.toLowerCase());
  if (memberError) throw memberError;

  const { error: inviteError } = await client
    .from("budget_invites")
    .update({
      status: "accepted",
      accepted_at: now,
      accepted_by_user_id: userId
    })
    .eq("id", invite.id);
  if (inviteError) throw inviteError;
}

function isMissingFunctionError(error: { code?: string; message?: string; details?: string }, functionName: string) {
  const message = `${error.message ?? ""} ${error.details ?? ""}`.toLowerCase();
  return (
    error.code === "PGRST202" ||
    error.code === "42883" ||
    (message.includes(functionName.toLowerCase()) && (message.includes("function") || message.includes("schema cache")))
  );
}
