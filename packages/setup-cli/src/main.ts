// ket-setup entry point: the real terminal and docker (src/cli.ts holds the logic).
import { run } from "./cli.ts";
import { interrupted } from "./install.ts";
import { nodeTerm } from "./term.ts";
import { makeUi } from "./tui.ts";

async function main(): Promise<void> {
  const ui = makeUi(nodeTerm());
  process.on("SIGINT", () => {
    process.stdout.write(`\u001b[?25h\n${interrupted.hint === "" ? "" : `${interrupted.hint}\n`}`);
    process.exit(130);
  });
  const code = await run(process.argv.slice(2), ui, process.env);
  process.exit(code);
}

main();
