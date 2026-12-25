// What can be done with an annotation: one list for the lane's context menu, the list page's rows and the card.
import { useQueryClient } from "@tanstack/react-query";
import { Activity, ArrowUpRight, ExternalLink, Eye, EyeOff, Pencil, Trash2 } from "lucide-react";
import { type ActionList, copyAction } from "@/components/ui/action-menu";
import { type Annotation, canDelete, canEdit, entityPath, kindLabelKey } from "@/lib/annotations";
import { invalidateOp, type OpInput, useApi, useOpMutation } from "@/lib/api";
import { t } from "@/lib/i18n";
import { toast } from "@/lib/toast";
import type { AnnotationsHere } from "./context";

/** `a` as the input that creates it again. */
export const recreate = (a: Annotation): OpInput => ({
  project_id: a.project_id,
  text: a.text,
  starts_at: a.starts_at,
  ends_at: a.ends_at,
  scope: a.scope,
  ...(a.scope_id ? { scope_id: a.scope_id } : {}),
  env_id: a.env_id,
  tags: a.tags,
  color: a.color,
  ...(a.url ? { url: a.url } : {}),
});

export function useAnnotationOps() {
  const api = useApi();
  const qc = useQueryClient();
  const onError = (e: unknown) => void toast.error(e);
  const undoable = (run: () => Promise<unknown>, project_id: string) => () =>
    run().then(() => invalidateOp(qc, "annotations.create", { project_id }), onError);
  const ref = (a: Annotation) => ({ project_id: a.project_id, id: a.id });
  const hide = useOpMutation<Annotation>("annotations.hide", {
    onSuccess: (a) =>
      void toast.undo(
        t("ann.hidden_toast"),
        undoable(() => api.op("annotations.unhide", ref(a)), a.project_id),
      ),
    onError,
  });
  const unhide = useOpMutation<Annotation>("annotations.unhide", {
    onSuccess: () => void toast.success(t("ann.shown_toast")),
    onError,
  });
  const remove = useOpMutation<Annotation>("annotations.delete", {
    onSuccess: (a) =>
      void toast.undo(
        t("ann.deleted"),
        undoable(() => api.op("annotations.create", recreate(a)), a.project_id),
      ),
    onError,
  });
  return {
    hide: (a: Annotation) => hide.mutate(ref(a)),
    unhide: (a: Annotation) => unhide.mutate(ref(a)),
    remove: (a: Annotation) => remove.mutate(ref(a)),
    pending: hide.isPending || unhide.isPending || remove.isPending,
  };
}

export const envBaseOf = (here: AnnotationsHere) =>
  `/${here.org.slug}/${here.project.slug}/${here.env.slug}`;

/** The pages an annotation leads to: what it is about, its own link and its copies in Grafana. */
export function annotationLinks(a: Annotation, here: AnnotationsHere) {
  const entity = entityPath(a);
  return [
    entity && {
      id: "entity",
      label: t("ann.open_entity", { kind: t(kindLabelKey(a.kind)).toLowerCase() }),
      icon: <ArrowUpRight aria-hidden />,
      href: envBaseOf(here) + entity,
    },
    // written by people and by Grafana: only web links leave the page
    a.url &&
      /^https?:\/\//i.test(a.url) && {
        id: "link",
        label: t("ann.open_link"),
        icon: <ExternalLink aria-hidden />,
        href: a.url,
        newTab: true,
      },
    ...a.grafana.map(
      (g, i) =>
        !g.deleted &&
        g.url &&
        /^https?:\/\//i.test(g.url) && {
          id: `grafana-${i}`,
          label: t("ann.open_grafana"),
          icon: <Activity aria-hidden />,
          href: g.url,
          newTab: true,
        },
    ),
  ].filter((l) => !!l);
}

export function annotationActions(
  a: Annotation,
  here: AnnotationsHere,
  ops: ReturnType<typeof useAnnotationOps>,
): ActionList {
  return [
    here.canWrite &&
      canEdit(a) && {
        id: "edit",
        label: t("ann.edit_ellipsis"),
        icon: <Pencil aria-hidden />,
        onSelect: () => here.write(a),
      },
    ...annotationLinks(a, here),
    copyAction("copy-text", t("ann.copy_text"), a.text),
    here.canWrite &&
      (a.hidden
        ? {
            id: "unhide",
            label: t("ann.unhide"),
            icon: <Eye aria-hidden />,
            onSelect: () => ops.unhide(a),
          }
        : {
            id: "hide",
            label: t("ann.hide"),
            icon: <EyeOff aria-hidden />,
            onSelect: () => ops.hide(a),
          }),
    here.canWrite &&
      canDelete(a) && {
        id: "delete",
        label: t("ann.delete"),
        icon: <Trash2 aria-hidden />,
        destructive: true,
        confirm: "undo",
        onSelect: () => ops.remove(a),
      },
  ];
}
