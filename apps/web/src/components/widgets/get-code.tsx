// "Get code" of the widget studio: snippets for a script tag, npm `@ket/js`, `@ket/react` and Next (`@ket/next`),
// prefilled with a public key of this env and the widget's options. The look is served by the dashboard, so the
// snippets leave it out unless it is pinned in code (then it wins and dashboard edits stop applying there).
import { Code } from "lucide-react";
import { useState } from "react";
import { CodeBlock } from "@/components/settings/kit";
import { CopyButton } from "@/components/shares/share-dialog";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
  DialogTrigger,
} from "@/components/ui/dialog";
import {
  Select,
  SelectItem,
  SelectPopup,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { Switch } from "@/components/ui/switch";
import { Tabs, TabsList, TabsPanel, TabsTab } from "@/components/ui/tabs";
import { useOpMutation, useOpQuery } from "@/lib/api";
import { t } from "@/lib/i18n";
import type { ApiKey } from "@/lib/keys";
import { toast } from "@/lib/toast";
import { type Look, snippets, type Widget } from "@/lib/widgets";

const TABS = [
  ["script", "widgets.code_script"],
  ["npm", "widgets.code_npm"],
  ["react", "widgets.code_react"],
  ["next", "widgets.code_next"],
] as const;

export function GetCode({
  widget,
  look,
  orgId,
  env,
  canCreateKey,
}: {
  widget: Widget;
  look: Look | null;
  orgId: string;
  env: { id: string; name: string };
  canCreateKey: boolean;
}) {
  return (
    <Dialog>
      <DialogTrigger render={<Button variant="outline" />}>
        <Code aria-hidden />
        {t("widgets.get_code")}
      </DialogTrigger>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("widgets.get_code")}</DialogTitle>
        </DialogHeader>
        <DialogPanel>
          <Body widget={widget} look={look} orgId={orgId} env={env} canCreateKey={canCreateKey} />
        </DialogPanel>
      </DialogPopup>
    </Dialog>
  );
}

function Body({
  widget,
  look,
  orgId,
  env,
  canCreateKey,
}: {
  widget: Widget;
  look: Look | null;
  orgId: string;
  env: { id: string; name: string };
  canCreateKey: boolean;
}) {
  const keys = useOpQuery<{ keys: ApiKey[] }>(
    "keys.list",
    { org_id: orgId, kind: "pk", env_id: env.id },
    { retry: false },
  );
  const [created, setCreated] = useState<ApiKey | null>(null);
  const [picked, setPicked] = useState<string | null>(null);
  const [pin, setPin] = useState(false);
  const create = useOpMutation<ApiKey>("keys.create", {
    onSuccess: (k) => setCreated(k),
    onError: (e) => toast.error(e),
  });
  const live = (keys.data?.keys ?? []).filter((k) => !k.revoked_at);
  const chosen = live.find((k) => k.id === picked) ?? live[0];
  // a token is readable only right after it was created; otherwise its prefix shows where to paste it
  const pk = created?.token ?? (chosen ? `${chosen.display_prefix}…` : "ket_pk_…");
  const host = typeof window === "undefined" ? "https://ket.example.com" : window.location.origin;
  const code = snippets({ widget, host, pk, look: pin ? look : null });
  return (
    <div className="flex flex-col gap-4">
      <div className="flex flex-wrap items-end gap-x-4 gap-y-3">
        {created ? (
          <p className="text-body">
            {t("widgets.key_created", { name: created.name })}{" "}
            <span className="text-muted-foreground">{t("widgets.key_once")}</span>
          </p>
        ) : live.length > 0 ? (
          <div className="flex flex-col gap-1.5">
            <span className="font-medium text-muted-foreground text-sm" id="gc-key">
              {t("widgets.public_key")}
            </span>
            <Select
              items={live.map((k) => ({ value: k.id, label: `${k.name} · ${k.display_prefix}…` }))}
              value={chosen?.id ?? null}
              onValueChange={(v) => setPicked(v as string)}
            >
              <SelectTrigger aria-labelledby="gc-key" className="w-72">
                <SelectValue />
              </SelectTrigger>
              <SelectPopup>
                {live.map((k) => (
                  <SelectItem key={k.id} value={k.id}>
                    {k.name} · <span className="font-mono">{k.display_prefix}…</span>
                  </SelectItem>
                ))}
              </SelectPopup>
            </Select>
            <span className="text-meta text-muted-foreground">{t("widgets.key_paste")}</span>
          </div>
        ) : (
          !keys.isPending && (
            <p className="text-body text-muted-foreground">
              {t(keys.isError ? "widgets.keys_failed" : "widgets.no_key")}
            </p>
          )
        )}
        {!created && canCreateKey && (
          <Button
            variant="outline"
            loading={create.isPending}
            onClick={() =>
              create.mutate({
                org_id: orgId,
                kind: "pk",
                env_id: env.id,
                name: t("widgets.key_name", { env: env.name }),
              })
            }
          >
            {t("widgets.new_key")}
          </Button>
        )}
      </div>
      {look && (
        <label htmlFor="gc-pin-switch" className="flex items-start gap-3 text-sm">
          <Switch
            id="gc-pin-switch"
            checked={pin}
            onCheckedChange={setPin}
            aria-label={t("widgets.pin_look")}
            aria-describedby="gc-pin"
          />
          <span className="flex flex-col gap-0.5" aria-hidden>
            {t("widgets.pin_look")}
            <span id="gc-pin" className="text-meta text-muted-foreground">
              {t("widgets.pin_look_hint")}
            </span>
          </span>
        </label>
      )}
      <Tabs defaultValue="script">
        <TabsList>
          {TABS.map(([id, label]) => (
            <TabsTab key={id} value={id}>
              {t(label)}
            </TabsTab>
          ))}
        </TabsList>
        {TABS.map(([id, label]) => (
          <TabsPanel key={id} value={id} className="flex flex-col gap-2">
            <div className="flex justify-end">
              <CopyButton text={code[id]} label={t("widgets.copy", { what: t(label) })} />
            </div>
            <CodeBlock label={t(label)} text={code[id]} copyButton={false} />
          </TabsPanel>
        ))}
      </Tabs>
    </div>
  );
}
