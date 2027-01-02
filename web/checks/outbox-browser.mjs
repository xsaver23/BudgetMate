// Exercise the actual storage engines in separate renderer contexts. Vitest's
// shared in-memory store cannot reproduce a stale localStorage cache.
import assert from "node:assert/strict";
import { chromium } from "playwright-core";
import { build } from "vite";

const bundle = await build({
  configFile: false,
  logLevel: "error",
  build: { write: false, lib: { entry: "src/data/gateCFinancialOutbox.ts", formats: ["es"] } }
});
const source = [bundle].flat().flatMap(b => b.output).find(file => file.isEntry).code;
const browser = await chromium.launch({ channel: "chrome", headless: true });
try {
  const context = await browser.newContext();
  const origin = "http://127.0.0.1:48831";
  // No real web server, session, backend or credentials.
  await context.route("**/*", route => {
    const url = route.request().url();
    if (url === origin + "/") return route.fulfill({ contentType: "text/html", body: "<title>Queue test</title>" });
    if (url === origin + "/queue.js") return route.fulfill({ contentType: "text/javascript", body: source });
    return route.abort();
  });
  async function tab() {
    const page = await context.newPage();
    await page.goto(origin);
    await page.evaluate(async () => {
      const { GateCFinancialOutbox } = await import("/queue.js");
      window.queue = new GateCFinancialOutbox();
      window.change = n => ({
        userId: "test", queuedAt: "2027-01-01T00:00:00Z", rpcName: "mutate_budget_transaction",
        parameters: {
          p_record_id: "record-" + n, p_client_mutation_id: "edit-" + n,
          p_operation: "insert", p_expected_row_version: 0, p_budget_id: "sample", p_payload: {}
        }
      });
    });
    return page;
  }

  const first = await tab();
  const key = "budgetmate.gate-c-financial-outbox.v1:test";
  await first.evaluate(key => localStorage.setItem(key, JSON.stringify([change(0)])), key);
  const second = await tab();
  await Promise.all([first, second].map((page, i) => page.evaluate(async i => {
    for (let n = 1 + i; n <= 48; n += 2) await queue.enqueue(change(n));
  }, i)));
  await first.close();
  await second.close();
  const reopened = await tab();
  const saved = await reopened.evaluate(async () =>
    (await queue.pending("test")).map(row => row.parameters.p_record_id));
  assert.deepEqual(saved.sort(), Array.from({ length: 49 }, (_, i) => "record-" + i).sort());
  console.log("Existing queue and 48 concurrent saves survived reopening.");

  await reopened.evaluate(async () => {
    const put = IDBObjectStore.prototype.put;
    try {
      IDBObjectStore.prototype.put = function () { this.transaction.abort(); };
      await queue.enqueue(change(49)).then(() => { throw Error("Aborted save reported success"); }, () => {});
    } finally {
      IDBObjectStore.prototype.put = put;
    }
  });
  assert.deepEqual(await reopened.evaluate(async () =>
    (await queue.pending("test")).map(row => row.parameters.p_record_id).sort()), saved);
  console.log("Aborted write left the prior journal intact.");

  const v2 = await reopened.evaluate(async key => {
    const mutation = { ...change(1), userId: "other" };
    const other = key.replace(":test", ":other");
    localStorage.setItem(other, JSON.stringify({
      version: 2, entries: [{ mutation, conflict: "already-exists" }], retiredMutationIds: ["edit-2"]
    }));
    const conflicts = await queue.listGateCConflicts("other");
    const retired = await queue.enqueue({ ...change(2), userId: "other" }).then(() => false, () => true);
    return [conflicts[0]?.reason, retired];
  }, key);
  assert.deepEqual(v2, ["already-exists", true]);

  async function rejectOldWriter(page) {
    return page.evaluate(async key => {
      const other = JSON.stringify([change(70)]);
      localStorage.setItem(key, other);
      const refused = await queue.enqueue(change(71)).then(() => false, () => true);
      return refused && localStorage.getItem(key) === other;
    }, key);
  }
  assert.equal(await rejectOldWriter(reopened), true);
  console.log("Migrated conflict and retired ID preserved. Diverging older write protected.");
} finally {
  await browser.close();
}
