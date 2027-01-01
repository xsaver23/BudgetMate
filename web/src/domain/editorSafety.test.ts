import { describe, expect, it } from "vitest";
import { createSeedState } from "../data/seedData";
import { editConflict, withAccessibleSelection } from "./editorSafety";

describe("open transaction editor", () => {
  const original = { ...createSeedState().transactions[0], amount: 50, rowVersion: 1 };
  it("blocks a stale form even if a new version would pass the server check", () => {
    expect(editConflict(original, { ...original, amount: 75, rowVersion: 2 })).toMatch(/changed/);
    expect(editConflict(original, { ...original, rowVersion: 2 })).toMatch(/changed/);
    expect(editConflict(original, undefined)).toMatch(/deleted/);
  });
  it("detects local-only edits, including nested splits, without object identity checks", () => {
    const local = { ...original, rowVersion: undefined, splits: [{ id: "1", memberId: "a", amount: 50 }] };
    expect(editConflict(local, JSON.parse(JSON.stringify(local)))).toBeUndefined();
    expect(editConflict(local, { ...local, amount: 75 })).toMatch(/changed/);
    expect(editConflict(local, { ...local, splits: [{ ...local.splits[0], memberId: "b" }] })).toMatch(/changed/);
  });
});

describe("budget selection during refresh", () => {
  it("keeps newer selections, including Personal, only while still accessible", () => {
    const response = createSeedState();
    response.budgets.push(...["shared-b", response.currentUserId].map(id => ({ ...response.budgets[0], id })));
    for (const selected of ["shared-b", response.currentUserId]) {
      expect(withAccessibleSelection(response, selected).currentBudgetId).toBe(selected);
    }
    expect(withAccessibleSelection(response, "revoked")).toBe(response);
    expect(withAccessibleSelection(response, null)).toBe(response);
  });
});
