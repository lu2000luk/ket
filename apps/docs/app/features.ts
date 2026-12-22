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

/** An "Open in" target (30 §10.4): the page's prompt is appended to `url`, URL-encoded. */
export interface OpenIn {
  name: string;
  url: string;
}

// Query parameters as of 2026-12 (#605): each prefills a new chat with `q`.
export const OPEN_IN: Record<string, OpenIn> = {
  chatgpt: { name: "ChatGPT", url: "https://chatgpt.com/?hints=search&q=" },
  claude: { name: "Claude", url: "https://claude.ai/new?q=" },
  perplexity: { name: "Perplexity", url: "https://www.perplexity.ai/search/new?q=" },
  grok: { name: "Grok", url: "https://grok.com/?q=" },
};

/** `DOCS_OPEN_IN`: a comma list of the names above or `Name=https://…?q=` entries; default ChatGPT and Claude.
 * Unknown names and non-https URLs are dropped. */
export function readOpenIn(raw: string | undefined): OpenIn[] {
  if (!raw?.trim()) return [OPEN_IN.chatgpt, OPEN_IN.claude];
  return raw.split(",").flatMap((entry) => {
    const e = entry.trim();
    const eq = e.indexOf("=");
    if (eq < 0) return OPEN_IN[e.toLowerCase()] ? [OPEN_IN[e.toLowerCase()]] : [];
    const name = e.slice(0, eq).trim();
    const url = e.slice(eq + 1).trim();
    return name && /^https:\/\/[^\s]+$/.test(url) ? [{ name, url }] : [];
  });
}

/** The prompt an "Open in" target gets: the twin's URL on a public site, else a request to paste the copied page. */
export function openInPrompt(mdUrl: string, title: string, isPublic: boolean): string {
  return isPublic
    ? `Read ${mdUrl} so I can ask questions about it.`
    : `I copied the Ket docs page "${title}" and will paste it in my next message. Answer my questions about it.`;
}

/** `DOCS_PUBLIC`: whether AI services can fetch the pages. Default off in the Docker image (behind an instance),
 * on for the static hosts' builds (`DOCS_TARGET` other than `docker`). */
export function readPublic(env: Record<string, string | undefined>): boolean {
  const raw = env.DOCS_PUBLIC?.trim().toLowerCase();
  if (raw && ON.has(raw)) return true;
  if (raw && OFF.has(raw)) return false;
  return (env.DOCS_TARGET ?? "docker") !== "docker";
}

/** The `_config.js` body: sets the config, the switch attributes, the `js` and `mac` classes and the theme before first paint
 * (a stored choice in `ket-docs:theme`, else the system preference; storage may throw, the page works without it). When boot.js does not load (a cached page from before a
 * deploy), the `js` class goes: the page then looks as it does without JavaScript, with nothing hidden. */
export function configScript(config: {
  features: Features;
  publicUrl: string;
  version: string;
  public?: boolean;
  openIn?: OpenIn[];
}): string {
  const json = JSON.stringify(config).replace(/</g, "\\u003c");
  return `(function(){var c=${json};window.__KET_DOCS__=c;var d=document.documentElement;d.classList.add("js");addEventListener("error",function(e){if(e.target.id==="boot")d.classList.remove("js")},true);if(/Mac|iPhone|iPad/.test(navigator.platform||navigator.userAgent))d.classList.add("mac");for(var k in c.features)d.setAttribute("data-f-"+k.replace(/_/g,"-"),c.features[k]?"on":"off");var t=null;try{t=localStorage.getItem("ket-docs:theme")}catch(e){}var m=false;try{m=matchMedia("(prefers-color-scheme: dark)").matches}catch(e){}d.classList.toggle("dark",t==="dark"||(t!=="light"&&m))})();\n`;
}
