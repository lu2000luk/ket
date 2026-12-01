// The real SDK survey renderer (`@ket/ui/survey`, a lazy chunk) in the dashboard (owner item 3h): the editor's live
// preview, which follows the open question and sends nothing, and "Take test survey", which runs the survey in a
// dialog against this environment and stores the answers as a test response (`surveys.submit_test`: flagged test,
// left out of the results unless test responses are shown).
import { RotateCcw } from "lucide-react";
import { type RefObject, useEffect, useRef, useState } from "react";
import { Panel } from "@/components/page";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogFooter,
  DialogHeader,
  DialogPanel,
  DialogPopup,
  DialogTitle,
} from "@/components/ui/dialog";
import { useOpMutation } from "@/lib/api";
import type { Question, Survey } from "@/lib/feedback";
import { t } from "@/lib/i18n";
import { activeSlot } from "@/lib/theme";

type Look = import("@ket/ui/feedback").Look;
type Handle = import("@ket/ui/survey").SurveyHandle;
type Options = import("@ket/ui/survey").SurveyOptions;
type Client = import("@ket/ui/survey").SurveyClient;

/** The env's look scheme, else the dashboard's own light or dark. */
const schemeOf = (look?: Look | null) =>
  look?.scheme === "dark" || look?.scheme === "light" ? look.scheme : activeSlot();

/** Mounts a survey in `el` (rebuilt when `key` changes); returns the live handle. */
function useSurvey(
  el: RefObject<HTMLDivElement | null>,
  key: string,
  make: () => {
    survey: { id: string; description: string | null; questions: Question[] };
    client: Client;
    o: Options;
  } | null,
) {
  const handle = useRef<Handle | null>(null);
  const makeRef = useRef(make);
  makeRef.current = make;
  // biome-ignore lint/correctness/useExhaustiveDependencies: `key` is the serialized input
  useEffect(() => {
    let gone = false;
    const timer = setTimeout(() => {
      void import("@ket/ui/survey").then((m) => {
        const box = el.current;
        const spec = makeRef.current();
        if (gone || !box || !spec) return;
        handle.current?.destroy();
        handle.current = m.createSurvey(
          // the renderer's types are the SDK's; the dashboard's question shape is the same JSON
          spec.survey as Parameters<typeof m.createSurvey>[0],
          spec.client,
          { container: box, inline: true, dismissible: false, ...spec.o },
        );
      });
    }, 80);
    return () => {
      gone = true;
      clearTimeout(timer);
      handle.current?.destroy();
      handle.current = null;
    };
  }, [key]);
  return handle;
}

export function SurveyPreview({
  questions,
  description,
  activeId,
  look,
  onStep,
}: {
  questions: Question[];
  description: string | null;
  activeId?: string;
  look?: Look | null;
  /** the preview moved to another question (Next, Back, logic) */
  onStep?: (id: string) => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const active = useRef(activeId);
  active.current = activeId;
  const step = useRef(onStep);
  step.current = onStep;
  const scheme = schemeOf(look);
  const handle = useSurvey(ref, JSON.stringify([questions, description, look, scheme]), () =>
    questions.length
      ? {
          survey: { id: "preview", description, questions },
          client: { submit: async () => ({}) },
          o: {
            autofocus: false,
            start: active.current,
            envLook: look,
            colorScheme: scheme,
            onStep: (id) => {
              if (id) {
                active.current = id;
                step.current?.(id);
              }
            },
          },
        }
      : null,
  );
  useEffect(() => {
    if (activeId) handle.current?.goTo(activeId);
  }, [activeId, handle]);
  return (
    <Panel className="flex flex-col overflow-hidden">
      <div className="flex h-10 items-center gap-2 border-b ps-4 pe-2">
        <span className="me-auto font-medium text-meta text-muted-foreground">
          {t("fb.preview")}
        </span>
        <Button
          type="button"
          size="icon-sm"
          variant="ghost"
          aria-label={t("fb.preview_restart")}
          onClick={() => questions[0] && handle.current?.goTo(questions[0].id)}
        >
          <RotateCcw aria-hidden />
        </Button>
      </div>
      <div className="flex min-h-80 items-start justify-center bg-muted/40 p-6">
        <div ref={ref} data-testid="survey-preview" className="w-full max-w-[380px]" />
      </div>
    </Panel>
  );
}

/** "Take test survey": the survey in a dialog; its answers are stored as a test response in this env. */
export function TestSurveyDialog({
  s,
  envId,
  look,
  open,
  unsaved,
  onOpenChange,
}: {
  s: Survey;
  envId: string;
  look?: Look | null;
  open: boolean;
  /** the editor holds unsaved edits, which this run does not include */
  unsaved?: boolean;
  onOpenChange: (open: boolean) => void;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const [run, setRun] = useState(0);
  const [done, setDone] = useState(false);
  const submit = useOpMutation("surveys.submit_test");
  const send = useRef(submit.mutateAsync);
  send.current = submit.mutateAsync;
  const scheme = schemeOf(look);
  useSurvey(ref, JSON.stringify([open, run, s.questions, s.description, look, scheme]), () =>
    open
      ? {
          survey: { id: s.id, description: s.description, questions: s.questions },
          client: {
            submit: (_survey, answers) => send.current({ env_id: envId, survey_id: s.id, answers }),
          },
          o: {
            autofocus: true,
            envLook: look,
            colorScheme: scheme,
            onSubmit: () => setDone(true),
          },
        }
      : null,
  );
  return (
    <Dialog
      open={open}
      onOpenChange={(o) => {
        onOpenChange(o);
        if (!o) setDone(false);
      }}
    >
      <DialogPopup size="md">
        <DialogHeader>
          <DialogTitle>{t("fb.test_title", { name: s.name })}</DialogTitle>
        </DialogHeader>
        <DialogPanel>
          {unsaved && (
            <p className="mb-3 text-meta text-muted-foreground">{t("fb.test_unsaved")}</p>
          )}
          <div className="flex min-h-64 justify-center rounded-xl bg-muted/40 p-6">
            <div ref={ref} data-testid="survey-test" className="w-full max-w-[380px]" />
          </div>
        </DialogPanel>
        {done && (
          <DialogFooter className="items-center">
            <p className="me-auto text-meta text-muted-foreground" role="status">
              {t("fb.test_saved")}
            </p>
            <Button
              variant="outline"
              onClick={() => {
                setDone(false);
                setRun((n) => n + 1);
              }}
            >
              {t("fb.test_again")}
            </Button>
          </DialogFooter>
        )}
      </DialogPopup>
    </Dialog>
  );
}
