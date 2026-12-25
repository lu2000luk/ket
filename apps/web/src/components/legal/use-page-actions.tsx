// What can be done to a legal request page besides editing it, the same in the list's row menus and in the builder's
// header: open and copy its address, get the code, publish, rename, close, delete. Render `dialogs` once.
import { useNavigate } from "@tanstack/react-router";
import { CirclePause, Code, ExternalLink, Inbox, Pencil, Rocket, Trash2 } from "lucide-react";
import { type ReactNode, useState } from "react";
import { NameDialog, Snippets } from "@/components/compliance/dsr-form/dialogs";
import { Loaded, useSave } from "@/components/settings/kit";
import { type ActionList, copyAction } from "@/components/ui/action-menu";
import {
  Dialog,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { useOpQuery } from "@/lib/api";
import type { EmbedCode } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import type { PageTabId, RequestPage } from "@/lib/legal-page";
import { useLegal } from "./parts";

export type PageHead = Pick<RequestPage, "id" | "name" | "slug" | "status" | "url" | "changed">;
type Open = { what: "rename" | "code"; page: PageHead } | null;

export function usePageActions({
  onRename,
  onDeleted,
}: {
  /** the builder keeps name and address in its draft; the list saves them */
  onRename?: (v: { name: string; slug: string }) => void;
  onDeleted?: () => void;
} = {}): {
  actions: (p: PageHead, opts?: { publish?: boolean }) => ActionList;
  dialogs: ReactNode;
  getCode: (p: PageHead) => void;
} {
  const { pid, base, params, canAdmin } = useLegal();
  const navigate = useNavigate();
  const [open, setOpen] = useState<Open>(null);
  // the closing dialog keeps its page while it fades
  const [last, setLast] = useState<Open>(null);
  if (open && open !== last) setLast(open);
  const shown = open ?? last;
  const close = () => setOpen(null);
  const rename = useSave("legal_request_pages.update", close);
  const publish = useSave("legal_request_pages.publish", undefined, t("dsrf.published"));
  const shut = useSave("legal_request_pages.close", undefined, t("lgb.closed"));
  const remove = useSave("legal_request_pages.delete", onDeleted, t("lgb.deleted"));

  const actions = (p: PageHead, opts: { publish?: boolean } = {}): ActionList => {
    const id = { project_id: pid, id: p.id };
    return [
      p.status === "published" && {
        id: "page",
        label: t("dsrf.open_page"),
        icon: <ExternalLink aria-hidden />,
        href: p.url,
        newTab: true,
      },
      copyAction("copy-url", t("dsrf.copy_url"), p.url),
      {
        id: "code",
        label: t("dsrf.get_code"),
        icon: <Code aria-hidden />,
        onSelect: () => setOpen({ what: "code", page: p }),
      },
      {
        id: "requests",
        label: t("lg.tab_requests"),
        icon: <Inbox aria-hidden />,
        href: `${base}/requests?page=${p.id}&status=all`,
      },
      "separator",
      canAdmin &&
        !!opts.publish &&
        (p.status !== "published" || p.changed) && {
          id: "publish",
          label: p.status === "closed" ? t("dsrf.reopen") : t("dsrf.publish"),
          icon: <Rocket aria-hidden />,
          onSelect: () => publish.mutate(id),
        },
      canAdmin && {
        id: "rename",
        label: t("dsrf.rename"),
        icon: <Pencil aria-hidden />,
        onSelect: () => setOpen({ what: "rename", page: p }),
      },
      canAdmin &&
        p.status === "published" && {
          id: "close",
          label: t("dsrf.close"),
          icon: <CirclePause aria-hidden />,
          confirm: {
            title: t("dsrf.close_title", { name: p.name }),
            description: t("lgb.close_body"),
          },
          onSelect: () => shut.mutateAsync(id),
        },
      canAdmin && {
        id: "delete",
        label: t("lgb.delete"),
        icon: <Trash2 aria-hidden />,
        destructive: true,
        confirm: {
          title: t("dsrf.delete_title", { name: p.name }),
          description: t("lgb.delete_body"),
          typed: p.name,
        },
        onSelect: () => remove.mutateAsync(id),
      },
    ];
  };

  const dialogs = shown && (
    <>
      <NameDialog
        title={t("dsrf.rename")}
        action={t("common.save")}
        open={open?.what === "rename"}
        onOpenChange={(o) => !o && close()}
        form={shown.page}
        pending={rename.isPending}
        onSubmit={(v) => {
          if (!onRename) return rename.mutate({ project_id: pid, id: shown.page.id, ...v });
          onRename(v);
          close();
        }}
      />
      <CodeDialog
        id={shown.page.id}
        open={open?.what === "code"}
        onOpenChange={(o) => !o && close()}
        onOrigins={() => {
          close();
          void navigate({
            to: "/$org/$project/$env/compliance/legal/pages/$pageId",
            params: { ...params, pageId: shown.page.id },
            search: { tab: "protection" satisfies PageTabId },
          });
        }}
      />
    </>
  );
  return { actions, dialogs, getCode: (page) => setOpen({ what: "code", page }) };
}

function CodeDialog({
  id,
  open,
  onOpenChange,
  onOrigins,
}: {
  id: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onOrigins: () => void;
}) {
  const { pid } = useLegal();
  const q = useOpQuery<EmbedCode>(
    "legal_request_pages.embed_code",
    { project_id: pid, id },
    { enabled: open },
  );
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="lg">
        <DialogHeader>
          <DialogTitle>{t("dsrf.get_code")}</DialogTitle>
        </DialogHeader>
        <DialogPanel>
          <Loaded q={q}>{(code) => <Snippets code={code} onOrigins={onOrigins} />}</Loaded>
        </DialogPanel>
      </DialogPopup>
    </Dialog>
  );
}
