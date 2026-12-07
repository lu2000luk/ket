defmodule Ket.Ops.UiKit.StarterFiles do
  @moduledoc false
  # The UI Kit starters (19 §13.1): per shown kind the default scaffold as editable source plus six designs
  # (Minimal, Soft, Glass, Bold, Compact, Playful). A design is a set of Tailwind classes over the look tokens
  # (`bg-ket-surface`, `text-ket-accent-fg`, `rounded-ket`, …) and an enter motion, filled into one TSX template
  # per kind, so every starter follows its kind's contract (19 §3) and the env's look.
  alias Ket.Ops.UiKit.Scaffold

  @kinds ~w(consent_banner survey feedback_widget crash_dialog in_app)
  @designs ~w(minimal soft glass bold compact playful)

  @base %{
    "panel" => "bg-ket-surface text-ket-fg border border-ket-line rounded-ket p-4",
    "title" => "text-sm font-semibold",
    "body" => "text-sm text-ket-muted",
    "primary" =>
      "rounded-ket bg-ket-accent px-3 py-1.5 text-sm font-medium text-ket-accent-fg focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
    "secondary" =>
      "rounded-ket px-3 py-1.5 text-sm font-medium text-ket-fg hover:bg-ket-line focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
    "field" =>
      "w-full rounded-ket border border-ket-border bg-ket-surface p-2 text-sm text-ket-fg placeholder:text-ket-muted",
    "chip" =>
      "rounded-ket border border-ket-border px-2.5 py-1 text-xs text-ket-fg aria-pressed:border-ket-accent aria-pressed:bg-ket-accent aria-pressed:text-ket-accent-fg",
    "motion" => "fade"
  }

  @design %{
    "minimal" => %{"title_" => "Minimal"},
    "soft" => %{
      "title_" => "Soft",
      "panel" =>
        "bg-ket-surface text-ket-fg rounded-[calc(var(--ket-radius)*1.5)] p-5 ring-1 ring-ket-line",
      "primary" =>
        "rounded-full bg-ket-accent px-4 py-2 text-sm font-medium text-ket-accent-fg focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "secondary" =>
        "rounded-full px-4 py-2 text-sm font-medium text-ket-muted hover:text-ket-fg focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "motion" => "spring-subtle"
    },
    "glass" => %{
      "title_" => "Glass",
      "panel" =>
        "bg-ket-surface/75 backdrop-blur-xl text-ket-fg border border-ket-line/60 rounded-ket p-5",
      "field" =>
        "w-full rounded-ket border border-ket-line bg-ket-surface/60 p-2 text-sm text-ket-fg placeholder:text-ket-muted",
      "motion" => "scale"
    },
    "bold" => %{
      "title_" => "Bold",
      "panel" => "bg-ket-fg text-ket-surface rounded-ket p-5",
      "title" => "text-base font-bold",
      "body" => "text-sm opacity-80",
      "primary" =>
        "rounded-ket bg-ket-accent px-4 py-2 text-sm font-bold uppercase tracking-wide text-ket-accent-fg focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "secondary" =>
        "rounded-ket border border-current px-4 py-2 text-sm font-bold uppercase tracking-wide focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "field" =>
        "w-full rounded-ket border-2 border-current bg-transparent p-2 text-sm placeholder:opacity-70",
      "motion" => "slide"
    },
    "compact" => %{
      "title_" => "Compact",
      "panel" => "bg-ket-surface text-ket-fg border border-ket-line rounded-ket p-3",
      "title" => "text-xs font-semibold",
      "body" => "text-xs text-ket-muted",
      "primary" =>
        "rounded-ket bg-ket-accent px-2.5 py-1 text-xs font-medium text-ket-accent-fg focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "secondary" =>
        "rounded-ket px-2.5 py-1 text-xs font-medium text-ket-fg hover:bg-ket-line focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "field" =>
        "w-full rounded-ket border border-ket-border bg-ket-surface p-1.5 text-xs text-ket-fg placeholder:text-ket-muted",
      "motion" => "fade-fast"
    },
    "playful" => %{
      "title_" => "Playful",
      "panel" => "bg-ket-surface text-ket-fg border-2 border-ket-accent rounded-3xl p-5",
      "title" => "text-base font-bold",
      "primary" =>
        "rounded-full bg-ket-accent px-5 py-2 text-sm font-bold text-ket-accent-fg transition-transform active:scale-95 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "secondary" =>
        "rounded-full px-4 py-2 text-sm font-semibold text-ket-fg hover:bg-ket-line focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ket-accent",
      "chip" =>
        "rounded-full border-2 border-ket-border px-3 py-1 text-xs font-semibold text-ket-fg aria-pressed:border-ket-accent aria-pressed:bg-ket-accent aria-pressed:text-ket-accent-fg",
      "motion" => "spring-bouncy"
    }
  }

  @kind_titles %{
    "consent_banner" => "consent banner",
    "survey" => "survey",
    "feedback_widget" => "feedback widget",
    "crash_dialog" => "crash dialog",
    "in_app" => "in-app message"
  }

  @doc "The kinds with starters and the design keys."
  def kinds, do: @kinds
  def designs, do: @designs

  @doc "Every starter: `%{id, kind, design, title, files}` (files: relative path => content)."
  def all(kind \\ nil) do
    for k <- @kinds, kind in [nil, k], d <- ["default" | @designs], do: get!("#{k}/#{d}")
  end

  @doc "The starter `id` (`<kind>/<design>`, design `default` = the scaffold), or nil."
  def get(id) when is_binary(id) do
    case String.split(id, "/") do
      [k, d] when k in @kinds -> if d == "default" or d in @designs, do: get!(id)
      _ -> nil
    end
  end

  def get(_), do: nil

  defp get!(id) do
    [kind, design] = String.split(id, "/")
    title = title(kind, design)

    files =
      if design == "default",
        do: Scaffold.files(kind, title, "tsx", "preact"),
        else: designed(kind, design, title)

    %{id: id, kind: kind, design: design, title: title, files: files}
  end

  defp title(kind, "default"), do: "Default " <> @kind_titles[kind]
  defp title(kind, d), do: @design[d]["title_"] <> " " <> @kind_titles[kind]

  defp designed(kind, design, title) do
    cls = Map.merge(@base, @design[design])

    %{
      "ui.json" =>
        json(%{
          "kind" => kind,
          "title" => title,
          "entry" => "index.tsx",
          "runtime" => "preact",
          "motion" => %{"enter" => cls["motion"], "exit" => "fade-fast"}
        }),
      "index.tsx" => fill(template(kind), cls),
      "strings/en.json" => json(Map.merge(Scaffold.strings(kind), extra_strings(kind))),
      "fixtures/default.json" => json(fixture(kind))
    }
  end

  defp fill(tpl, cls),
    do: Regex.replace(~r/@@([a-z]+)@@/, tpl, fn _, k -> Map.fetch!(cls, k) end)

  defp json(m), do: Jason.encode!(m, pretty: true) <> "\n"

  defp extra_strings("consent_banner"), do: %{"policy" => "Privacy policy"}
  defp extra_strings("survey"), do: %{"step" => "Question"}

  defp extra_strings("feedback_widget"),
    do: %{"email" => "Email (optional)", "close" => "Close", "thanks" => "Thanks!"}

  defp extra_strings("crash_dialog"), do: %{"email" => "Email (optional)", "close" => "Close"}
  defp extra_strings(_), do: %{}

  @doc "Realistic preview props of `kind` (the starters' fixtures/default.json)."
  def fixture("consent_banner"),
    do: %{
      "purposes" => [
        %{"key" => "analytics", "label" => "Analytics", "required" => false, "granted" => nil},
        %{"key" => "marketing", "label" => "Marketing", "required" => false, "granted" => nil}
      ],
      "links" => %{"policy" => "https://example.com/privacy"}
    }

  def fixture("survey"),
    do: %{
      "survey" => %{
        "id" => "srv_01jdc5m2v0ewsr4r3ph1yt8q9k",
        "questions" => [
          %{
            "id" => "q1",
            "type" => "rating",
            "text" => "How likely are you to recommend us to a friend?",
            "settings" => %{"scale" => 10}
          },
          %{"id" => "q2", "type" => "open", "text" => "What is the main reason for your score?"}
        ]
      },
      "step" => 0,
      "answers" => %{}
    }

  def fixture("feedback_widget"),
    do: %{"config" => %{"kinds" => ["idea", "bug", "other"], "email" => true}}

  def fixture("crash_dialog"),
    do: %{
      "crashId" => "crh_01jdc5m2v0ewsr4r3ph1yt8q9k",
      "summary" => "TypeError: Cannot read properties of undefined (reading 'total')"
    }

  def fixture(_in_app),
    do: %{
      "message" => %{
        "title" => "New: shared dashboards",
        "body" => "Invite your team and build dashboards together.",
        "buttons" => [%{"label" => "Try it"}, %{"label" => "Later"}]
      }
    }

  defp template("consent_banner"),
    do: """
    import type { ConsentUiProps } from "@ket/ui-kit";

    export default function Banner({ strings, links, actions }: ConsentUiProps) {
      return (
        <div role="dialog" aria-labelledby="ket-cb-title" class="fixed inset-x-4 bottom-4 mx-auto max-w-xl font-ket @@panel@@">
          <p id="ket-cb-title" class="@@title@@">{strings.title}</p>
          <p class="mt-1 @@body@@">
            {strings.body}{" "}
            {links.policy && <a class="underline underline-offset-2" href={links.policy}>{strings.policy}</a>}
          </p>
          <div class="mt-4 flex flex-wrap justify-end gap-2">
            <button type="button" class="@@secondary@@" onClick={() => actions.denyAll()}>{strings.deny}</button>
            <button type="button" class="@@primary@@" onClick={() => actions.grantAll()}>{strings.accept}</button>
          </div>
        </div>
      );
    }
    """

  defp template("survey"),
    do: """
    import { KitInput, type SurveyUiProps } from "@ket/ui-kit";

    export default function Survey({ survey, step, answers, kit, look, strings, env, actions }: SurveyUiProps) {
      const q = survey.questions[step];
      const last = step === survey.questions.length - 1;
      const ids = { label: `ket-q-${q.id}`, description: `ket-q-${q.id}-d`, error: `ket-q-${q.id}-e` };
      return (
        <div role="dialog" aria-labelledby={ids.label} class="fixed bottom-4 end-4 w-[min(22rem,calc(100vw-2rem))] font-ket @@panel@@">
          <div class="flex items-start justify-between gap-3">
            <p id={ids.label} class="@@title@@">{q.text}</p>
            <button type="button" aria-label={strings.close} class="@@secondary@@" onClick={() => actions.dismiss()}>×</button>
          </div>
          {q.description && <p id={ids.description} class="mt-1 @@body@@">{q.description}</p>}
          <div class="mt-3">
            <KitInput question={q} value={answers[q.id]} onChange={(v) => actions.answer(q.id, v)} onCommit={() => {}} ids={ids} look={look} strings={strings} env={env} kit={kit} />
          </div>
          <div class="mt-4 flex items-center justify-between gap-2">
            <span class="@@body@@">{step + 1} / {survey.questions.length}</span>
            <div class="flex gap-2">
              {step > 0 && <button type="button" class="@@secondary@@" onClick={() => actions.back()}>{strings.back}</button>}
              <button type="button" class="@@primary@@" onClick={() => (last ? void actions.submit() : actions.next())}>
                {last ? strings.submit : strings.next}
              </button>
            </div>
          </div>
        </div>
      );
    }
    """

  defp template("feedback_widget"),
    do: """
    import { useState } from "preact/hooks";
    import type { FeedbackUiProps } from "@ket/ui-kit";

    export default function Widget({ config, strings, actions }: FeedbackUiProps) {
      const [kind, setKind] = useState(config.kinds[0] ?? "other");
      const [text, setText] = useState("");
      const [email, setEmail] = useState("");
      const [sent, setSent] = useState(false);
      if (sent) return <div role="status" class="fixed bottom-4 end-4 font-ket @@panel@@"><p class="@@title@@">{strings.thanks}</p></div>;
      return (
        <form
          aria-labelledby="ket-fw-title"
          class="fixed bottom-4 end-4 w-[min(22rem,calc(100vw-2rem))] font-ket @@panel@@"
          onSubmit={async (e) => {
            e.preventDefault();
            await actions.submit({ kind, text, email: email || undefined });
            setSent(true);
          }}
        >
          <div class="flex items-center justify-between gap-3">
            <p id="ket-fw-title" class="@@title@@">{strings.title}</p>
            <button type="button" aria-label={strings.close} class="@@secondary@@" onClick={() => actions.close()}>×</button>
          </div>
          <div class="mt-3 flex flex-wrap gap-1.5" role="group" data-ket-list>
            {config.kinds.map((k) => (
              <button type="button" key={k} aria-pressed={k === kind} class="@@chip@@" onClick={() => setKind(k)}>{k}</button>
            ))}
          </div>
          <textarea required rows={4} aria-label={strings.title} class="mt-3 @@field@@" value={text} placeholder={strings.placeholder} onInput={(e) => setText(e.currentTarget.value)} />
          {config.email && <input type="email" aria-label={strings.email} class="mt-2 @@field@@" value={email} placeholder={strings.email} onInput={(e) => setEmail(e.currentTarget.value)} />}
          <div class="mt-3 flex justify-end">
            <button type="submit" class="@@primary@@">{strings.send}</button>
          </div>
        </form>
      );
    }
    """

  defp template("crash_dialog"),
    do: """
    import { useState } from "preact/hooks";
    import type { CrashDialogUiProps } from "@ket/ui-kit";

    export default function CrashDialog({ summary, strings, actions }: CrashDialogUiProps) {
      const [text, setText] = useState("");
      const [email, setEmail] = useState("");
      return (
        <div class="fixed inset-0 grid place-items-center bg-ket-backdrop p-4 font-ket">
          <div role="dialog" aria-modal="true" aria-labelledby="ket-cd-title" class="w-full max-w-md @@panel@@">
            <p id="ket-cd-title" class="@@title@@">{strings.title}</p>
            <p class="mt-1 break-words font-mono @@body@@">{summary}</p>
            <textarea rows={4} aria-label={strings.placeholder} class="mt-3 @@field@@" value={text} placeholder={strings.placeholder} onInput={(e) => setText(e.currentTarget.value)} />
            <input type="email" aria-label={strings.email} class="mt-2 @@field@@" value={email} placeholder={strings.email} onInput={(e) => setEmail(e.currentTarget.value)} />
            <div class="mt-4 flex justify-end gap-2">
              <button type="button" class="@@secondary@@" onClick={() => actions.close()}>{strings.close}</button>
              <button type="button" class="@@primary@@" onClick={() => actions.submit({ text, email: email || undefined })}>{strings.send}</button>
            </div>
          </div>
        </div>
      );
    }
    """

  defp template("in_app"),
    do: """
    import type { InAppUiProps } from "@ket/ui-kit";

    export default function Message({ message, strings, actions }: InAppUiProps) {
      return (
        <div class="fixed inset-0 grid place-items-center bg-ket-backdrop p-4 font-ket">
          <div role="dialog" aria-modal="true" aria-labelledby="ket-ia-title" class="w-full max-w-sm @@panel@@">
            {message.image && <img src={message.image} alt="" class="mb-3 w-full rounded-ket" />}
            <p id="ket-ia-title" class="@@title@@">{message.title}</p>
            {message.body && <p class="mt-1 @@body@@">{message.body}</p>}
            <div class="mt-4 flex flex-wrap justify-end gap-2" data-ket-list>
              <button type="button" class="@@secondary@@" onClick={() => actions.dismiss()}>{strings.close}</button>
              {message.buttons?.map((b, i) => (
                <button type="button" key={b.label} class="@@primary@@" onClick={() => actions.click(i)}>{b.label}</button>
              ))}
            </div>
          </div>
        </div>
      );
    }
    """
