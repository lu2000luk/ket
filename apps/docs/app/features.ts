// Feature switches (30 §12.4): one list for every target. `_config.js` renders them into `window.__KET_DOCS__` and
// `data-f-<name>` on <html> before the body paints; CSS hides switched-off controls; server routes check the same.

export const FEATURES = {
  search: true,
  mcp: true,
  llms: true,
  markdown: true,
  copy: true,
  open_in: true,
  try_it: true,
  versions: true,
  edit: false,
  last_updated: true,
  bundles: true,
  feedback: false,
  analytics: false,
} as const;

export type Feature = keyof typeof FEATURES;
export type Features = Record<Feature, boolean>;

const ON = new Set(["1", "true", "on", "yes"]);
const OFF = new Set(["0", "false", "off", "no"]);

/** The switches from `DOCS_FEATURE_<NAME>` (on/off, true/false, 1/0); `edit` defaults on when `DOCS_EDIT_URL` is set
 * and `mcp` is always off on the `static` target (no server). An unreadable value keeps the default. */
export function readFeatures(env: Record<string, string | undefined>): Features {
  const out = {} as Features;
  for (const name of Object.keys(FEATURES) as Feature[]) {
    const raw = env[`DOCS_FEATURE_${name.toUpperCase()}`]?.trim().toLowerCase();
    const fallback = name === "edit" ? Boolean(env.DOCS_EDIT_URL) : FEATURES[name];
    out[name] = raw && ON.has(raw) ? true : raw && OFF.has(raw) ? false : fallback;
  }
  if (env.DOCS_TARGET === "static") out.mcp = false;
  return out;
}

/** The `_config.js` body: sets the config, the switch attributes, the `js` class and the theme before first paint
 * (a stored choice in `ket-docs:theme`, else the system preference; storage may throw, the page works without it). */
export function configScript(config: {
  features: Features;
  publicUrl: string;
  version: string;
}): string {
  const json = JSON.stringify(config).replace(/</g, "\\u003c");
  return `(function(){var c=${json};window.__KET_DOCS__=c;var d=document.documentElement;d.classList.add("js");for(var k in c.features)d.setAttribute("data-f-"+k.replace(/_/g,"-"),c.features[k]?"on":"off");var t=null;try{t=localStorage.getItem("ket-docs:theme")}catch(e){}var m=false;try{m=matchMedia("(prefers-color-scheme: dark)").matches}catch(e){}d.classList.toggle("dark",t==="dark"||(t!=="light"&&m))})();\n`;
}
