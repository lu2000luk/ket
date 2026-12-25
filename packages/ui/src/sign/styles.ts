// The styles of the signing and verification pages (22 §14), after the form styles of ../dsr/styles.ts, whose `.dsr`
// controls and `--ket-dsr-*` colors they use. scripts/sign.mjs writes all of it to server/priv/static/sign/page.css.
import { SPRING_GENTLE, SPRING_SNAPPY } from "../dsr/styles.ts";

export const signCss = `
.sg{max-width:460px}
.sg.wide{max-width:680px}
.sg .mono{font:12.5px/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;overflow-wrap:anywhere}
.sg input.mono{min-height:40px;font-size:13px}
.sg form.again{margin-top:10px}.sg form.again .btn{justify-self:start;width:auto}
.sg h1{overflow-wrap:anywhere}
.sg .danger{color:var(--ket-dsr-error);background:color-mix(in srgb,var(--ket-dsr-error) 9%,transparent)}
@media (hover:hover){.dsr.sg .danger:hover{filter:none;background:color-mix(in srgb,var(--ket-dsr-error) 14%,transparent)}}
.sg .link{padding:6px 2px;border:0;background:none;font:inherit;font-size:13.5px;color:var(--ket-dsr-link);cursor:pointer;border-radius:4px;transition:opacity .12s}
.sg .link:disabled{color:var(--ket-dsr-muted);opacity:.55;cursor:default}
.sg summary{cursor:pointer;font-size:14px;font-weight:550;border-radius:4px;width:fit-content}
.sg summary:focus-visible{outline:2px solid var(--ket-dsr-accent);outline-offset:3px}
.sg details>.md{margin-top:10px;font-size:13.5px}
.sg .facts .one{grid-template-columns:1fr}
.sg .result .facts{margin-top:8px;border:0}
.sg .result .facts>div{padding:2px 0;border:0;grid-template-columns:1fr}
.sg .result dt{display:none}

.sg :is(.seal,.result) svg{flex:none;width:28px;height:28px;padding:5px;border-radius:50%;fill:none;stroke:currentColor;stroke-width:2.6;stroke-linecap:round;stroke-linejoin:round;
color:var(--ket-dsr-accent-fg);background:var(--ket-dsr-accent)}
.sg .seal{margin-bottom:18px}.sg .seal svg{width:44px;height:44px;padding:9px}
.sg .result{display:flex;gap:14px;margin-top:22px;padding:16px;border-radius:var(--r);background:var(--soft)}
.sg .result h2{line-height:28px}
.sg .result .md{margin-top:4px;font-size:14px}
.sg .result.no svg{color:var(--ket-dsr-bg);background:var(--ket-dsr-error)}
@media (prefers-reduced-motion:no-preference){
.sg :is(.seal,.result) svg{animation:sg-pop 450ms ${SPRING_GENTLE} backwards}
.sg :is(.seal,.result) path{stroke-dasharray:1;animation:sg-draw 380ms cubic-bezier(.3,.7,.2,1) 120ms backwards}
.sg .box.mine :is(svg,.hand){animation:sg-pop 270ms ${SPRING_SNAPPY}}
}
@keyframes sg-pop{from{transform:scale(.6);opacity:0}}
@keyframes sg-draw{from{stroke-dashoffset:1}}

.sg .meta{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 18px;margin-top:10px;font-size:14px}
.sg .meta .mono{color:var(--ket-dsr-muted)}
.sg .paper{margin-top:22px;padding:clamp(18px,5vw,44px);border:1px solid var(--ket-dsr-line);border-radius:var(--r);color:var(--ket-dsr-fg)}
.sg .paper :is(h1,h2,h3,h4){text-wrap:balance}
.sg .paper h1{font-size:21px}.sg .paper h2{margin-top:24px}
.sg .paper h1+*{margin-top:12px}
.sg .paper table{display:block;width:100%;overflow-x:auto;border-collapse:collapse;font-size:13.5px}
.sg .paper :is(th,td){padding:7px 10px;border-bottom:1px solid var(--ket-dsr-line);text-align:start;vertical-align:top;min-width:96px}
.sg .paper th{background:var(--soft);font-weight:600}
.sg .paper hr{height:1px;border:0;background:var(--ket-dsr-line)}
.sg .paper .ket-pagebreak{background:none;height:14px}
.sg .paper blockquote{margin:0;padding-inline-start:14px;border-inline-start:2px solid var(--ket-dsr-line);color:var(--ket-dsr-muted)}
.sg .pdf{display:block;width:100%;height:min(78vh,900px);margin-top:22px;border:1px solid var(--ket-dsr-line);border-radius:var(--r);background:var(--soft)}
@media (pointer:coarse){.sg .pdf{display:none}}

.sg .box{display:inline-grid;grid-template-rows:46px auto;width:min(230px,100%);margin:10px 14px 4px 0;vertical-align:bottom}
.sg .box i{display:flex;align-items:end;padding:0 4px 5px;border-bottom:1px solid var(--ket-dsr-border);font-style:normal;white-space:nowrap;overflow:hidden}
.sg .box small{padding:3px 4px 0;font-size:12px;color:var(--ket-dsr-muted)}
.sg .box.mine i{background:var(--tint);border-color:var(--ket-dsr-accent);border-radius:6px 6px 0 0}
.sg .box svg{height:38px;max-width:100%;overflow:visible}
.sg .box .hand{font-size:27px;line-height:1.15}
.sg .hand{overflow:hidden;white-space:nowrap;text-overflow:clip;font-size:25px;line-height:32px;padding-inline:2px}
.sg .hand.flow{font-family:ket-flow,cursive}.sg .hand.note{font-family:ket-note,cursive;font-size:27px}.sg .hand.ink{font-family:ket-ink,cursive;font-size:18px}
.sg .box .hand.ink{font-size:20px}
.sg .hand.note{padding:0 2px;border-radius:0;background:none}
.sg .hands .choice{align-items:center;padding:8px 14px}.sg .hands input{margin:0}
.sg .hands .hand{flex:1;min-width:0}

.sg aside{margin-top:36px;scroll-margin-top:20px}
.sg aside form{margin-top:0;gap:18px}
.sg .decline{margin-top:22px;padding-top:18px;border-top:1px solid var(--ket-dsr-line)}
.sg .decline form{margin-top:14px}
.sg aside .actions .btn{flex:1}
.sg .switch{position:relative;display:grid;grid-template-columns:1fr 1fr;padding:3px;border-radius:min(var(--r),12px);background:var(--soft)}
.sg .switch::before{content:"";position:absolute;inset:3px 50% 3px 3px;border-radius:calc(min(var(--r),12px) - 3px);background:var(--ket-dsr-bg);
box-shadow:0 0 0 1px var(--ket-dsr-line),0 1px 3px rgb(0 0 0/.12);transition:transform 270ms ${SPRING_SNAPPY}}
.sg .switch:has(label+label :checked)::before{transform:translateX(100%)}
.sg .switch label{position:relative;display:grid;place-items:center;min-height:32px;font-size:14px;font-weight:550;cursor:pointer;color:var(--ket-dsr-muted);transition:color .12s;-webkit-tap-highlight-color:transparent}
.sg .switch label:has(:checked){color:var(--ket-dsr-fg)}
.dsr.sg .switch input{position:absolute;inset:0;width:auto;height:auto;margin:0;opacity:0;cursor:pointer}
.sg .switch label:has(:focus-visible){outline:2px solid var(--ket-dsr-accent);outline-offset:-2px;border-radius:8px}
.sg .pad canvas{display:block;width:100%;aspect-ratio:600/190;border:1px solid var(--ket-dsr-border);border-radius:min(var(--r),12px);background:linear-gradient(var(--ket-dsr-line),var(--ket-dsr-line)) 24px 78%/calc(100% - 48px) 1px no-repeat;
color:var(--ket-dsr-fg);touch-action:none;cursor:crosshair;outline:0;transition:border-color .12s,box-shadow .12s}
.sg .pad canvas:is(:focus-visible,.on){border-color:var(--ket-dsr-accent);box-shadow:0 0 0 3px var(--ring)}
.sg .pad .tools{display:flex;gap:16px;min-height:33px}
.sg .pad{gap:4px}
.sg .ways{display:grid;align-items:start}.sg .ways>*{grid-area:1/1}
@media (scripting:enabled){.sg :is(.ways>[hidden],.switch[hidden]){display:grid!important;visibility:hidden}}
.sg .pad .err:empty{display:none}

.sg .jump{position:sticky;bottom:0;margin:18px -20px 0;padding:12px 20px max(12px,env(safe-area-inset-bottom));background:linear-gradient(transparent,var(--ket-dsr-bg) 40%)}
.sg .jump .btn{width:100%}
@media (min-width:960px){
.sg.wide{display:grid;grid-template-columns:minmax(0,1fr) 340px;gap:44px;max-width:1120px;padding-top:clamp(24px,6vh,64px)}
.sg.wide .jump{display:none}
.sg.wide aside{position:sticky;top:24px;align-self:start;max-height:calc(100dvh - 48px);margin:0;padding:2px;overflow-y:auto;overscroll-behavior:contain;scrollbar-width:thin}
}
@media (prefers-reduced-motion:reduce){.sg .switch::before{transition:none}}
@media (forced-colors:active){.sg .switch label:has(:checked){outline:2px solid Highlight}.dsr.sg .switch input{appearance:none}}
@media print{.sg :is(aside,.jump){display:none}}
`;
