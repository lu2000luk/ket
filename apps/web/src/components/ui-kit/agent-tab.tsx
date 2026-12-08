// The UI Kit editor's agent (19 §12): the helper conversation with the item as a `ui_kit` workspace. The editor
// answers the agent's dashboard-side tools itself: `ui_preview_snapshot` and `ui_a11y_check` compile the buffer with
// the agent's draft files over it and render it in an off-screen preview frame (the requested device and scheme),
// then return a screenshot or the accessibility checks. A `workspace_propose` card shows the change summary, the
// check line, the agent's screenshots and "Show changes" (the diff against the buffer); Accept puts the files into
// the editor as unsaved changes.
import { CircleCheck, FileCode2 } from "lucide-react";
import { useCallback, useMemo, useRef, useState } from "react";
import type { Seed } from "@/components/agent/conversation";
import { AgentHelper } from "@/components/agent/helper";
import { UnifiedDiff, WORKSPACE_PROPOSE } from "@/components/agent/parts";
import type { AgentWorkspace, HelperSuggestion } from "@/components/agent/workspace";
import { Disclosure } from "@/components/ui/disclosure";
import type { AgentEvent, ProposalView } from "@/lib/agent";
import { useApi } from "@/lib/api";
import { filesDiff } from "@/lib/diff";
import { t } from "@/lib/i18n";
import type { MeEnv, MeProject } from "@/lib/session";
import {
  type CompileBuild,
  changes,
  type Files,
  type Kind,
  type Look,
  localeTable,
  manifestOf,
  stringsFor,
} from "@/lib/ui-kit";
import type { Motion } from "@/lib/ui-kit-motion";
import type { A11yResult } from "./frame-host";
import { previewProps } from "./parts";
import { DEVICES, PreviewFrame, type PreviewHandle } from "./preview-frame";

interface CompileResult {
  status?: string;
  diagnostics?: {
    severity?: string;
    message?: string;
    code?: string;
    file?: string;
    line?: number;
  }[];
  build?: CompileBuild | null;
}

interface Job {
  build: CompileBuild;
  props: Record<string, unknown>;
  strings: Record<string, string>;
  motion?: { enter?: Motion; exit?: Motion };
  scheme: "light" | "dark";
  device: (typeof DEVICES)[number];
  done: (state: "mounted" | "failed") => void;
}

const str = (v: unknown) => (typeof v === "string" ? v : "");
const strMap = (v: unknown): Files => {
  const out: Files = {};
  if (v && typeof v === "object" && !Array.isArray(v))
    for (const [k, x] of Object.entries(v)) if (typeof x === "string") out[k] = x;
  return out;
};

/** The buffer with a draft over it: `files` replace or add, `delete` removes. */
export function overlay(buffer: Files, input: Record<string, unknown>): Files {
  const next = { ...buffer, ...strMap(input.files) };
  for (const p of Array.isArray(input.delete) ? input.delete : [])
    if (typeof p === "string") delete next[p];
  return next;
}

/**
 * Renders drafts of the item off screen, one job at a time, and captures them: `run(card)` answers a
 * `ui_preview_snapshot` or `ui_a11y_check` card with `{text, image?}`.
 */
