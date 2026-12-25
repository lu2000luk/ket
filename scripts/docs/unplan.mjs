// Generated pages are for readers without docs/plan: drops the plan citations source comments carry, such as
// "(05 §8.4, OD-48)", "…; 12 §5)", ", OD-69: …" or "// 04 §15.3". Citations of other texts ("RFC 6749 §5.2") stay.
// The Elixir twin for Op descriptions is Ket.MCP.ReferenceData.unplan/1.
const ref = String.raw`(?:\d{2} §|§)[\d.]*\d[a-z]?(?: (?:level|idea) \d+)?|(?:OD|ADR|R)-\d+|#\d{3}`;
const cite = `(?:${ref})(?:[,;] (?:${ref}))*`;
const re = (s) => new RegExp(s, "g");

const rules = [
  [re(String.raw`[ \t]*// ${cite}(?=\r?\n|$)`), ""],
  [re(String.raw`(/\*\* |// )${cite}[:,] `), "$1"],
  [re(String.raw`\s*\(${cite}\)`), ""],
  [re(String.raw`\(${cite}(?:[:,;]| (?=\w)) ?`), "("],
  [re(String.raw`[,;]\s+${cite}(?=[;:)])`), ""],
];

export const unplan = (text) => rules.reduce((t, [r, to]) => t.replace(r, to), text);
