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

/** the shared dialog, a wrapper around it, or an action menu entry with `confirm` (action-menu.tsx) */
const GUARD =
  /<(ConfirmDialog|SharedConfirm|ConfirmDelete|ConfirmButton|Confirm|EraseDialog)\b|\bconfirm: \{/;

/** A risky call that does not ask, and why that is right. */
const NO_CONFIRM: Record<string, string> = {
  "components/git/refs.tsx git_branches.delete": "undo toast: the branch comes back at its commit",
  "routes/$org.$project.$env.settings.git.tsx git_branches.delete":
    "undo toast: the branch comes back at its commit",
  "components/ai-obs/dataset-tools.tsx ai_eval_datasets.delete":
    "cleanup of the half-filled copy a failed import made",
  "components/settings/restore-wizard.tsx restores.create":
    "the wizard's last step asks for the install's name",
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

test("a page that calls a destructive Op asks through the shared dialog", () => {
  expect(uses.length).toBeGreaterThan(60);
  expect(uses.filter((u) => !GUARD.test(u.text) && !NO_CONFIRM[u.key]).map((u) => u.key)).toEqual(
    [],
  );
  const known = new Set(uses.map((u) => u.key));
  expect(Object.keys(NO_CONFIRM).filter((k) => !known.has(k))).toEqual([]);
});

test("no click handler runs a destructive mutation directly", () => {
  const bare = uses.flatMap(({ op, text, key }) => {
    if (NO_CONFIRM[key]) return [];
    const hooks = [...text.matchAll(/const (\w+) = use\w+(?:<[^>]*>)?\(\s*"([\w.]+)"/g)];
    const names = new Set(hooks.filter((m) => m[2] === op).map((m) => m[1]));
    return [...names].flatMap((name) =>
      [
        ...text.matchAll(
          new RegExp(
            `on(?:Click|Select|CheckedChange|Press)(=\\{|: )\\([^)]*\\) =>\\s*(?:\\{\\s*)?(?:void )?${name}\\.mutate`,
            "g",
          ),
        ),
      ]
        // two components of a file may use one name: the nearest hook above the call is the one it runs
        .filter((m) => hooks.filter((h) => h[1] === name && h.index < m.index).at(-1)?.[2] === op)
        // an export is the harmless half of dsr.create
        .filter((m) => !text.slice(m.index, m.index + 200).includes('type: "access"'))
        // a menu entry carries its `confirm` beside its onSelect
        .filter(
          (m) => m[1] !== ": " || !/confirm: \{/.test(text.slice(m.index - 700, m.index + 700)),
        )
        .map(() => `${key} (${name})`),
    );
  });
  expect(bare).toEqual([]);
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
      .filter(([, text]) => text.includes("<AlertDialogPopup"))
      .map(([file]) => file),
  ).toEqual(["components/ui/confirm-dialog.tsx"]);
});
