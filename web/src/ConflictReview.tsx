import { useState } from "react";
import type { AppState } from "./domain/types";
import type { GateCConflict, GateCConflictResolution } from "./data/gateCFinancialOutbox";
import { formatMoney } from "./domain/currency";

type Props = {
  state: AppState;
  conflicts: GateCConflict[];
  disabled: boolean;
  onResolve: (conflict: GateCConflict, decision: GateCConflictResolution) => void;
};

export function ConflictReview({ state, conflicts, disabled, onResolve }: Props) {
  const [error, setError] = useState("");
  if (!conflicts.length) return null;
  return (
    <section className="rollout-notice conflict-list" aria-label="Sync conflicts">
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
        function decide(reapply: boolean) {
          setError("");
          if (disabled || (reapply && (!version || !budget))) return;
          const warning = reapply
            ? deleting ? "Delete the reviewed cloud record?" : "Replace the reviewed cloud record with your saved change?"
            : "Discard this local change and keep the cloud state? Later changes remain available for review.";
          if (!window.confirm(warning)) return;
          try {
            if (!reapply) return onResolve(conflict, { action: "accept-remote" });
            if (!version) return;
            onResolve(conflict, {
              action: "replace",
              mutation: {
                ...mutation, queuedAt: new Date().toISOString(),
                parameters: {
                  ...mutation.parameters, p_operation: deleting ? "delete" : "update",
                  p_expected_row_version: version, p_client_mutation_id: crypto.randomUUID()
                }
              }
            });
          } catch {
            setError("Unable to record this decision. Refresh and check the latest values before trying again.");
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
              <button className="ghost-button" disabled={disabled} onClick={() => decide(false)}>Keep cloud version</button>
              {!!version && !!budget && conflict.reason !== "permission-denied" && conflict.reason !== "member-unavailable" && (
                <button className="ghost-button" disabled={disabled} onClick={() => decide(true)}>
                  {deleting ? "Delete cloud record" : "Apply my change"}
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
