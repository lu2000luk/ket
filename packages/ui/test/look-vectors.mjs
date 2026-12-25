// Writes test/look-vectors.json: inputs of `derive` (src/look.ts) and their colors, which the server's port
// (`Ket.DataRequests.Theme`) must give too. Run it with node after a change of `derive`.
import { writeFileSync } from "node:fs";
import { derive } from "../src/look.ts";

const looks = [
  {},
  { accent: "#047857" },
  { accent: "#facc15", background: "#fffdf5" },
  { accent: "#7c3aed", background: "#0b1020", contrast: 10 },
  { accent: "#111111", background: "#111111", contrast: 80 },
  { accent: "#ff0044", background: "#e0f2fe", contrast: 0 },
  { accent: "#ffffff", background: "#808080", contrast: 100 },
];
const vectors = looks.map((look) => ({
  look,
  light: derive(look, false),
  dark: derive(look, true),
}));
writeFileSync(
  new URL("./look-vectors.json", import.meta.url),
  `${JSON.stringify(vectors, null, 2)}\n`,
);
