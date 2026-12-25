// Every destructive Op asks before it runs (DESIGN.md "Destructive actions", #616). The list is the server's own risk
// data (RISKY in ops.gen.ts); the dashboard's sources are read as text, so a new page that calls one on a bare click
// fails here. Ops without a page of their own run in the command palette's op runner, which asks for all of RISKY.
import { expect, test } from "vitest";
import { RISKY } from "@/lib/api/ops.gen";

const sources = Object.fromEntries(
  Object.entries(
    import.meta.glob(
      ["/src/**/*.{ts,tsx}", "!/src/test/**", "!/src/**/*.gen.ts", "!/src/messages/**"],
      {
        eager: true,
        query: "?raw",
        import: "default",
      },
    ),
  ).map(([path, text]) => [path.replace("/src/", ""), text as string]),
);

/** what sits beside a call that asks first: the dialog's handler, or an action menu entry with `confirm` (action-menu.tsx) */
const ASKS = /\bonConfirm\b|\bconfirm: \{/;
const NEAR = 900;

/** A risky call that does not ask, and why that is right. */
const NO_CONFIRM: Record<string, string> = {
  "components/annotations/actions.tsx annotations.delete": "undo toast: it is created again",
  "components/annotations/form.tsx annotations.delete":
    "the Undo of the toast that says the annotation was added",
  "components/git/refs.tsx git_branches.delete": "undo toast: the branch comes back at its commit",
  "routes/$org.$project.$env.settings.git.tsx git_branches.delete":
    "undo toast: the branch comes back at its commit",
  "components/ai-obs/dataset-tools.tsx ai_eval_datasets.delete":
    "cleanup of the half-filled copy a failed import made",
  "components/settings/restore-wizard.tsx restores.create":
    "the wizard's last step asks for the install's name",
  "components/railway/services.tsx railway_services.untrack":
    "a switch: turning it on again tracks the service, what was collected stays",
  "routes/$org.$project.$env.users.$userId.tsx users.merge":
    "a dialog of its own that asks for the other user's ID; Unmerge takes it back",
  "components/legal/countersign.tsx legal_envelopes.countersign":
    "a sheet of its own: the member sees the document, signs and agrees",
};

/** The harmless calls of an Op that is risky only with some input. */
const SAFE_CALL: Record<string, string> = {
  "components/users/user-panels.tsx dsr.create": 'type: "access"',
  // an erasure went to the dialog in the line before
  "routes/$org.$project.$env.compliance.requests.index.tsx dsr.create": "else create.mutate(input)",
};

/** Large and irreversible: the name must be typed. */
const TYPED: Record<string, string> = {
  "keys.revoke": "components/keys/keys-manager.tsx",
  "ai_virtual_keys.revoke": "routes/$org.$project.$env.ai.keys.tsx",
  "ai_eval_datasets.delete": "routes/$org.$project.$env.ai.evals.datasets.$datasetId.tsx",
  "backups.delete": "components/settings/backups.tsx",
  "connectors.delete": "routes/$org.$project.$env.connectors.$connectorId.tsx",
  "dsr.create": "components/users/user-panels.tsx",
  "krm_monitors.delete": "components/nodes/node-page.tsx",
  "scripts.delete": "routes/$org.$project.$env.scripts.$scriptId.tsx",
  "secrets.delete": "routes/$org.$project.$env.secrets.tsx",
  "topics.delete": "routes/$org.$project.$env.messaging.preferences.tsx",
};

const uses = Object.keys(RISKY).flatMap((op) =>
  Object.entries(sources)
    .filter(([, text]) => text.includes(`"${op}"`))
    .map(([file, text]) => ({ op, file, text, key: `${file} ${op}` })),
);

/** Where `text` runs `op`: a mutation hook's calls, and direct `api.op` ones. */
function calls(text: string, op: string): number[] {
  const hooks = [...text.matchAll(/const (\w+) = use\w+(?:<[^>]*>)?\(\s*"([\w.]+)"/g)];
  const names = new Set(hooks.filter((m) => m[2] === op).map((m) => m[1]));
  const ran = [...names].flatMap((name) =>
    [...text.matchAll(new RegExp(`\\b${name}\\.mutate(?:Async)?\\b`, "g"))]
      // two components of a file may use one name: the nearest hook above the call is the one it runs
      .filter((m) => hooks.filter((h) => h[1] === name && h.index < m.index).at(-1)?.[2] === op),
  );
  const direct = text.matchAll(
    new RegExp(`\\.op(?:<[^>]*>)?\\(\\s*"${op.replace(".", "\\.")}"`, "g"),
  );
  return [...ran, ...direct].map((m) => m.index);
}

/** The call at `i` stands beside a confirmation, or in a function that one runs. */
function asks(text: string, i: number): boolean {
  if (ASKS.test(text.slice(Math.max(0, i - NEAR), i + NEAR))) return true;
  const fn = [
    ...text.slice(0, i).matchAll(/\bfunction (\w+)\(|\bconst (\w+) = (?:async )?\([^)]*\) =>/g),
  ].at(-1);
  const name = fn?.[1] ?? fn?.[2];
  return !!name && new RegExp(`onConfirm=\\{[^}]*\\b${name}\\b`).test(text);
}

test("every call of a destructive Op asks first", () => {
  expect(uses.length).toBeGreaterThan(60);
  const found = uses.map((u) => ({ ...u, at: calls(u.text, u.op) }));
  // a call written in a way `calls` cannot see would pass unchecked
  expect(found.reduce((n, u) => n + u.at.length, 0)).toBeGreaterThan(60);
  expect(
    found
      .filter((u) => !NO_CONFIRM[u.key])
      .flatMap((u) => u.at.filter((i) => !asks(u.text, i)).map((i) => ({ ...u, i })))
      .filter((u) => {
        const safe = SAFE_CALL[u.key];
        return !safe || !u.text.slice(u.i - 20, u.i + 100).includes(safe);
      })
      .map((u) => `${u.key} line ${u.text.slice(0, u.i).split("\n").length}`),
  ).toEqual([]);
  const known = new Set(uses.map((u) => u.key));
  expect(
    [...Object.keys(NO_CONFIRM), ...Object.keys(SAFE_CALL)].filter((k) => !known.has(k)),
  ).toEqual([]);
});

test("the check sees a bare call beside a guarded one", () => {
  const text = `const a = useOpMutation("x.delete");\nconst b = useOpMutation("y.delete");
    <ConfirmButton onConfirm={() => a.mutate({})} />${" ".repeat(NEAR)}<Button onClick={() => b.mutate({})} />`;
  expect(calls(text, "x.delete").map((i) => asks(text, i))).toEqual([true]);
  expect(calls(text, "y.delete").map((i) => asks(text, i))).toEqual([false]);
});

test("large irreversible actions ask for the typed name", () => {
  for (const [op, file] of Object.entries(TYPED)) {
    expect(sources[file], op).toContain(`"${op}"`);
    expect(sources[file], op).toMatch(/\btyped(=|:)/);
  }
});

test("the op runner asks for every risky Op", () => {
  const runner = sources["components/shell/op-runner.tsx"];
  expect(runner).toContain("RISKY[name]");
  expect(runner).toContain("<ConfirmDialog");
});

test("one dialog: nothing else renders its own alert dialog", () => {
  expect(
    Object.entries(sources)
      .filter(([file, text]) => !file.includes(".test.") && text.includes("<AlertDialogPopup"))
      .map(([file]) => file),
  ).toEqual(["components/ui/confirm-dialog.tsx"]);
});
