// localStorage can lag behind writes from another renderer even after a Web
// Lock changes owners. Read and update one account in one IndexedDB transaction.
// Only a change notification and a downgrade guard remain in localStorage.
const table = "journals";
const prefix = '{"version":3,"indexedDB":true,"revision":';
const unavailable = "BudgetMate could not open the financial queue. Keep this browser’s data and retry.";

function openDatabase(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open("budgetmate-financial-outbox", 1);
    request.onupgradeneeded = () => request.result.createObjectStore(table);
    request.onerror = () => reject(new Error(unavailable));
    request.onsuccess = () => resolve(request.result);
  });
}

export type JournalStore = Pick<Storage, "getItem" | "setItem">;

export async function transactJournal<T>(
  key: string, legacy: JournalStore, operation: (storage: JournalStore) => T
): Promise<T> {
  if (typeof indexedDB === "undefined") throw new Error(unavailable);
  const db = await openDatabase();
  try {
    return await new Promise<T>((resolve, reject) => {
      const tx = db.transaction(table, "readwrite", { durability: "strict" });
      const store = tx.objectStore(table);
      const read = store.get(key);
      let result: T;
      let changed = false;
      let prior: string | null;
      let problem: unknown;
      tx.onabort = () => reject(problem ?? new Error(unavailable));
      tx.oncomplete = () => {
        if (changed) {
          // Publish only after commit. A missed notification cannot undo the
          // durable write. Never replace a legacy writer's intervening edit.
          try {
            if (legacy.getItem(key) === prior) {
              legacy.setItem(key, prefix + JSON.stringify(crypto.randomUUID()) + "}");
            }
          } catch { /* The next refresh reads the database directly. */ }
        }
        resolve(result);
      };
      read.onsuccess = () => {
        try {
          prior = legacy.getItem(key);
          const migrated = prior?.startsWith(prefix);
          const row: { journal: string; imported?: string } | undefined = read.result;
          if (!row && migrated) throw new Error(unavailable);
          if (row && typeof row.journal !== "string") throw new Error(unavailable);
          // A previous build may still be open. Never overwrite a second,
          // different legacy queue. An interrupted migration can resume if
          // its input matches the snapshot recorded at the first commit.
          const legacyValue = migrated || prior === null ? undefined : prior;
          if (row && legacyValue !== undefined && row.imported !== legacyValue) {
            throw new Error("Another version changed the financial queue. Close older tabs and keep this browser’s data for recovery.");
          }
          let value: string | null = row ? row.journal : prior;
          const original = value;
          result = operation({
            getItem: () => value,
            setItem: (_, next) => { value = next; }
          });
          // The operation parses the old journal before any migration. Invalid
          // data aborts the transaction and leaves the original untouched.
          if (value !== null && (!row || value !== original || row.imported !== legacyValue)) {
            store.put({ journal: value, imported: legacyValue }, key);
          }
          changed = value !== null && (!row || value !== original || !migrated);
        } catch (error) {
          problem = error;
          try { tx.abort(); } catch { /* A failed storage request already aborted it. */ }
        }
      };
    });
  } finally {
    db.close();
  }
}
