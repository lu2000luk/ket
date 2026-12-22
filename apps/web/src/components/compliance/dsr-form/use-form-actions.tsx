// What can be done to a data request form besides editing it, the same in the list's row menus and in the builder's
// header: open and copy its page, get the code, publish, rename, duplicate, close, delete. Render `dialogs` once.
import { useNavigate, useParams } from "@tanstack/react-router";
import {
  CirclePause,
  Code,
  CopyPlus,
  ExternalLink,
  Inbox,
  Pencil,
  Rocket,
  Trash2,
} from "lucide-react";
import { type ReactNode, useState } from "react";
import { useSave } from "@/components/settings/kit";
import { type ActionList, copyAction } from "@/components/ui/action-menu";
import type { DataRequestForm } from "@/lib/dsr";
import { t } from "@/lib/i18n";
import { GetCodeDialog, NameDialog } from "./dialogs";

export type FormHead = Pick<
  DataRequestForm,
  "id" | "name" | "slug" | "status" | "url" | "unpublished_changes"
>;
type Open = { what: "rename" | "duplicate" | "code"; form: FormHead } | null;

export function useFormActions({
  envId,
  canWrite,
  onRename,
  onDeleted,
}: {
  envId: string;
  canWrite: boolean;
  /** the builder keeps name and address in its draft; the list saves them */
  onRename?: (v: { name: string; slug: string }) => void;
  onDeleted?: () => void;
}): {
  actions: (f: FormHead, opts?: { publish?: boolean }) => ActionList;
  dialogs: ReactNode;
  getCode: (f: FormHead) => void;
} {
  const params = useParams({ strict: false }) as { org: string; project: string; env: string };
  const navigate = useNavigate();
  const [open, setOpen] = useState<Open>(null);
  // the closing dialog keeps its form while it fades
  const [last, setLast] = useState<Open>(null);
  if (open && open !== last) setLast(open);
  const shown = open ?? last;
  const close = () => setOpen(null);
  const edit = (id: string, search: { tab?: string } = {}) =>
    void navigate({
      to: "/$org/$project/$env/compliance/requests/forms/$formId",
      params: { ...params, formId: id },
      search: search as never,
    });
  const rename = useSave("dsr_forms.update", close);
  const duplicate = useSave<DataRequestForm>(
    "dsr_forms.duplicate",
    (f) => {
      close();
      edit(f.id ?? "");
    },
    t("dsrf.duplicated"),
  );
  const publish = useSave("dsr_forms.publish", undefined, t("dsrf.published"));
  const shut = useSave("dsr_forms.close", undefined, t("dsrf.closed"));
  const remove = useSave("dsr_forms.delete", onDeleted, t("dsrf.deleted"));
  const base = `/${params.org}/${params.project}/${params.env}/compliance/requests`;

  const actions = (f: FormHead, opts: { publish?: boolean } = {}): ActionList => {
    const name = f.name ?? "";
    const id = { env_id: envId, id: f.id };
    return [
      f.status === "published" &&
        !!f.url && {
          id: "page",
          label: t("dsrf.open_page"),
          icon: <ExternalLink aria-hidden />,
          href: f.url,
          newTab: true,
        },
      copyAction("copy-url", t("dsrf.copy_url"), f.url ?? ""),
      {
        id: "code",
        label: t("dsrf.get_code"),
        icon: <Code aria-hidden />,
        onSelect: () => setOpen({ what: "code", form: f }),
      },
      {
        id: "inbox",
        label: t("dsrf.submissions"),
        icon: <Inbox aria-hidden />,
        href: `${base}/inbox?form=${f.id}`,
      },
      "separator",
      canWrite &&
        !!opts.publish &&
        (f.status !== "published" || !!f.unpublished_changes) && {
          id: "publish",
          label: f.status === "closed" ? t("dsrf.reopen") : t("dsrf.publish"),
          icon: <Rocket aria-hidden />,
          onSelect: () => publish.mutate(id),
        },
      canWrite && {
        id: "rename",
        label: t("dsrf.rename"),
        icon: <Pencil aria-hidden />,
        onSelect: () => setOpen({ what: "rename", form: f }),
      },
      canWrite && {
        id: "duplicate",
        label: t("dsrf.duplicate"),
        icon: <CopyPlus aria-hidden />,
        onSelect: () => setOpen({ what: "duplicate", form: f }),
      },
      canWrite &&
        f.status === "published" && {
          id: "close",
          label: t("dsrf.close"),
          icon: <CirclePause aria-hidden />,
          confirm: { title: t("dsrf.close_title", { name }), description: t("dsrf.close_body") },
          onSelect: () => shut.mutateAsync(id),
        },
      canWrite && {
        id: "delete",
        label: t("dsrf.delete"),
        icon: <Trash2 aria-hidden />,
        destructive: true,
        confirm: {
          title: t("dsrf.delete_title", { name }),
          description: t("dsrf.delete_body"),
          typed: name,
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
        form={shown.form}
        pending={rename.isPending}
        onSubmit={(v) => {
          if (!onRename) return rename.mutate({ env_id: envId, id: shown.form.id, ...v });
          onRename(v);
          close();
        }}
      />
      <NameDialog
        title={t("dsrf.duplicate")}
        action={t("dsrf.duplicate")}
        open={open?.what === "duplicate"}
        onOpenChange={(o) => !o && close()}
        base={t("dsrf.copy_name", { name: shown.form.name ?? "" })}
        pending={duplicate.isPending}
        onSubmit={(v) => duplicate.mutate({ env_id: envId, id: shown.form.id, ...v })}
      />
      <GetCodeDialog
        envId={envId}
        formId={shown.form.id ?? ""}
        open={open?.what === "code"}
        onOpenChange={(o) => !o && close()}
        onOrigins={() => {
          close();
          edit(shown.form.id ?? "", { tab: "protection" });
        }}
      />
    </>
  );
  return { actions, dialogs, getCode: (form) => setOpen({ what: "code", form }) };
}
