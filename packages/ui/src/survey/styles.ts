// The survey's Shadow DOM styles. Same variables as the feedback widget (`--ket-fb-*`), so the env's widget look
// (accent, background, contrast, radius, font) themes surveys too. Defaults meet WCAG 2.2 AA in both schemes.
export const SURVEY_CSS = `
:host{all:initial;--ket-fb-bg:#fff;--ket-fb-fg:#111827;--ket-fb-muted:#4b5563;--ket-fb-border:#6b7280;
--ket-fb-line:#e5e7eb;--ket-fb-accent:#1d4ed8;--ket-fb-accent-fg:#fff;--ket-fb-error:#b91c1c;
--ket-fb-radius:10px;--ket-fb-font:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;--ket-fb-z:2147483000}
:host([data-scheme=dark]){--ket-fb-bg:#111827;--ket-fb-fg:#f9fafb;--ket-fb-muted:#d1d5db;--ket-fb-border:#9ca3af;
--ket-fb-line:#374151;--ket-fb-accent:#93c5fd;--ket-fb-accent-fg:#111827;--ket-fb-error:#fca5a5}
@media (prefers-color-scheme:dark){:host([data-scheme=auto]){--ket-fb-bg:#111827;--ket-fb-fg:#f9fafb;
--ket-fb-muted:#d1d5db;--ket-fb-border:#9ca3af;--ket-fb-line:#374151;--ket-fb-accent:#93c5fd;--ket-fb-accent-fg:#111827;
--ket-fb-error:#fca5a5}}
*{box-sizing:border-box;font:inherit;color:inherit}
.card{font-family:var(--ket-fb-font);font-size:14px;line-height:1.45;color:var(--ket-fb-fg);background:var(--ket-fb-bg);
border:1px solid var(--ket-fb-line);border-radius:var(--ket-fb-radius);width:min(100%,380px);padding:16px 18px 14px;
position:relative}
.float{position:fixed;z-index:var(--ket-fb-z);bottom:var(--ket-fb-y,16px);right:var(--ket-fb-x,16px);
width:min(calc(100vw - 32px),380px);box-shadow:0 10px 32px rgb(0 0 0/.22);animation:in .18s cubic-bezier(.23,1,.32,1)}
.float.left{right:auto;left:var(--ket-fb-x,16px)}.float.top{bottom:auto;top:var(--ket-fb-y,16px)}
.inline{width:100%}
@keyframes in{from{opacity:0;transform:translateY(8px) scale(.98)}}
@media (prefers-reduced-motion:reduce){.float{animation:none}}
.bar{height:3px;border-radius:2px;background:var(--ket-fb-line);margin:0 0 14px;overflow:hidden}
.x+form .bar{margin-right:28px}
.bar>i{display:block;height:100%;background:var(--ket-fb-accent);transition:width .2s ease-out}
@media (prefers-reduced-motion:reduce){.bar>i{transition:none}}
.x{position:absolute;top:6px;right:6px;width:28px;height:28px;padding:0;border:0;border-radius:6px;background:none;
color:var(--ket-fb-muted);font-size:18px;line-height:1;cursor:pointer}
.x:hover{color:var(--ket-fb-fg);background:var(--ket-fb-line)}
h2{margin:0 0 4px;font-size:16px;font-weight:600;line-height:1.35;overflow-wrap:anywhere}
.req{color:var(--ket-fb-muted);font-weight:400}
p{margin:0 0 10px;color:var(--ket-fb-muted)}
fieldset{border:0;padding:0;margin:10px 0 0;min-width:0}
legend{position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0)}
.scale{display:flex;gap:4px}
.scale label{flex:1 1 0;min-width:0;position:relative}
.scale span{display:flex;align-items:center;justify-content:center;height:36px;border:1px solid var(--ket-fb-border);
border-radius:calc(var(--ket-fb-radius)*.6);cursor:pointer;font-variant-numeric:tabular-nums;font-weight:500}
.scale label:hover span{background:var(--ket-fb-line)}
.scale input{position:absolute;opacity:0;inset:0;margin:0;width:100%;height:100%;cursor:pointer}
.scale input:checked+span{background:var(--ket-fb-accent);border-color:var(--ket-fb-accent);color:var(--ket-fb-accent-fg)}
.scale input:focus-visible+span{outline:2px solid var(--ket-fb-accent);outline-offset:2px}
.stars span{border:0;font-size:24px;height:36px;color:var(--ket-fb-border)}
.stars label:hover span{background:none}
.stars input:checked+span{background:none;color:var(--ket-fb-accent)}
.stars span.on{color:var(--ket-fb-accent)}
.ends{display:flex;justify-content:space-between;gap:12px;margin-top:6px;font-size:12px;color:var(--ket-fb-muted)}
.opts{display:flex;flex-direction:column;gap:6px}
.opt{display:flex;align-items:center;gap:10px;padding:8px 10px;border:1px solid var(--ket-fb-border);
border-radius:calc(var(--ket-fb-radius)*.6);cursor:pointer;overflow-wrap:anywhere}
.opt:hover{background:var(--ket-fb-line)}
.opt:has(input:checked){border-color:var(--ket-fb-accent);box-shadow:inset 0 0 0 1px var(--ket-fb-accent)}
.opt input{margin:0;accent-color:var(--ket-fb-accent);flex:none}
textarea,input[type=text]{display:block;width:100%;padding:8px 10px;border:1px solid var(--ket-fb-border);
border-radius:calc(var(--ket-fb-radius)*.6);background:var(--ket-fb-bg);color:var(--ket-fb-fg)}
textarea{resize:vertical;min-height:84px}
input[type=text]{margin-top:6px}
.actions{display:flex;gap:8px;justify-content:flex-end;align-items:center;margin-top:14px}
.actions .grow{flex:1;font-size:12px;color:var(--ket-fb-muted)}
button{cursor:pointer;border-radius:calc(var(--ket-fb-radius)*.6);padding:7px 14px;border:1px solid var(--ket-fb-border);
background:var(--ket-fb-bg);color:var(--ket-fb-fg)}
button.primary{background:var(--ket-fb-accent);border-color:var(--ket-fb-accent);color:var(--ket-fb-accent-fg);font-weight:600}
button:disabled{opacity:.6;cursor:default}
:focus-visible{outline:2px solid var(--ket-fb-accent);outline-offset:2px}
.err{color:var(--ket-fb-error);font-weight:600;margin:8px 0 0}
.err:empty{display:none}
.done{padding:6px 0 2px}
[hidden]{display:none!important}
`;
