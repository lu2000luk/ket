import { useMutation, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useRouter } from "@tanstack/react-router";
import { type FormEvent, useState } from "react";
import { PageHeader } from "@/components/page";
import { Button } from "@/components/ui/button";
import { Card, CardDescription, CardHeader, CardPanel, CardTitle } from "@/components/ui/card";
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
    <>
      <PageHeader title={t("account.profile")} />
      <Card>
        <CardPanel>
          <form className="flex flex-col gap-4" onSubmit={submit}>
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
            <div>
              <Button type="submit" loading={save.isPending}>
                {t("common.save")}
              </Button>
            </div>
          </form>
        </CardPanel>
      </Card>
      <Card>
        <CardHeader>
          <CardTitle>{t("account.memberships")}</CardTitle>
          <CardDescription>{t("account.memberships_body")}</CardDescription>
        </CardHeader>
        <CardPanel>
          <ul className="flex flex-col gap-2 text-sm">
            {me.orgs.map((o) => (
              <li key={o.id} className="flex justify-between gap-3">
                <span className="min-w-0 truncate" title={o.name}>
                  {o.name}
                </span>
                <span className="shrink-0 text-muted-foreground">{roleLabel(o.role)}</span>
              </li>
            ))}
          </ul>
        </CardPanel>
      </Card>
    </>
  );
}
