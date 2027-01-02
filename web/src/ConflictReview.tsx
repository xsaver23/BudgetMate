import { useEffect, useRef, useState } from "react";
import type { AppState } from "./domain/types";
import type { GateCConflict, GateCConflictResolution } from "./data/gateCFinancialOutbox";
import { formatMoney } from "./domain/currency";

type Props = {
  state: AppState;
  conflicts: GateCConflict[];
  disabled: boolean;
  onResolve: (conflict: GateCConflict, decision: GateCConflictResolution) => Promise<void> | void;
};

export function ConflictReview({ state, conflicts, disabled, onResolve }: Props) {
  const [error, setError] = useState("");
  const [resolvingId, setResolvingId] = useState<string | null>(null);
  const resolvingRef = useRef(false);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  if (!conflicts.length) return null;
  const actionsDisabled = disabled || resolvingId !== null;
  return (
    <section className="rollout-notice conflict-list" aria-label="Sync conflicts" aria-busy={resolvingId !== null}>
      <strong>{conflicts.length === 1 ? "One change needs review" : `${conflicts.length} changes need review`}</strong>
      <p>Other records can still sync. Review these changes before replacing either copy.</p>
      {conflicts.map(conflict => {
        const { mutation } = conflict;
        const { p_client_mutation_id: id, p_budget_id: budgetId, p_record_id: recordId,
          p_payload: local, p_operation: action } = mutation.parameters;
        const transaction = mutation.rpcName === "mutate_budget_transaction";
        const budget = state.budgets.find(b => b.id === budgetId);
        const remote = (transaction ? state.transactions : state.settlements)
          .find(row => row.id === recordId && row.budgetId === budgetId);
        const version = remote?.rowVersion;
        const currency = state.settingsByBudgetId[budgetId]?.currencyCode ?? "USD";
        const member = (value: unknown) => state.members.find(m =>
          m.budgetId === budgetId && m.id === value)?.displayName ?? "Unknown member";
        const localTitle = transaction ? String(local.title ?? "Transaction") :
          `${member(local.from_member_id)} → ${member(local.to_member_id)}`;
        const cloudTitle = remote && ("title" in remote ? remote.title :
          `${member(remote.fromMemberId)} → ${member(remote.toMemberId)}`);
        const deleting = action === "delete";
        const isResolvingThis = resolvingId === id;
        async function decide(reapply: boolean) {
          if (disabled || resolvingRef.current || (reapply && (!version || !budget))) return;
          setError("");
          const warning = reapply
            ? deleting ? "Delete the reviewed cloud record?" : "Replace the reviewed cloud record with your saved change?"
            : "Discard this local change and keep the cloud state? Later changes remain available for review.";
          if (!window.confirm(warning)) return;
          const decision: GateCConflictResolution = !reapply
            ? { action: "accept-remote" }
            : {
                action: "replace",
                mutation: {
                  ...mutation, queuedAt: new Date().toISOString(),
                  parameters: {
                    ...mutation.parameters, p_operation: deleting ? "delete" : "update",
                    p_expected_row_version: version as number, p_client_mutation_id: crypto.randomUUID()
                  }
                }
              };
          resolvingRef.current = true;
          setResolvingId(id);
          try {
            await onResolve(conflict, decision);
          } catch (caught) {
            if (mountedRef.current) {
              setError(
                caught instanceof Error && caught.message
                  ? caught.message
                  : "Unable to record this decision. Refresh and check the latest values before trying again."
              );
            }
          } finally {
            resolvingRef.current = false;
            if (mountedRef.current) {
              setResolvingId(null);
            }
          }
        }
        return (
          <details className="conflict-review" key={id}>
            <summary>{budget?.name ?? "Unavailable budget"} · {deleting ? "Delete " : ""}{cloudTitle || localTitle}</summary>
            {conflict.reason === "permission-denied" && <p>This account cannot change this record.</p>}
            {conflict.reason === "member-unavailable" && <p>A member in this change is no longer available.</p>}
            {conflict.reason === "idempotency-mismatch" && <p>The server received a different change with the same ID.</p>}
            <p><b>My change</b> · {deleting ? "Delete this record" :
              `${localTitle} · ${formatMoney(Number(local.amount), String(local.currency_code ?? currency))} · ${String(local.occurred_on ?? local.date ?? "").slice(0, 10)}`}</p>
            <p><b>Cloud</b> · {remote ?
              `${cloudTitle} · ${formatMoney(remote.amount, remote.currencyCode ?? currency)} · ${remote.date.slice(0, 10)}` :
              "No current record available"}</p>
            <details>
              <summary>Compare all fields</summary>
              <pre>{JSON.stringify({ local: mutation.parameters, cloud: remote ?? null }, null, 2)}</pre>
            </details>
            <div className="conflict-actions">
              <button className="ghost-button" type="button" disabled={actionsDisabled} onClick={() => void decide(false)}>
                {isResolvingThis ? "Saving…" : "Keep cloud version"}
              </button>
              {!!version && !!budget && conflict.reason !== "permission-denied" && conflict.reason !== "member-unavailable" && (
                <button className="ghost-button" type="button" disabled={actionsDisabled} onClick={() => void decide(true)}>
                  {isResolvingThis ? "Saving…" : deleting ? "Delete cloud record" : "Apply my change"}
                </button>
              )}
            </div>
          </details>
        );
      })}
      {error && <p className="form-error" role="alert">{error}</p>}
    </section>
  );
}
