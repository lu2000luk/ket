// The styles of a data request form (14 §16), shared by the hosted page (scripts/dsr.mjs writes them to
// server/priv/static/dsr/page.css, which the server inlines) and the widget's shadow root. The form's HTML comes from
// the server in both, so the two always look the same. Colors are `--ket-dsr-*`, derived per form by the server.

// the springs of styles/tokens.css (a test compares them)
export const SPRING_SNAPPY =
  "linear(0, 0.0305, 0.1056, 0.2057, 0.3164, 0.4278, 0.5332, 0.6288, 0.7125, 0.7836, 0.8424, 0.8899, 0.9273, 0.9558, 0.977, 0.9922, 1.0026, 1.0093, 1.0131, 1.0148, 1.0151, 1.0145, 1.0132, 1.0116, 1.0099, 1.0083, 1.0067, 1.0053, 1.0041, 1.003, 1.0022, 1.0015, 1)";
export const SPRING_GENTLE =
  "linear(0, 0.0357, 0.1183, 0.2215, 0.3294, 0.433, 0.5273, 0.6104, 0.6819, 0.7423, 0.7925, 0.8339, 0.8677, 0.895, 0.9171, 0.9347, 0.9487, 0.9598, 0.9686, 0.9755, 0.9809, 0.9852, 0.9885, 0.9911, 0.9931, 0.9947, 0.9959, 0.9968, 0.9976, 0.9981, 0.9986, 0.9989, 1)";

