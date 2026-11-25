import { useMutation, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useRouter } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { Section, SettingsPage } from "@/components/settings/kit";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { useApi } from "@/lib/api";
import { roleLabel, t } from "@/lib/i18n";
import { type Me, meQuery } from "@/lib/session";
import { toast } from "@/lib/toast";

export const Route = createFileRoute("/account/profile")({ component: Profile });

function Profile() {
  const { me } = Route.useRouteContext();
  const api = useApi();
  const qc = useQueryClient();
  const router = useRouter();
  const [name, setName] = useState(me.member.name ?? "");
  const save = useMutation({
    mutationFn: (n: string) => api.request<Me>("PATCH", "/me", { name: n }),
    onSuccess: (next) => {
      qc.setQueryData(meQuery(api).queryKey, next);
      void router.invalidate();
      toast.success(t("account.saved"));
    },
    onError: (e) => toast.error(e),
  });

  function submit(e: FormEvent) {
    e.preventDefault();
    save.mutate(name);
  }

  return (
    <SettingsPage title={t("account.profile")} description={t("account.profile_body")}>
      <Section title={t("account.details")} variant="flush">
        <form className="flex flex-col" onSubmit={submit}>
          <div className="flex max-w-md flex-col gap-5 p-4">
            <Field>
              <FieldLabel>{t("account.name")}</FieldLabel>
              <Input
                value={name}
                onChange={(e) => setName(e.target.value)}
                required
                maxLength={200}
              />
            </Field>
            <Field>
              <FieldLabel>{t("login.email")}</FieldLabel>
              <Input value={me.member.email} readOnly />
              <FieldDescription>{t("account.email_help")}</FieldDescription>
            </Field>
          </div>
          <div className="flex min-h-12 items-center justify-between gap-4 rounded-b-xl border-t bg-muted/50 px-4 py-2.5">
            <p className="text-meta text-muted-foreground" aria-live="polite">
              {name !== (me.member.name ?? "") ? t("settings.unsaved") : ""}
            </p>
            <Button type="submit" loading={save.isPending}>
              {t("common.save")}
            </Button>
          </div>
        </form>
      </Section>
      <Section
        title={t("account.memberships")}
        description={t("account.memberships_body")}
        variant="flush"
      >
        <ul className="divide-y">
          {me.orgs.map((o) => (
            <li key={o.id} className="flex items-center justify-between gap-3 px-4 py-3">
              <span className="flex min-w-0 flex-col">
                <span className="truncate font-medium text-body" title={o.name}>
                  {o.name}
                </span>
                <span className="text-meta text-muted-foreground">
                  {t("account.org_projects", { n: o.projects.length })}
                </span>
              </span>
              <Badge variant="outline" className="shrink-0">
                {roleLabel(o.role)}
              </Badge>
            </li>
          ))}
        </ul>
      </Section>
    </SettingsPage>
  );
}
