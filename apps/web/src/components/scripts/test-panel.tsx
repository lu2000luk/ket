// Test runner panel (08 §2.4, 03 §14.4): runs one dry-run invocation through `scripts.test` on the sandbox pool,
// with a fixture ctx and mocks, or replays a captured invocation / rebuilds the ctx from an event. The code under
// test is the editor's (built as a version, run by its version key) or the version deployed in this env.
import { useState } from "react";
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
import { ChoiceField, Json, JsonField, parseJson, StatusBadge, useScope } from "./parts";

type Result = Out<"scripts.test">;

export function TestPanel({
  script,
  build,
  lastBuild,
}: {
  script: Script;
  build: () => Promise<ScriptVersion>;
  lastBuild?: ScriptVersion;
}) {
  const { project, env } = useScope();
  const api = useApi();
  const [mode, setMode] = useState<"fixture" | "replay">("fixture");
  const [code, setCode] = useState<"editor" | "deployed">("editor");
  const [hook, setHook] = useState("");
  const [bridge, setBridge] = useState<"mock" | "live_read">("mock");
  const [fixture, setFixture] = useState('{\n  "event": { "name": "signup", "properties": {} }\n}');
  const [mocks, setMocks] = useState("");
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

  return (
    <section
      aria-label={t("test.title")}
      className="flex min-h-0 flex-col gap-3 overflow-auto rounded-lg border p-3"
    >
      <h2 className="font-medium text-sm">{t("test.title")}</h2>
      <Tabs value={mode} onValueChange={(v) => setMode(v === "replay" ? "replay" : "fixture")}>
        <TabsList>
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
              <AutocompleteInput aria-label={t("test.hook")} placeholder="events.trigger:signup" />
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
          <JsonField label={t("test.fixture")} value={fixture} onChange={setFixture} rows={8} />
        </TabsPanel>
        <TabsPanel value="replay" className="mt-3 flex flex-col gap-3">
          <Field className="w-full">
            <FieldLabel>{t("test.inv_id")}</FieldLabel>
            <Input value={invId} onChange={(e) => setInvId(e.target.value)} placeholder="inv_…" />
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
      />
      <div>
        <Button
          onClick={() => void run()}
          loading={busy}
          disabled={!canRun || (mode === "replay" && !invId && !eventId)}
        >
          {t("test.run")}
        </Button>
      </div>
      {error && (
        <p role="alert" className="text-destructive-foreground text-sm">
          {error}
        </p>
      )}
      {result && <TestResult result={result} />}
    </section>
  );
}

export function TestResult({ result }: { result: Result }) {
  return (
    <section className="flex flex-col gap-2 text-sm" aria-label={t("test.result")}>
      <p className="flex items-center gap-2">
        <StatusBadge status={result.status} />
        <span className="text-muted-foreground">
          {result.hook} · {formatUs(result.wall_us)}
        </span>
      </p>
      {result.matches && (
        <p className="text-xs">
          {t("test.matches")}:{" "}
          {Object.entries(result.matches)
            .map(([k, v]) => `${k} ${v ? "✓" : "✗"}`)
            .join(" · ")}
        </p>
      )}
      {result.error && <Json value={result.error} />}
      <h3 className="font-medium">{t("test.output")}</h3>
      <Json value={result.result ?? null} />
      {result.logs.length > 0 && (
        <>
          <h3 className="font-medium">{t("test.logs")}</h3>
          <ol className="flex max-h-64 flex-col gap-0.5 overflow-auto rounded-md border bg-muted p-2 font-mono text-xs">
            {result.logs.map((l, i) => (
              // biome-ignore lint/suspicious/noArrayIndexKey: log lines have no id
              <li key={i} className="whitespace-pre-wrap break-all">
                <span className="text-muted-foreground">{String(l.level ?? "info")}</span>{" "}
                {String(l.message ?? "")}
              </li>
            ))}
          </ol>
        </>
      )}
      {result.would_do.length > 0 && (
        <>
          <h3 className="font-medium">{t("test.would_do")}</h3>
          <Json value={result.would_do} />
        </>
      )}
      {result.effects.length > 0 && (
        <>
          <h3 className="font-medium">{t("test.effects")}</h3>
          <Json value={result.effects} />
        </>
      )}
      {(result.spans ?? []).length > 0 && <Spans spans={result.spans ?? []} />}
      {result.original && (
        <>
          <h3 className="font-medium">{t("test.original")}</h3>
          <Json value={result.original} />
        </>
      )}
    </section>
  );
}

/** Bridge spans as a waterfall: offset and duration relative to the slowest end. */
export function Spans({ spans }: { spans: Record<string, unknown>[] }) {
  const rows = spans.map((s) => ({
    op: String(s.op ?? ""),
    start: Number(s.start_offset_us ?? 0),
    dur: Number(s.dur_us ?? 0),
    status: String(s.status ?? ""),
  }));
  const end = Math.max(1, ...rows.map((r) => r.start + r.dur));
  return (
    <div className="flex flex-col gap-1">
      <h3 className="font-medium text-sm">{t("test.spans")}</h3>
      <ol className="flex flex-col gap-1">
        {rows.map((r, i) => (
          // biome-ignore lint/suspicious/noArrayIndexKey: spans have no id
          <li key={i} className="grid grid-cols-[9rem_1fr_auto] items-center gap-2 text-xs">
            <span className="truncate font-mono" title={r.op}>
              {r.op}
            </span>
            <span className="relative h-2 rounded bg-muted" aria-hidden>
              <span
                className={`absolute h-2 rounded ${r.status === "ok" ? "bg-primary" : "bg-destructive"}`}
                style={{
                  left: `${(r.start / end) * 100}%`,
                  width: `${Math.max(1, (r.dur / end) * 100)}%`,
                }}
              />
            </span>
            <span className="text-end tabular-nums">{formatUs(r.dur)}</span>
          </li>
        ))}
      </ol>
    </div>
  );
}