export const formCss = `
*,*::before,*::after{box-sizing:border-box}
.dsr{--r:var(--ket-dsr-radius,10px);--soft:color-mix(in srgb,var(--ket-dsr-fg) 5%,transparent);
--tint:color-mix(in srgb,var(--ket-dsr-accent) 9%,transparent);--ring:color-mix(in srgb,var(--ket-dsr-accent) 28%,transparent);
font:15px/1.5 var(--ket-dsr-font,ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif);
color:var(--ket-dsr-fg);-webkit-font-smoothing:antialiased;text-align:start;overflow-wrap:break-word}
.dsr :is(h1,h2,h3,h4,p,ul,ol,dl,dd,fieldset,legend){margin:0;padding:0;border:0;min-width:0}
.dsr :is(h1,.title){font-size:24px;line-height:1.25;font-weight:600;letter-spacing:-.018em;text-wrap:balance}
.dsr :is(h2,h3,h4){font-size:16px;line-height:1.35;font-weight:600;letter-spacing:-.006em}
.dsr a{color:var(--ket-dsr-link);text-underline-offset:3px;text-decoration-thickness:1px;border-radius:3px}
.dsr code{font:.9em ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;background:var(--soft);border-radius:4px;padding:1px 4px}
.dsr .logo{display:block;max-height:32px;max-width:180px;margin-bottom:20px}
.dsr .md{color:var(--ket-dsr-muted);text-wrap:pretty}
.dsr .md>*+*{margin-top:10px}.dsr .md :is(h2,h3,h4,strong){color:var(--ket-dsr-fg)}
.dsr .md :is(ul,ol){padding-inline-start:20px}.dsr .md li+li{margin-top:4px}
.dsr :is(h1,.title)+.md:not(.note){margin-top:8px}
.dsr form{display:grid;gap:22px;margin-top:26px}
.dsr .field{display:grid;gap:7px}
.dsr .field>:is(label,.legend),.dsr legend{font-size:14px;font-weight:550;letter-spacing:-.003em}
.dsr legend{margin-bottom:9px}
.dsr .opt{font-weight:400;color:var(--ket-dsr-muted)}
.dsr .hint{font-size:13.5px;color:var(--ket-dsr-muted);text-wrap:pretty}
.dsr .err{font-size:13.5px;color:var(--ket-dsr-error);text-wrap:pretty}
.dsr :where(input:not([type=radio],[type=checkbox],[type=file]),select,textarea){width:100%;min-height:40px;padding:8px 12px;
font:inherit;color:inherit;background:var(--ket-dsr-bg);border:1px solid var(--ket-dsr-border);border-radius:min(var(--r),12px);
outline:0;transition:border-color .12s,box-shadow .12s}
.dsr textarea{min-height:104px;resize:vertical;display:block}
.dsr select{appearance:none;padding-inline-end:36px;background-image:linear-gradient(45deg,transparent 50%,currentColor 50%),linear-gradient(-45deg,transparent 50%,currentColor 50%);
background-size:5px 5px;background-repeat:no-repeat;background-position:calc(100% - 19px) 55%,calc(100% - 14px) 55%}
.dsr:dir(rtl) select{background-position:14px 55%,19px 55%}
.dsr select option{background:var(--ket-dsr-bg);color:var(--ket-dsr-fg)}
.dsr :is(input,select,textarea):focus-visible{border-color:var(--ket-dsr-accent);box-shadow:0 0 0 3px var(--ring)}
.dsr :is(input,select,textarea)[aria-invalid=true]{border-color:var(--ket-dsr-error)}
.dsr :is(button,a):focus-visible{outline:2px solid var(--ket-dsr-accent);outline-offset:2px}
.dsr input:is([type=radio],[type=checkbox]){appearance:none;flex:none;width:18px;height:18px;margin:2px 0 0;background:var(--ket-dsr-bg);
border:1.5px solid var(--ket-dsr-border);border-radius:50%;outline:0;transition:border-color .12s,background-color .12s,box-shadow .12s}
.dsr input[type=checkbox]{border-radius:5px}
.dsr input:is([type=radio],[type=checkbox]):checked{border-color:var(--ket-dsr-accent);background:var(--ket-dsr-accent)}
.dsr input[type=radio]:checked{box-shadow:inset 0 0 0 3.5px var(--ket-dsr-bg)}
.dsr input[type=checkbox]:checked::after{content:"";display:block;width:5px;height:9px;margin:1px auto 0;border:solid var(--ket-dsr-accent-fg);border-width:0 2px 2px 0;transform:rotate(45deg)}
.dsr .choices{display:grid;border:1px solid var(--ket-dsr-line);border-radius:var(--r);overflow:clip}
.dsr .choice{display:flex;gap:11px;padding:11px 14px;cursor:pointer;transition:background-color .12s;-webkit-tap-highlight-color:transparent}
.dsr .choices .choice+.choice{border-top:1px solid var(--ket-dsr-line)}
.dsr .choice .hint{display:block;margin-top:1px}
.dsr .choices .choice:has(input:checked){background:var(--tint)}
.dsr .choices .choice:has(input:focus-visible){box-shadow:inset 0 0 0 2px var(--ket-dsr-accent)}
.dsr .check{padding:0}
.dsr .multi{display:grid;gap:9px}
@media (hover:hover){.dsr .choices .choice:hover:not(:has(input:checked)){background:var(--soft)}
.dsr :is(input:not([type=radio],[type=checkbox]),select,textarea):hover:not(:focus-visible,[aria-invalid=true]){border-color:var(--ket-dsr-muted)}}
.dsr input[type=file]{width:100%;font:inherit;font-size:14px;color:var(--ket-dsr-muted);padding:5px;border:1px dashed var(--ket-dsr-border);border-radius:min(var(--r),12px);outline:0}
.dsr input[type=file]::file-selector-button{font:inherit;font-weight:500;color:var(--ket-dsr-fg);background:var(--soft);border:0;border-radius:calc(min(var(--r),12px) - 4px);padding:5px 12px;margin-inline-end:12px;cursor:pointer}
.dsr .btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;min-height:40px;padding:8px 18px;font:inherit;font-weight:550;
color:var(--ket-dsr-accent-fg);background:var(--ket-dsr-accent);border:0;border-radius:min(var(--r),12px);cursor:pointer;text-decoration:none;
transition:transform 270ms ${SPRING_SNAPPY},filter .12s,opacity .12s;-webkit-tap-highlight-color:transparent}
.dsr .btn:active{transform:scale(.97)}
.dsr .btn[aria-disabled=true]{opacity:.6;cursor:default}
.dsr .ghost{color:var(--ket-dsr-fg);background:var(--soft)}
@media (hover:hover){.dsr .btn:hover{filter:brightness(1.08)}.dsr .ghost:hover{filter:none;background:color-mix(in srgb,var(--ket-dsr-fg) 9%,transparent)}}
.dsr .actions{display:flex;flex-wrap:wrap;align-items:center;gap:10px}
.dsr .legal{font-size:13.5px}
.dsr .summary{display:grid;gap:4px;padding:12px 14px;border:1px solid var(--ket-dsr-error);border-radius:var(--r);background:color-mix(in srgb,var(--ket-dsr-error) 7%,transparent);outline:0}
.dsr .summary:empty,.dsr [hidden]{display:none!important}
.dsr .summary h2{font-size:14px}.dsr .summary ul{list-style:none;display:grid;gap:2px}
.dsr .summary :is(a,li){color:var(--ket-dsr-error);font-size:14px}
.dsr .note{padding:12px 14px;border-radius:var(--r);background:var(--soft);font-size:14px}
.dsr .note.md{color:var(--ket-dsr-fg)}
.dsr .facts{display:grid;margin-top:24px;border:1px solid var(--ket-dsr-line);border-radius:var(--r)}
.dsr .facts>div{display:grid;grid-template-columns:minmax(96px,34%) 1fr;gap:12px;padding:10px 14px}
.dsr .facts>div+div{border-top:1px solid var(--ket-dsr-line)}
.dsr .facts dt{color:var(--ket-dsr-muted)}.dsr .facts dd{font-variant-numeric:tabular-nums;white-space:pre-line}
.dsr .code{max-width:200px;font-size:20px!important;letter-spacing:.24em;font-variant-numeric:tabular-nums}
.dsr .trap{position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
.dsr .mt{margin-top:16px}
@media (pointer:coarse){.dsr :is(input:not([type=radio],[type=checkbox]),select,textarea){font-size:16px;min-height:44px}.dsr .btn{min-height:44px}}
@media (prefers-reduced-motion:reduce){.dsr *{transition-duration:0s!important;animation-duration:0s!important}.dsr .btn:active{transform:none}}
@media (forced-colors:active){.dsr input:is([type=radio],[type=checkbox]){appearance:auto}.dsr input[type=checkbox]:checked::after{content:none}}
`;

