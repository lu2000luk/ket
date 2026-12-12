// The webhook panel of the webhook events page (30 §8.7): sign a delivery of the event as Ket would, verify a
// delivery as a receiver should, and the receiver code. WebCrypto only; nothing is sent.
import { RefreshCw } from "lucide-react";
import { useEffect, useId, useState } from "react";
import type { SlotSpec } from "../components/article.tsx";
import { tryitData } from "./data.ts";
import { Code, PanelHead, Tabs } from "./ui.tsx";
import { type Check, headers, newSecret, VERIFY_SAMPLES, verify } from "./webhook-sig.ts";

type Spec = Extract<SlotSpec, { kind: "webhook" }>;
type Obj = Record<string, unknown>;
const VIEWS = ["Sign", "Verify", "Code"] as const;

const nowS = () => Math.floor(Date.now() / 1000);
const deliveryId = () => `wdl_${crypto.randomUUID().replace(/-/g, "").slice(0, 26)}`;
const headerText = (h: Record<string, string>) =>
  Object.entries(h)
    .map(([k, v]) => `${k}: ${v}`)
    .join("\n");
const parseHeaders = (t: string) =>
  Object.fromEntries(
    t
      .split(/\r?\n/)
      .map((l) => /^\s*([\w-]+)\s*:\s*(.*)$/.exec(l))
      .filter((m) => m !== null)
      .map((m) => [m[1], m[2]]),
  );

function bodyOf(envelope: Obj, spec: Spec, id: string): string {
  let object: unknown = {};
  try {
    object = JSON.parse(spec.payload);
  } catch {
    // the page's example is not JSON: an empty object stands in
  }
  return JSON.stringify(
    { ...envelope, id, type: spec.event, created_at: new Date().toISOString(), data: { object } },
    null,
    2,
  );
}

export default function WebhookPanel({ spec, onClose }: { spec: Spec; onClose: () => void }) {
  const id = useId();
  const [view, setView] = useState<(typeof VIEWS)[number]>("Sign");
  const [envelope, setEnvelope] = useState<Obj | null>(null);
  const [failed, setFailed] = useState(false);
  const [generation, setGeneration] = useState(0);
  // what Sign hands to Verify
  const [handoff, setHandoff] = useState<{ headers: string; body: string; secret: string } | null>(
    null,
  );
  useEffect(() => {
    tryitData("webhooks").then(
      (w) => setEnvelope(w.envelope),
      () => setFailed(true),
    );
  }, []);
  return (
    <section className="tryit-panel" aria-label="Try it">
      <PanelHead
        onReset={() => {
          setHandoff(null);
          setView("Sign");
          setGeneration((g) => g + 1);
        }}
        onClose={onClose}
      >
        <Tabs id={`${id}-view`} items={VIEWS} value={view} onChange={setView} />
      </PanelHead>
      {failed ? (
        <p className="tp-empty">The event envelope did not load.</p>
      ) : !envelope ? (
        <div className="tp-loading" aria-busy="true" />
      ) : view === "Sign" ? (
        <SignView
          key={generation}
          start={bodyOf(envelope, spec, deliveryId())}
          onVerify={(h) => {
            setHandoff(h);
            setView("Verify");
          }}
        />
      ) : view === "Verify" ? (
        <VerifyView key={`${generation}-${handoff?.headers ?? ""}`} start={handoff} />
      ) : (
        <div className="tp-body">
          <Code tabs={VERIFY_SAMPLES.map((s) => ({ id: s.id, label: s.label, code: s.code }))} />
        </div>
      )}
    </section>
  );
}

function SecretField({ value, onChange }: { value: string; onChange: (v: string) => void }) {
  const id = useId();
  return (
    <div className="tp-field" data-wide="">
      <label htmlFor={id}>
        <code>secret</code>
      </label>
      <div className="tp-inline-row">
        <input
          id={id}
          value={value}
          spellCheck={false}
          onChange={(e) => onChange(e.target.value)}
        />
        <button
          type="button"
          className="tp-icon"
          aria-label="New secret"
          title="New secret"
          onClick={() => onChange(newSecret())}
        >
          <RefreshCw size={14} />
        </button>
      </div>
    </div>
  );
}