end

defmodule Ket.Ops.UiKit.Starters do
  @moduledoc "Op `ui_kit.starters` (19 §13.1, §14): the starter gallery."
  alias Ket.Ops.UiKit.{StarterFiles, View}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitStartersInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        kind: %Schema{type: :string, enum: StarterFiles.kinds()},
        content: %Schema{type: :boolean, description: "include the files (default true)"}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitStartersOutput",
      type: :object,
      properties: %{
        starters: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{
                type: :string,
                description: "`<kind>/<design>`, ui_kit.create's starter"
              },
              kind: %Schema{type: :string},
              design: %Schema{
                type: :string,
                description: "default, minimal, soft, glass, bold, compact or playful"
              },
              title: %Schema{type: :string},
              files: %Schema{
                type: :object,
                additionalProperties: %Schema{type: :string},
                description: "path relative to the item => content (empty with content false)"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.starters",
    summary: "List the UI Kit starters",
    description: """
    The UI Kit starter gallery: for each shown kind (consent_banner, survey, feedback_widget, crash_dialog, in_app)
    the default source and six designs (minimal, soft, glass, bold, compact, playful), each a TSX item styled with
    Tailwind over the env's look tokens, with strings and a preview fixture. Pass a starter id to ui_kit.create
    (starter) to copy it into ui/<kind>/<name>/ on a branch. content false lists ids and titles only.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ui-kit/starters"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, kind: "consent_banner", content: false},
        output: %{
          starters: [
            %{
              id: "consent_banner/default",
              kind: "consent_banner",
              design: "default",
              title: "Default consent banner",
              files: %{}
            },
            %{
              id: "consent_banner/soft",
              kind: "consent_banner",
              design: "soft",
              title: "Soft consent banner",
              files: %{}
            }
          ]
        },
        note: "the banner starters, without their files"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    content? = input.content != false

    starters =
      for s <- StarterFiles.all(input.kind),
          do: if(content?, do: s, else: %{s | files: %{}})

    {:ok, %{starters: starters}}
  end
end