/** The hosted page around the form. */
export const pageCss = `
html{background:var(--ket-dsr-bg);-webkit-text-size-adjust:100%}
body{margin:0}
main.dsr{max-width:560px;margin:0 auto;padding:clamp(24px,8vh,88px) 20px 64px}
.dsr .langs{display:flex;flex-wrap:wrap;gap:4px 14px;margin-top:40px;padding-top:16px;border-top:1px solid var(--ket-dsr-line);font-size:13.5px}
.dsr .langs a{color:var(--ket-dsr-muted);text-decoration:none}
.dsr .langs :is(a:hover,[aria-current]){color:var(--ket-dsr-fg)}
@media print{.dsr .btn,.dsr .langs{display:none}}
`;

/** The widget: inline in the page, or a modal dialog. */
export const widgetCss = `
:host{display:block}
:host([data-dialog]){display:contents}
dialog{width:min(560px,calc(100vw - 32px));max-width:none;max-height:min(760px,calc(100dvh - 32px));padding:0;border:0;overflow:auto;overscroll-behavior:contain;
color:var(--ket-dsr-fg);background:var(--ket-dsr-bg);border-radius:calc(var(--ket-dsr-radius,10px) + 6px);
box-shadow:0 0 0 1px var(--ket-dsr-line),0 24px 64px -12px rgb(0 0 0/.32);
opacity:0;transform:translateY(10px) scale(.98);
transition:opacity .1s,transform .1s,overlay .1s allow-discrete,display .1s allow-discrete}
dialog[open]{opacity:1;transform:none;transition:opacity .12s,transform 450ms ${SPRING_GENTLE},overlay .45s allow-discrete,display .45s allow-discrete}
@starting-style{dialog[open]{opacity:0;transform:translateY(10px) scale(.98)}}
dialog::backdrop{background:rgb(0 0 0/.42);opacity:0;transition:opacity .12s,overlay .12s allow-discrete,display .12s allow-discrete}
dialog[open]::backdrop{opacity:1}
@starting-style{dialog[open]::backdrop{opacity:0}}
dialog .dsr{padding:26px 24px 24px}
.dsr .x{position:absolute;inset-block-start:14px;inset-inline-end:14px;width:32px;height:32px;padding:0;border:0;border-radius:8px;background:none;color:var(--ket-dsr-muted);cursor:pointer;font:20px/1 system-ui}
.dsr .x:hover{background:var(--soft);color:var(--ket-dsr-fg)}
.dsr .title{font-size:20px}dialog .title{padding-inline-end:32px}
.dsr .wait{min-height:320px}
.dsr:focus{outline:0}
@media (max-width:480px){dialog{width:100vw;margin-bottom:0;max-height:calc(100dvh - 24px);border-end-start-radius:0;border-end-end-radius:0}}
@media (prefers-reduced-motion:reduce){dialog,dialog[open]{transform:none;transition-duration:0s}}
`;