function SignView({
  start,
  onVerify,
}: {
  start: string;
  onVerify: (h: { headers: string; body: string; secret: string }) => void;
}) {
  const bodyId = useId();
  const [body, setBody] = useState(start);
  const [secret, setSecret] = useState(newSecret);
  const [signed, setSigned] = useState<{ h: Record<string, string>; body: string } | null>(null);
  const [error, setError] = useState<string | null>(null);
  const go = async () => {
    try {
      const id = (JSON.parse(body) as Obj).id;
      const h = await headers([secret], typeof id === "string" ? id : deliveryId(), nowS(), body);
      setSigned({ h, body });
      setError(null);
    } catch (e) {
      setSigned(null);
      setError((e as Error).message);
    }
  };
  return (
    <div className="tp-body">
      <form
        className="tp-form"
        onSubmit={(e) => {
          e.preventDefault();
          void go();
        }}
      >
        <div className="tp-field" data-wide="">
          <label htmlFor={bodyId}>
            <code>body</code>
            <span className="tp-type">JSON</span>
          </label>
          <textarea
            id={bodyId}
            className="tp-editor"
            value={body}
            rows={Math.min(18, Math.max(6, body.split("\n").length))}
            spellCheck={false}
            onChange={(e) => setBody(e.target.value)}
          />
        </div>
        <SecretField value={secret} onChange={setSecret} />
        {error && <span className="tp-error">{error}</span>}
        <div className="tp-actions">
          <button type="submit" className="tp-primary">
            Sign
          </button>
          {signed && (
            <button
              type="button"
              className="tp-secondary"
              onClick={() => onVerify({ headers: headerText(signed.h), body: signed.body, secret })}
            >
              Verify
            </button>
          )}
        </div>
      </form>
      {signed && (
        <Code
          tabs={[
            {
              id: "headers",
              label: "Headers",
              code: headerText(signed.h),
            },
          ]}
        />
      )}
    </div>
  );
}

function VerifyView({
  start,
}: {
  start: { headers: string; body: string; secret: string } | null;
}) {
  const hId = useId();
  const bId = useId();
  const [h, setH] = useState(
    start?.headers ?? "webhook-id: \nwebhook-timestamp: \nwebhook-signature: ",
  );
  const [body, setBody] = useState(start?.body ?? "");
  const [secret, setSecret] = useState(start?.secret ?? "");
  const [out, setOut] = useState<{ result: string; checks: Check[] } | null>(null);
  return (
    <div className="tp-body">
      <form
        className="tp-form"
        onSubmit={(e) => {
          e.preventDefault();
          void verify(parseHeaders(h), body, secret, nowS()).then(setOut);
        }}
      >
        <div className="tp-field" data-wide="">
          <label htmlFor={hId}>
            <code>headers</code>
          </label>
          <textarea
            id={hId}
            className="tp-editor"
            value={h}
            rows={3}
            spellCheck={false}
            onChange={(e) => setH(e.target.value)}
          />
        </div>
        <div className="tp-field" data-wide="">
          <label htmlFor={bId}>
            <code>body</code>
            <span className="tp-type">raw</span>
          </label>
          <textarea
            id={bId}
            className="tp-editor"
            value={body}
            rows={Math.min(14, Math.max(4, body.split("\n").length))}
            spellCheck={false}
            onChange={(e) => setBody(e.target.value)}
          />
        </div>
        <SecretField value={secret} onChange={setSecret} />
        <div className="tp-actions">
          <button type="submit" className="tp-primary">
            Verify
          </button>
        </div>
      </form>
      {out && (
        <div className="tp-answer" aria-live="polite">
          <div className="tp-answer-head">
            <span className={`tp-status tp-status-${out.result === "ok" ? "ok" : "bad"}`}>
              {out.result === "ok" ? "verified" : out.result.replace(/_/g, " ")}
            </span>
          </div>
          <ul className="tp-problems">
            {out.checks.map((c) => (
              <li key={c.name} data-level={c.ok ? "ok" : "error"}>
                <span className="tp-mark">{c.ok ? "✓" : "✗"}</span>
                <code>{c.name}</code>
                <span>{c.detail}</span>
              </li>
            ))}
          </ul>
        </div>
      )}
    </div>
  );
}
