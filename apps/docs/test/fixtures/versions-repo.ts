// A git repository with three release lines built from the fixture site (30 §17 "versions manifest on a fixture git
// repo"): 1.0 (tag v1.0.0), 1.1 (tags v1.1.0 and v1.1.1), 1.2 (tag v1.2.0 plus a docs fix on branch release/1.2),
// and master one commit past v1.2.0. Commit dates are fixed. Also runnable for the e2e build:
//   node test/fixtures/versions-repo.ts <dir>
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const site = join(dirname(fileURLToPath(import.meta.url)), "site");

export const DATES = {
  "1.0": "2026-01-05T10:00:00Z",
  "1.1.0": "2026-03-02T10:00:00Z",
  "1.1": "2026-03-20T10:00:00Z",
  "1.2.0": "2026-06-01T10:00:00Z",
  "1.2": "2026-06-15T10:00:00Z",
  master: "2026-07-01T10:00:00Z",
};

export function makeVersionsRepo(dir: string): string {
  mkdirSync(dir, { recursive: true });
  let date = "";
  const git = (...args: string[]) =>
    execFileSync(
      "git",
      ["-C", dir, "-c", "user.name=docs", "-c", "user.email=docs@example.test", ...args],
      {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
        env: { ...process.env, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date },
      },
    );
  const write = (rel: string, text: string) => {
    mkdirSync(dirname(join(dir, rel)), { recursive: true });
    writeFileSync(join(dir, rel), text);
  };
  const commit = (at: string, msg: string) => {
    date = at;
    git("add", "-A");
    git("commit", "-q", "-m", msg);
  };

  git("init", "-q", "-b", "master");
  cpSync(join(site, "docs"), join(dir, "docs"), { recursive: true });
  cpSync(join(site, "deploy"), join(dir, "deploy"), { recursive: true });
  write("server/priv/openapi/ket.json", readFileSync(join(site, "openapi.json"), "utf8"));
  write("packages/script-types/hooks.json", readFileSync(join(site, "hooks.json"), "utf8"));
  // the checkout's try-it mock needs its reference data (a released line without it just gets no try-it)
  write("docs/reference/data/errors.json", '{"errors":[]}\n');
  write("docs/reference/data/mcp.json", '{"tools":[]}\n');
  // the docs bundle's release line (bundleVersion) comes from the server's version
  write(
    "server/mix.exs",
    'defmodule Ket.MixProject do\n  def project, do: [version: "1.0.0"]\nend\n',
  );
  write("server/lib/mix/tasks/ket.docs.gen.ex", "defmodule Mix.Tasks.Ket.Docs.Gen do\nend\n");
  write(
    "server/lib/ket/ops/flags/list.ex",
    'defmodule Ket.Ops.Flags.List do\n  use Ket.Op,\n    name: "flags.list",\n    summary: "List flags"\nend\n',
  );
  commit(DATES["1.0"], "1.0");
  git("tag", "v1.0.0");

  write("docs/guides/v11.md", "# New in one one\n\nThe 1.1 page.\n");
  commit(DATES["1.1.0"], "1.1");
  git("tag", "-a", "v1.1.0", "-m", "v1.1.0");
  write(
    "docs/guides/callouts.md",
    `${readFileSync(join(dir, "docs/guides/callouts.md"), "utf8")}\nPatched in 1.1.1.\n`,
  );
  commit(DATES["1.1"], "1.1.1");
  git("tag", "v1.1.1");

  write("docs/guides/v12.md", "# New in one two\n\nThe 1.2 page.\n");
  commit(DATES["1.2.0"], "1.2");
  git("tag", "v1.2.0");
  git("checkout", "-q", "-b", "release/1.2");
  write(
    "docs/guides/hosting/docker.md",
    `${readFileSync(join(dir, "docs/guides/hosting/docker.md"), "utf8")}\nFixed on the release branch.\n`,
  );
  commit(DATES["1.2"], "docs fix on 1.2");
  git("checkout", "-q", "master");

  write("docs/guides/next.md", "# Coming next\n\nOnly on master.\n");
  commit(DATES.master, "next");
  return dir;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const dir = process.argv[2];
  if (!dir) throw new Error("usage: node test/fixtures/versions-repo.ts <dir>");
  console.log(makeVersionsRepo(resolve(dir)));
}