function usePreviewProbe(o: {
  projectId: string;
  path: string;
  kind: Kind;
  commit: string | undefined;
  base: Files;
  buffer: Files;
  look: Look | null;
}) {
  const api = useApi();
  const [job, setJob] = useState<Job | null>(null);
  const handle = useRef<PreviewHandle | null>(null);
  const queue = useRef<Promise<unknown>>(Promise.resolve());
  const live = useRef(o);
  live.current = o;

  const one = useCallback(
    async (p: ProposalView): Promise<{ text: string; image?: string }> => {
      const { projectId, path, kind, commit, base, buffer } = live.current;
      const files = overlay(buffer, p.input);
      const scheme = p.input.scheme === "dark" ? "dark" : "light";
      const snap = p.op === "ui_preview_snapshot";
      const device =
        DEVICES.find((d) => d.id === (snap ? str(p.input.device) : "phone")) ?? DEVICES[0];
      const res = await api.op<CompileResult>("ui_kit.compile", {
        project_id: projectId,
        item: path,
        ...(commit ? { ref: commit } : {}),
        files: changes(base, files),
        inline: true,
      });
      const diags = res.diagnostics ?? [];
      const lines = diags.map(
        (d) =>
          `${d.severity ?? "error"} ${d.file ?? ""}${d.line ? `:${d.line}` : ""} ${d.message ?? d.code ?? ""}`,
      );
      if (res.status !== "ready" || !res.build)
        return { text: `compile failed:\n${lines.join("\n") || "no build"}` };

      const manifest = manifestOf(files);
      const locale = localeTable(files).default;
      const state: "mounted" | "failed" = await new Promise((done) => {
        setJob({
          build: res.build as CompileBuild,
          props: previewProps(kind, files, str(p.input.fixture) || undefined),
          strings: stringsFor(files, locale),
          motion: (manifest.motion ?? undefined) as Job["motion"],
          scheme,
          device,
          done,
        });
        setTimeout(() => done("failed"), 15_000);
      });
      try {
        if (state === "failed") return { text: "the preview failed to mount the compiled item" };
        if (snap) {
          const image = (await handle.current?.snap()) ?? null;
          const text = `${device.id} ${device.w}×${device.h}, ${scheme}: compile ready${
            lines.length ? `, ${lines.length} warning(s)` : ""
          }${image ? "" : "; the screenshot failed"}`;
          return image ? { text, image } : { text };
        }
        const found: A11yResult[] = (await handle.current?.check()) ?? [];
        const failures = [
          ...found,
          ...diags
            .filter((d) => d.severity === "error" || d.severity === "warning")
            .map((d) => ({
              rule: "compile",
              severity: d.severity,
              text: d.message ?? d.code ?? "",
            })),
        ];
        return { text: JSON.stringify({ scheme, failures }) };
      } finally {
        setJob(null);
      }
    },
    [api],
  );

  // one frame at a time: the agent may ask for several in one turn
  const run = useCallback(
    (p: ProposalView) => {
      const next = queue.current.then(
        () => one(p),
        () => one(p),
      );
      queue.current = next.catch(() => undefined);
      return next;
    },
    [one],
  );

  const node = job && (
    <div
      aria-hidden
      inert
      // in the viewport but invisible: browsers pause rendering of cross-origin frames scrolled out of view
      className="pointer-events-none fixed start-0 top-0 -z-10 overflow-hidden opacity-0"
      style={{ width: job.device.w, height: job.device.h + (job.device.android ? 72 : 0) }}
    >
      <PreviewFrame
        build={job.build}
        kind={o.kind}
        props={job.props}
        strings={job.strings}
        look={o.look}
        scheme={job.scheme}
        device={job.device}
        motion={job.motion}
        backdrop="app"
        still
        checkRef={handle}
        onState={(s) => {
          if (s !== "loading") job.done(s);
        }}
        className="size-full"
        label={t("uikit.preview")}
      />
    </div>
  );
  return { run, node };
}

/** The agent's UI Kit change: summary, checks, screenshots and the diff behind "Show changes". */
function Proposal({
  proposal,
  buffer,
  images,
}: {
  proposal: ProposalView;
  buffer: Files;
  images: Record<string, string>;
}) {
  const diffs = useMemo(
    () => filesDiff(buffer, overlay(buffer, proposal.input)),
    [buffer, proposal.input],
  );
  const shots = (Array.isArray(proposal.input.screenshots) ? proposal.input.screenshots : [])
    .map((id) => images[String(id)])
    .filter(Boolean);
  const summary = str(proposal.input.summary);
  const checks = str(proposal.input.checks);
  return (
    <div className="flex min-w-0 flex-col gap-3">
      {summary && <p className="text-body">{summary}</p>}
      {checks && (
        <p className="flex items-start gap-1.5 text-meta text-muted-foreground">
          <CircleCheck aria-hidden className="mt-0.5 size-3.5 shrink-0" />
          <span className="min-w-0">{checks}</span>
        </p>
      )}
      {shots.length > 0 && (
        <div className="grid grid-cols-2 gap-2">
          {shots.map((src, i) => (
            <img
              // biome-ignore lint/suspicious/noArrayIndexKey: the screenshots are fixed per card
              key={i}
              src={src}
              alt={t("uikit.agent_shot", { n: i + 1 })}
              className="aspect-[4/3] w-full rounded-md border bg-muted object-contain"
            />
          ))}
        </div>
      )}
      {proposal.status === "applied" ? (
        <p className="text-meta text-success-foreground">
          {t("uikit.agent_accepted", { n: diffs.length })}
        </p>
      ) : diffs.length === 0 ? (
        <p className="text-meta text-muted-foreground">{t("helper.no_changes")}</p>
      ) : (
        <Disclosure
          title={t("agent.change_show")}
          className="rounded-lg border"
          triggerClassName="h-8 rounded-lg px-2.5 text-meta"
          panelClassName="flex min-w-0 flex-col gap-3 border-t p-2.5"
        >
          {diffs.map((d) => (
            <div key={d.path} className="flex min-w-0 flex-col gap-1.5">
              <div className="flex min-w-0 items-center gap-2 text-meta">
                <FileCode2 aria-hidden className="size-3 shrink-0 text-muted-foreground" />
                <span className="min-w-0 truncate font-mono text-mono" title={d.path}>
                  {d.path}
                </span>
                {d.status !== "changed" && (
                  <span className="text-muted-foreground">
                    {t(d.status === "added" ? "helper.file_added" : "helper.file_deleted")}
                  </span>
                )}
                <span className="ms-auto shrink-0 tabular-nums">
                  <span className="text-success-foreground">+{d.added}</span>{" "}
                  <span className="text-destructive-foreground">−{d.removed}</span>
                </span>
              </div>
              <UnifiedDiff diff={d.unified} className="max-h-48" />
            </div>
          ))}
        </Disclosure>
      )}
    </div>
  );
}

