// The form in a dialog, for writing away from a chart: the toolbar, a tile's menu, the list, and every edit.
import {
  Dialog,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import type { Annotation } from "@/lib/annotations";
import { t } from "@/lib/i18n";
import type { AnnotationDraft, AnnotationsHere } from "./context";
import { AnnotationForm } from "./form";

export default function AnnotationDialog({
  here,
  of,
  open,
  onOpenChange,
}: {
  here: AnnotationsHere;
  of: AnnotationDraft | Annotation;
  open: boolean;
  onOpenChange: (open: boolean) => void;
}) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogPopup size="sm">
        <DialogHeader>
          <DialogTitle>{t("id" in of ? "ann.edit" : "ann.add")}</DialogTitle>
        </DialogHeader>
        <DialogPanel>
          <AnnotationForm here={here} of={of} onDone={() => onOpenChange(false)} />
        </DialogPanel>
      </DialogPopup>
    </Dialog>
  );
}
