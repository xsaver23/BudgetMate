import type { AppState, BudgetTransaction } from "./types";

// Compare values rather than object identity. Storage events rebuild unchanged objects.
export function editConflict(original: BudgetTransaction, latest: BudgetTransaction | undefined) {
  if (!latest) return "This transaction was deleted elsewhere. Close this form to see the latest activity.";
  const { splits, ...fields } = original;
  const { splits: currentSplits, ...current } = latest;
  if (
    (Object.keys({ ...fields, ...current }) as (keyof typeof fields)[]).some(key => fields[key] !== current[key]) ||
    splits.length !== currentSplits.length ||
    splits.some(split => {
      const match = currentSplits.find(item => item.id === split.id);
      return !match || match.memberId !== split.memberId || match.amount !== split.amount ||
        match.amountMinorUnits !== split.amountMinorUnits || match.currencyCode !== split.currencyCode;
    })
  ) return "This transaction changed elsewhere. Your draft was not saved. Reopen it to review the latest values.";
  return undefined;
}

// A refresh may finish after a selection in this tab or another one. A removed
// budget must never be reintroduced just because its selection is still cached.
export function withAccessibleSelection(state: AppState, selection: string | null): AppState {
  if (!selection || selection === state.currentBudgetId || !state.budgets.some(b => b.id === selection)) return state;
  return { ...state, currentBudgetId: selection };
}