export function UiKitAgent({
  project,
  env,
  memberId,
  itemId,
  path,
  kind,
  branch,
  commit,
  base,
  files,
  entry,
  look,
  problems,
  siteImage,
  seed,
  onAccept,
  onFocusRequest,
}: {
  project: MeProject;
  env: MeEnv;
  memberId: string;
  itemId: string;
  path: string;
  kind: Kind;
  branch: string;
  commit: string | undefined;
  /** the saved files at `commit` */
  base: Files;
  /** the editor buffer */
  files: Files;
  entry: string;
  look: Look | null;
  /** the editor's problems, one line each (Fix with agent) */
  problems: string[];
  /** "Create with agent": a screenshot of the customer's site, sent with the first message */
  siteImage?: string | null;
  seed?: Seed;
  onAccept: (files: Files) => void;
  onFocusRequest: () => void;
}) {
  const probe = usePreviewProbe({
    projectId: project.id,
    path,
    kind,
    commit,
    base,
    buffer: files,
    look,
  });
  const [images, setImages] = useState<Record<string, string>>({});
  const imageSent = useRef(false);

  const onAll = useCallback((all: AgentEvent[]) => {
    // the site screenshot went with a run that exists; a failed first send keeps it for the retry
    if (all.length > 0) imageSent.current = true;
    const found: Record<string, string> = {};
    for (const e of all) {
      const img = e.payload.image;
      if (e.type === "tool.result" && typeof img === "string" && img.startsWith("data:image/"))
        found[String(e.payload.call_id)] = img;
    }
    setImages((cur) => (Object.keys(found).length === Object.keys(cur).length ? cur : found));
  }, []);

  const workspace: AgentWorkspace = {
    kind: "ui_kit",
    label: t("uikit.agent_attached", { n: Object.keys(files).length }),
    snapshot: () => {
      const image = siteImage && !imageSent.current ? siteImage : null;
      return {
        kind: "ui_kit",
        project_id: project.id,
        item: itemId,
        path,
        ui_kind: kind,
        branch,
        entry,
        files,
        preview: true,
        ...(problems.length ? { problems: problems.slice(0, 100) } : {}),
        ...(image ? { site_image: image } : {}),
      };
    },
    preview: (p) =>
      p.op === WORKSPACE_PROPOSE && p.input.files ? (
        <Proposal proposal={p} buffer={files} images={images} />
      ) : null,
    approveLabel: (p) => (p.op === WORKSPACE_PROPOSE ? t("helper.accept_into_editor") : undefined),
    accept: (p) => {
      if (p.op === WORKSPACE_PROPOSE && p.input.files) onAccept(overlay(files, p.input));
    },
    runTool: probe.run,
  };

  const suggestions: HelperSuggestion[] = [
    ...(problems.length
      ? [{ label: t("uikit.agent_fix"), text: t("uikit.agent_fix_text"), send: true }]
      : []),
    { label: t("uikit.agent_check"), text: t("uikit.agent_check_text"), send: true },
    { label: t("uikit.agent_change"), text: t("uikit.agent_change_seed") },
  ];

  return (
    <>
      <AgentHelper
        project={project}
        env={env}
        memberId={memberId}
        workspace={workspace}
        storageKey={`ui:${itemId}`}
        context={null}
        suggestions={suggestions}
        introTitle={t("uikit.agent_title")}
        introBody={t("uikit.agent_body")}
        onAll={onAll}
        seed={seed}
        onFocusRequest={onFocusRequest}
      />
      {probe.node}
    </>
  );
}
