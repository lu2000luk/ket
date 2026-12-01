// Test runner panel (08 §2.4, 03 §14.4): runs one dry-run invocation through `scripts.test` on the sandbox pool,
// with a fixture ctx and mocks, or replays a captured invocation / rebuilds the ctx from an event. The code under
// test is the editor's (built as a version, run by its version key) or the version deployed in this env.
import { Check, FlaskConical, X } from "lucide-react";
import { type ReactNode, useState } from "react";
import { GenerateWand } from "@/components/generate-wand";
import {
  Autocomplete,
  AutocompleteInput,
  AutocompleteItem,
  AutocompleteList,
  AutocompletePopup,
} from "@/components/ui/autocomplete";
import { Button } from "@/components/ui/button";
import { Field, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { useApi } from "@/lib/api";
import { t } from "@/lib/i18n";
import {
  formatUs,
  manifestHooks,
  type Out,
  type Script,
  type ScriptVersion,
  versionKey,
} from "@/lib/scripts";
import { can } from "@/lib/session";
import { errorMessage } from "@/lib/toast";
import { cn } from "@/lib/utils";
import { ChoiceField, Json, JsonField, LogLines, parseJson, StatusBadge, useScope } from "./parts";

type Result = Out<"scripts.test">;
type Drafted = Out<"scripts.generate_test_input">;

export function TestPanel({
  script,
  build,
  lastBuild,
  source,
  bare,
}: {
  script: Script;
  build: () => Promise<ScriptVersion>;
  lastBuild?: ScriptVersion;
  /** the editor's code, sent to the AI wand */
  source?: () => string;
  /** without its title bar (the editor's column tabs name it) */
  bare?: boolean;
}) {
  const { project, env } = useScope();
  const api = useApi();
  const [mode, setMode] = useState<"fixture" | "replay">("fixture");
  const [code, setCode] = useState<"editor" | "deployed">("editor");
  const [hook, setHook] = useState("");
  const [bridge, setBridge] = useState<"mock" | "live_read">("mock");
  const [fixture, setFixture] = useState('{\n  "event": { "name": "signup", "props": {} }\n}');
  const [mocks, setMocks] = useState("");
  const [fixtureProposal, setFixtureProposal] = useState<string | null>(null);
  const [mocksProposal, setMocksProposal] = useState<string | null>(null);
  const [invId, setInvId] = useState("");
  const [eventId, setEventId] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<Result | null>(null);
  const hooks = manifestHooks(lastBuild);

  async function run() {
    setError(null);
    setResult(null);
    // the fixture is only sent (and only checked) in fixture mode
    const fx = mode === "fixture" ? parseJson(fixture, {}) : ({ ok: true, value: {} } as const);
    const mk = parseJson(mocks, undefined);
    if (!fx.ok) return setError(t("test.bad_fixture", { error: fx.error }));
    if (!mk.ok) return setError(t("test.bad_mocks", { error: mk.error }));
    setBusy(true);
    try {
      const input: Record<string, unknown> = { env_id: env.id };
      if (code === "editor") {
        const v = await build();
        const key = v.status === "ready" ? versionKey(v, env.id) : null;
        if (!key) {
          setError(t(v.status === "building" ? "test.build_slow" : "test.build_failed"));
          return;
        }
        input.version_key = key;
      } else input.script = script.slug;
      if (hook) input.hook = hook;
      if (mode === "fixture") {
        input.fixture = fx.value;
        input.bridge = bridge;
        if (mk.value !== undefined) input.mocks = mk.value;
      } else {
        input.from = invId ? { inv_id: invId.trim() } : { event_id: eventId.trim() };
        if (bridge === "mock") input.bridge = "mock";
        if (mk.value !== undefined) input.mocks = mk.value;
      }
      setResult(await api.op<Result>("scripts.test", input));
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }

  const canRun = can(project, "scripts:write");

  // the AI wand: drafts the fixture, the mocks or both; the answer lands as a proposal on each field
  async function generate(target: "ctx" | "mocks" | "both", instruction: string) {
    const current: Record<string, unknown> = {};
    const fx = parseJson(fixture);
    const mk = parseJson(mocks);
    if (fx.ok && fx.value !== undefined) current.ctx = fx.value;
    if (mk.ok && mk.value !== undefined) current.mocks = mk.value;
    const code = source?.();
    const out = await api.op<Drafted>("scripts.generate_test_input", {
      env_id: env.id,
      hook: hook || hooks[0] || "",
      target,
      current,
      ...(instruction ? { instruction } : {}),
      ...(code ? { source: code } : {}),
    });
    if (out.ctx != null) setFixtureProposal(JSON.stringify(out.ctx, null, 2));
    if (out.mocks != null) setMocksProposal(JSON.stringify(out.mocks, null, 2));
  }
  const wand = (target: "ctx" | "mocks", field: string) => (
    <GenerateWand
      label={t("wand.generate_for", { field })}
      onGenerate={(i) => generate(target, i)}
      disabled={!canRun}
    />
  );

  return (
    <section aria-label={t("test.title")} className="flex h-full min-h-0 flex-col">
      {!bare && (
        <div className="flex h-9 shrink-0 items-center gap-2 border-b px-3">
          <FlaskConical aria-hidden className="size-3.5 text-muted-foreground" />
          <h2 className="font-medium text-micro text-muted-foreground uppercase tracking-wide">
            {t("test.title")}
          </h2>
        </div>
      )}
      <div className="@container min-h-0 flex-1 overflow-auto">
        <div className="grid gap-4 p-3 @3xl:grid-cols-[minmax(0,2fr)_minmax(0,3fr)] @3xl:gap-6 @3xl:p-4">
          <div className="flex min-w-0 flex-col gap-4">
            <Tabs
              value={mode}
              onValueChange={(v) => setMode(v === "replay" ? "replay" : "fixture")}
            >
              <TabsList className="w-full">
                <TabsTab value="fixture">{t("test.fixture_tab")}</TabsTab>
                <TabsTab value="replay">{t("test.replay_tab")}</TabsTab>
              </TabsList>
              <div className="mt-3 flex flex-col gap-3">
                <ChoiceField
                  label={t("test.code")}
                  value={code}
                  onChange={(v) => setCode(v === "deployed" ? "deployed" : "editor")}
                  choices={[
                    { value: "editor", label: t("test.code_editor") },
                    { value: "deployed", label: t("test.code_deployed", { env: env.name }) },
                  ]}
                />
                <Field className="w-full">
                  <FieldLabel>{t("test.hook")}</FieldLabel>
                  <Autocomplete items={hooks} value={hook} onValueChange={setHook}>
                    <AutocompleteInput
                      aria-label={t("test.hook")}
                      placeholder="events.trigger:signup"
                    />
                    <AutocompletePopup>
                      <AutocompleteList>
                        {(h: string) => (
                          <AutocompleteItem key={h} value={h}>
                            {h}
                          </AutocompleteItem>
                        )}
                      </AutocompleteList>
                    </AutocompletePopup>
                  </Autocomplete>
                </Field>
                <ChoiceField
                  label={t("test.bridge")}
                  value={bridge}
                  onChange={(v) => setBridge(v === "live_read" ? "live_read" : "mock")}
                  choices={[
                    { value: "mock", label: t("test.bridge_mock") },
                    { value: "live_read", label: t("test.bridge_live") },
                  ]}
                />
              </div>
              <TabsPanel value="fixture" className="mt-3 flex flex-col gap-3">
                <JsonField
                  label={t("test.fixture")}
                  value={fixture}
                  onChange={setFixture}
                  rows={8}
                  actions={wand("ctx", t("test.fixture"))}
                  proposal={fixtureProposal}
                  onProposal={setFixtureProposal}
                />
              </TabsPanel>
              <TabsPanel value="replay" className="mt-3 flex flex-col gap-3">
                <Field className="w-full">
                  <FieldLabel>{t("test.inv_id")}</FieldLabel>
                  <Input
                    value={invId}
                    onChange={(e) => setInvId(e.target.value)}
                    placeholder="inv_…"
                  />
                </Field>
                <Field className="w-full">
                  <FieldLabel>{t("test.event_id")}</FieldLabel>
                  <Input
                    value={eventId}
                    onChange={(e) => setEventId(e.target.value)}
                    disabled={!!invId}
                  />
                </Field>
              </TabsPanel>
            </Tabs>
            <JsonField
              label={t("test.mocks")}
              value={mocks}
              onChange={setMocks}
              rows={3}
              description={t("test.mocks_body")}
              actions={wand("mocks", t("test.mocks"))}
              proposal={mocksProposal}
              onProposal={setMocksProposal}
            />
            <div className="flex items-center gap-2">
              <Button
                variant="outline"
                className="flex-1"
                onClick={() => void run()}
                loading={busy}
                disabled={!canRun || (mode === "replay" && !invId && !eventId)}
              >
                {t("test.run")}
              </Button>
              {mode === "fixture" && (
                <GenerateWand
                  label={t("wand.generate_both")}
                  tooltip={t("wand.generate_both")}
                  prominent
                  onGenerate={(i) => generate("both", i)}
                  disabled={!canRun}
                />
              )}
            </div>
          </div>
          <div className="flex min-w-0 flex-col gap-4 @3xl:border-s @3xl:ps-6">
            {error && (
              <p role="alert" className="break-words text-destructive-foreground text-meta">
                {error}
              </p>
            )}
            {result ? (
              <TestResult result={result} />
            ) : (
              !error && (
                <p className="flex min-h-24 items-center justify-center rounded-xl border border-dashed px-4 py-6 text-center text-meta text-muted-foreground">
                  {t("test.empty")}
                </p>
              )
            )}
          </div>
        </div>
      </div>
    </section>
  );
}

function Block({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <h3 className="font-medium text-micro text-muted-foreground uppercase tracking-wide">
        {title}
      </h3>
      {children}
    </div>
  );
}

export function TestResult({ result }: { result: Result }) {
  return (
    <section className="flex min-w-0 flex-col gap-4" aria-label={t("test.result")}>
      <p className="flex flex-wrap items-center gap-2 text-meta">
        <StatusBadge status={result.status} />
        <span className="min-w-0 truncate font-mono text-muted-foreground">{result.hook}</span>
        <span className="ms-auto text-muted-foreground tabular-nums">
          {formatUs(result.wall_us)}
        </span>
      </p>
      {result.matches && (
        <Block title={t("test.matches")}>
          <ul className="flex flex-wrap gap-1.5">
            {Object.entries(result.matches).map(([k, v]) => (
              <li
                key={k}
                className={cn(
                  "inline-flex h-5 items-center gap-1 rounded-sm border px-1.5 text-micro",
                  v ? "text-success-foreground" : "text-destructive-foreground",
                )}
              >
                {v ? (
                  <Check aria-hidden className="size-3" />
                ) : (
                  <X aria-hidden className="size-3" />
                )}
                {k}
                <span className="sr-only">{v ? t("test.match_yes") : t("test.match_no")}</span>
              </li>
            ))}
          </ul>
        </Block>
      )}
      {result.error && <Json value={result.error} className="border-destructive/40" />}
      <Block title={t("test.output")}>
        <Json value={result.result ?? null} />
      </Block>
      {result.logs.length > 0 && (
        <Block title={t("test.logs")}>
          <LogLines
            label={t("test.logs")}
            className="max-h-64"
            lines={result.logs.map((l, i) => ({
              key: String(i),
              level: String(l.level ?? "info"),
              message: String(l.message ?? ""),
            }))}
          />
        </Block>
      )}
      {result.would_do.length > 0 && (
        <Block title={t("test.would_do")}>
          <Json value={result.would_do} />
        </Block>
      )}
      {result.effects.length > 0 && (
        <Block title={t("test.effects")}>
          <Json value={result.effects} />
        </Block>
      )}
      {(result.spans ?? []).length > 0 && <Spans spans={result.spans ?? []} />}
      {result.original && (
        <Block title={t("test.original")}>
          <Json value={result.original} />
        </Block>
      )}
    </section>
  );
}

/** Bridge spans as a waterfall: offset and duration relative to the slowest end. */
export function Spans({ spans }: { spans: Record<string, unknown>[] }) {
  const rows = spans.map((s, n) => ({
    // spans have no id: their position is the key
    n,
    op: String(s.op ?? ""),
    start: Number(s.start_offset_us ?? 0),
    dur: Number(s.dur_us ?? 0),
    status: String(s.status ?? ""),
  }));
  const end = Math.max(1, ...rows.map((r) => r.start + r.dur));
  return (
    <div className="flex min-w-0 flex-col gap-1.5">
      <h3 className="font-medium text-micro text-muted-foreground uppercase tracking-wide">
        {t("test.spans")}
      </h3>
      <ol className="flex flex-col gap-1">
        {rows.map((r) => (
          <li
            key={r.n}
            className="grid grid-cols-[minmax(0,9rem)_1fr_4.5rem] items-center gap-2 text-meta"
          >
            <span className="truncate font-mono text-mono" title={r.op}>
              {r.op}
            </span>
            <span className="relative h-2 rounded-sm bg-muted" aria-hidden>
              <span
                className={`absolute h-2 rounded-sm ${r.status === "ok" ? "bg-brand" : "bg-destructive"}`}
                style={{
                  left: `${(r.start / end) * 100}%`,
                  width: `${Math.max(1, (r.dur / end) * 100)}%`,
                }}
              />
            </span>
            <span className="text-end text-muted-foreground tabular-nums">
              {formatUs(r.dur)}
              {r.status !== "ok" && <span className="sr-only"> {r.status}</span>}
            </span>
          </li>
        ))}
      </ol>
    </div>
  );
}
