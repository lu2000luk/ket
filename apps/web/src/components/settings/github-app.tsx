// Connecting GitHub with an App of one's own (14 §4.1, §8): Ket posts the App's manifest to GitHub, GitHub sends the
// owner back with a code, Ket turns it into the App's keys, and the App is installed on the repositories Ket may use.
// Every step can be done again: a half-finished install keeps its name and only repeats what is missing.
import type { Schemas } from "@ket/api";
import { useQueryClient } from "@tanstack/react-query";
import { useNavigate } from "@tanstack/react-router";
import { Check, ExternalLink, LoaderCircle } from "lucide-react";
import { type FormEvent, useEffect, useRef, useState } from "react";
import { BrandIcon } from "@/components/brand-icons";
import { ErrorFix } from "@/components/error-fix";
import { OptionalField, OptionalFields } from "@/components/optional-field";
import { Panel } from "@/components/page";
import { ChoiceField } from "@/components/scripts/parts";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { invalidateOp, type OpInput, useApi, useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";

type Install = Schemas["Integration"];

/** The form GitHub's manifest page takes, sent as a page navigation (GitHub answers with a page, never to a fetch). */
export function postManifest(url: string, manifest: unknown) {
  const form = document.createElement("form");
  form.method = "post";
  form.action = url;
  const field = document.createElement("input");
  field.type = "hidden";
  field.name = "manifest";
  field.value = JSON.stringify(manifest);
  form.append(field);
  document.body.append(form);
  form.submit();
}

/** Asks for the manifest and leaves for GitHub. */
function useLeave() {
  const api = useApi();
  return async (scope: OpInput, id: string, page: string, owner?: string) => {
    const r = await api.op<Schemas["IntegrationsGithubAppManifestOutput"]>(
      "integrations.github_app_manifest",
      {
        ...scope,
        id,
        redirect_url: `${window.location.origin}${page}/${id}`,
        ...(owner ? { owner } : {}),
      },
    );
    postManifest(r.url ?? "", r.manifest);
  };
}

export function GitHubAppForm({
  scopes,
  page,
}: {
  /** where the install can live, the first one by default */
  scopes: { value: string; label: string; scope: OpInput }[];
  /** the integrations page GitHub comes back to */
  page: string;
}) {
  const api = useApi();
  const qc = useQueryClient();
  const leave = useLeave();
  const [name, setName] = useState("github");
  const [where, setWhere] = useState(scopes[0].value);
  const [owner, setOwner] = useState("");
  const [host, setHost] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<unknown>(null);
  // a first try made the install: the next one goes on with it
  const made = useRef<Install | null>(null);
  const scope = scopes.find((s) => s.value === where)?.scope ?? scopes[0].scope;

  async function submit(e: FormEvent) {
    e.preventDefault();
    e.stopPropagation();
    setBusy(true);
    setError(null);
    try {
      const config = { auth: "app", ...(host.trim() ? { base_url: host.trim() } : {}) };
      made.current = made.current
        ? await api.op<Install>("integrations.update", {
            ...scope,
            id: made.current.id,
            name,
            config,
          })
        : await api.op<Install>("integrations.create", { ...scope, kind: "github", name, config });
      void invalidateOp(qc, "integrations.list");
      await leave(scope, made.current.id ?? "", page, owner.trim());
      // still busy: the page is on its way to GitHub
    } catch (err) {
      setError(err);
      setBusy(false);
    }
  }

  return (
    <form className="flex flex-col gap-5" onSubmit={submit}>
      <Field>
        <FieldLabel>{t("integrations.name")}</FieldLabel>
        <Input
          required
          value={name}
          onChange={(e) => setName(e.target.value)}
          className="font-mono"
        />
        <FieldDescription>{t("integrations.name_help")}</FieldDescription>
      </Field>
      {scopes.length > 1 && (
        <ChoiceField
          label={t("integrations.scope_here")}
          value={where}
          // an install stays where it was made
          onChange={(v) => !made.current && setWhere(v)}
          choices={scopes}
        />
      )}
      <Field>
        <FieldLabel>{t("gha.owner")}</FieldLabel>
        <Input
          value={owner}
          onChange={(e) => setOwner(e.target.value)}
          placeholder="acme"
          pattern="[A-Za-z0-9\-]+"
          className="font-mono"
        />
        <FieldDescription>{t("gha.owner_help")}</FieldDescription>
      </Field>
      <OptionalFields>
        <OptionalField label={t("gha.host")} set={host !== ""}>
          <Field>
            <FieldLabel>{t("gha.host")}</FieldLabel>
            <Input
              type="url"
              value={host}
              onChange={(e) => setHost(e.target.value)}
              placeholder="https://github.example.com/api/v3"
              className="font-mono"
            />
            <FieldDescription>{t("gha.host_help")}</FieldDescription>
          </Field>
        </OptionalField>
      </OptionalFields>
      <ErrorFix error={error} className="text-body" />
      <div>
        <Button type="submit" loading={busy}>
          <BrandIcon name="github" />
          {t("gha.go")}
        </Button>
      </div>
    </form>
  );
}

const str = (v: unknown) => (typeof v === "string" ? v : "");

/** GitHub's page to choose the App's repositories, from what the install knows of its App. */
export function installUrl(config: Record<string, unknown> | undefined): string | null {
  const slug = str(config?.app_slug);
  if (!slug) return null;
  const base = str(config?.base_url).replace(/\/api\/v3\/?$/, "");
  return base
    ? `${base}/github-apps/${slug}/installations/new`
    : `https://github.com/apps/${slug}/installations/new`;
}

const POLL_MS = 4000;
/** so many misses are more than somebody still choosing repositories */
const MISSES = 5;

/**
 * The rest of the wizard on the install's own page: GitHub's answer turned into the App's keys, then the wait until the
 * App is on some repositories. Nothing once it is.
 */
export function GitHubAppSteps({
  install,
  scope,
  target,
  page,
}: {
  install: Install;
  /** the place it is seen from, to read */
  scope: OpInput;
  /** its own level, to write */
  target: OpInput;
  page: string;
}) {
  const navigate = useNavigate();
  const leave = useLeave();
  const id = install.id ?? "";
  const [back] = useState(() => {
    const q = new URLSearchParams(window.location.search);
    return { code: q.get("code"), state: q.get("state") };
  });
  const [leaving, setLeaving] = useState(false);
  const [leaveError, setLeaveError] = useState<unknown>(null);
  const complete = useOpMutation<Schemas["IntegrationsGithubAppCompleteOutput"]>(
    "integrations.github_app_complete",
  );
  const { mutate } = complete;
  const sent = useRef(false);
  useEffect(() => {
    // GitHub's code works once: sent once, and gone from the address so that a reload does not send it again
    if (!back.code || !back.state || sent.current) return;
    sent.current = true;
    mutate({ ...target, code: back.code, state: back.state });
    void navigate({ to: ".", search: {} as never, replace: true });
  }, [back, mutate, navigate, target]);

  const config = install.config ?? {};
  const ready = !!config.app_id && !!install.credential_keys?.includes("private_key");
  // GitHub knows where the App is installed: ask until it names a repository
  const repos = useOpQuery<Schemas["ForgesReposOutput"]>(
    "forges.repos",
    { ...scope, id, limit: 1 },
    {
      enabled: ready && install.status !== "ok",
      retry: false,
      refetchInterval: (q) => (q.state.data ? false : POLL_MS),
    },
  );
  const check = useOpMutation("integrations.check_now");
  const { mutate: checkNow } = check;
  const installed = !!repos.data;
  // the install's status follows at once instead of at the next periodic check
  const checked = useRef(false);
  useEffect(() => {
    if (!installed || checked.current) return;
    checked.current = true;
    checkNow({ ...target, id });
  }, [installed, checkNow, target, id]);

  const again = () => {
    setLeaving(true);
    setLeaveError(null);
    leave(target, id, page).catch((e) => {
      setLeaveError(e);
      setLeaving(false);
    });
  };
  const url = complete.data?.install_url ?? installUrl(config);

  if (complete.isError || (!ready && !complete.isPending && !back.code))
    return (
      <Panel className="flex flex-wrap items-center gap-3 p-4 text-body">
        <span className="me-auto min-w-0">
          <span className="font-medium">
            {t(complete.isError ? "gha.finish_failed" : "gha.create")}
          </span>
          <ErrorFix error={complete.error ?? leaveError} className="block pt-1 text-meta" />
        </span>
        <Button loading={leaving} onClick={again}>
          {t(complete.isError ? "gha.finish_again" : "gha.go")}
        </Button>
      </Panel>
    );
  if (!ready)
    return (
      <Panel role="status" className="flex items-center gap-2 p-4 text-body">
        <LoaderCircle
          aria-hidden
          className="size-4 animate-spin text-muted-foreground motion-reduce:animate-none"
        />
        {t("gha.finishing")}
      </Panel>
    );
  if (install.status === "ok" || !url) return null;
  return (
    <Panel role="status" className="flex min-h-16 flex-wrap items-center gap-3 p-4 text-body">
      <span className="me-auto flex min-w-0 flex-col gap-0.5">
        <span className="font-medium">
          {t(installed ? "gha.installed" : "gha.created", { slug: str(config.app_slug) })}
        </span>
        {!installed && (
          <span className="text-meta text-muted-foreground">
            {repos.isError && repos.errorUpdateCount > MISSES
              ? repos.error.message
              : t("gha.install")}
          </span>
        )}
      </span>
      {installed ? (
        <Check aria-hidden className="size-4 text-success-foreground" />
      ) : (
        <Button render={<a href={url} target="_blank" rel="noreferrer" />}>
          {t("gha.install_button")}
          <ExternalLink aria-hidden />
        </Button>
      )}
    </Panel>
  );
}
