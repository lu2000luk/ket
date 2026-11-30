// The widget's Shadow DOM styles. Theme with CSS variables on the host (`theme` option or plain CSS on
// `[data-ket-feedback]`). Default colours meet WCAG 2.2 AA (text ≥ 4.5:1, controls ≥ 3:1) in both schemes.
export const CSS = `
:host{all:initial;--ket-fb-bg:#fff;--ket-fb-fg:#111827;--ket-fb-muted:#4b5563;--ket-fb-border:#6b7280;
--ket-fb-accent:#1d4ed8;--ket-fb-accent-fg:#fff;--ket-fb-error:#b91c1c;--ket-fb-backdrop:rgb(0 0 0/.45);
--ket-fb-radius:10px;--ket-fb-font:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;--ket-fb-z:2147483000}
:host([data-scheme=dark]){--ket-fb-bg:#111827;--ket-fb-fg:#f9fafb;--ket-fb-muted:#d1d5db;--ket-fb-border:#9ca3af;
--ket-fb-accent:#93c5fd;--ket-fb-accent-fg:#111827;--ket-fb-error:#fca5a5}
@media (prefers-color-scheme:dark){:host([data-scheme=auto]){--ket-fb-bg:#111827;--ket-fb-fg:#f9fafb;
--ket-fb-muted:#d1d5db;--ket-fb-border:#9ca3af;--ket-fb-accent:#93c5fd;--ket-fb-accent-fg:#111827;--ket-fb-error:#fca5a5}}
*{box-sizing:border-box;font:inherit;color:inherit}
.trigger,.backdrop,.panel{font-family:var(--ket-fb-font);font-size:14px;line-height:1.45;color:var(--ket-fb-fg)}
.trigger{position:fixed;z-index:var(--ket-fb-z);bottom:var(--ket-fb-y,16px);right:var(--ket-fb-x,16px);border:0;
border-radius:999px;padding:10px 16px;background:var(--ket-fb-accent);color:var(--ket-fb-accent-fg);font-weight:600;
cursor:pointer;box-shadow:0 4px 14px rgb(0 0 0/.2);display:inline-flex;align-items:center;gap:6px}
.trigger.sm{padding:6px 12px;font-size:13px}.trigger.lg{padding:13px 20px;font-size:16px}
.trigger[aria-label]{padding:10px;min-width:40px;justify-content:center}
.trigger.left{right:auto;left:var(--ket-fb-x,16px)}.trigger.top{bottom:auto;top:var(--ket-fb-y,16px)}
.backdrop{position:fixed;inset:0;z-index:var(--ket-fb-z);background:var(--ket-fb-backdrop);display:flex;
align-items:center;justify-content:center;padding:16px}
.panel{background:var(--ket-fb-bg);border-radius:var(--ket-fb-radius);width:min(100%,440px);max-height:100%;
overflow:auto;padding:20px;box-shadow:0 12px 40px rgb(0 0 0/.3);animation:in .16s ease-out}
@keyframes in{from{opacity:0;transform:translateY(6px) scale(.98)}}
@media (prefers-reduced-motion:reduce){.panel{animation:none}}
h2{margin:0 0 4px;font-size:17px;font-weight:650}
p{margin:0 0 12px;color:var(--ket-fb-muted)}
label,fieldset{display:block;margin:0 0 12px;border:0;padding:0}
legend,.lbl{display:block;font-weight:600;margin-bottom:4px}
select,textarea,input[type=email]{display:block;width:100%;padding:8px 10px;border:1px solid var(--ket-fb-border);
border-radius:calc(var(--ket-fb-radius)*.6);background:var(--ket-fb-bg);color:var(--ket-fb-fg)}
textarea{resize:vertical;min-height:96px}
.opts{display:flex;flex-wrap:wrap;gap:6px}
.opts label{margin:0;display:inline-flex;align-items:center;gap:6px;border:1px solid var(--ket-fb-border);
border-radius:999px;padding:4px 12px;cursor:pointer}
.opts input{position:absolute;opacity:0;width:1px;height:1px}
.opts label:has(input:checked){background:var(--ket-fb-accent);color:var(--ket-fb-accent-fg);border-color:var(--ket-fb-accent)}
.opts label:has(input:focus-visible){outline:2px solid var(--ket-fb-accent);outline-offset:2px}
.check{display:flex;gap:8px;align-items:flex-start}
.check input{margin-top:3px}
.shot img{display:block;max-width:100%;max-height:180px;border:1px solid var(--ket-fb-border);border-radius:6px;margin-bottom:6px}
.row,.actions,.tools{display:flex;gap:8px;flex-wrap:wrap}
.actions{justify-content:flex-end;margin-top:4px}
button{cursor:pointer;border-radius:calc(var(--ket-fb-radius)*.6);padding:7px 14px;border:1px solid var(--ket-fb-border);background:var(--ket-fb-bg);color:var(--ket-fb-fg)}
button.primary{background:var(--ket-fb-accent);border-color:var(--ket-fb-accent);color:var(--ket-fb-accent-fg);font-weight:600}
button[aria-pressed=true]{background:var(--ket-fb-fg);color:var(--ket-fb-bg)}
button:disabled{opacity:.6;cursor:default}
:focus-visible{outline:2px solid var(--ket-fb-accent);outline-offset:2px}
.err{color:var(--ket-fb-error);font-weight:600;margin:0 0 8px}
.err:empty{display:none}
.annot canvas{display:block;width:100%;height:auto;margin-top:8px;border:1px solid var(--ket-fb-border);
border-radius:6px;touch-action:none;cursor:crosshair}
.by{margin:12px 0 0;font-size:12px;text-align:center}
[hidden]{display:none!important}
`;
