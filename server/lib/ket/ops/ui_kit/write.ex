defmodule Ket.Ops.UiKit.Commit do
  @moduledoc false
  # the write Ops commit through git_commits.create (its `prepare/3` writes the objects and builds script dirs
  # outside the transaction, `run/3` moves the branch through the push pipeline: UI checks, deploys, requests)
  alias Ket.Error
  alias Ket.Ops
  alias Ket.Ops.Git.CommitsCreate
  alias Ket.Ops.UiKit.View
  alias Ket.Scripts.GitDeploy

  @doc false
  def prepare(actor, params, opts) do
    with {:ok, ci} <- Ops.cast_input(CommitsCreate.__op__(), params),
         {:ok, opts} <- CommitsCreate.prepare(actor, ci, opts),
         do: {:ok, Keyword.put(opts, :commit_input, ci)}
  end

  @doc false
  # `{:ok, view, changes}` with the item at `path` after the commit
  def run(actor, params, path, opts) do
    with {:ok, ci} <- input(opts, params),
         {:ok, out, changes} <- CommitsCreate.run(actor, ci, opts) do
      item = View.item_view(opts[:target].project_id, path)
      {:ok, Map.put(out, :item, item), Map.put(changes, :path, [nil, path])}
    end
  end

  defp input(opts, params) do
    case opts[:commit_input] do
      nil -> Ops.cast_input(CommitsCreate.__op__(), params)
      ci -> {:ok, ci}
    end
  end

  @doc false
  # the git_commits.create params of `files` on `branch`; a missing branch starts from `from` or the default branch
  def params(t, input, files, message) do
    pid = t.project_id

    base =
      %{
        "project_id" => pid,
        "branch" => input.branch,
        "message" => message,
        "files" => files
      }
      |> put("parent", Map.get(input, :parent))
      |> put("rebase", Map.get(input, :rebase))

    if View.head(pid, input.branch),
      do: base,
      else: put(base, "from", Map.get(input, :from) || default_branch(pid))
  end

  defp default_branch(pid) do
    repo = GitDeploy.repo(pid)
    if View.head(pid, repo.default_branch), do: repo.default_branch
  end

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)

  @doc false
  # the commit the item files are read from: `from`, else the branch head, else the default branch
  def source_commit(actor, t, input) do
    cond do
      Map.get(input, :from) -> View.commit_of(actor, t, input.from)
      sha = View.head(t.project_id, input.branch) -> {:ok, sha}
      true -> View.commit_of(actor, t, "HEAD")
    end
  end

  @doc false
  def file(path, body) do
    if String.valid?(body),
      do: %{"path" => path, "content" => body},
      else: %{"path" => path, "content" => Base.encode64(body), "encoding" => "base64"}
  end

  @doc false
  def exists(pid, branch_or_nil_commit, path) do
    with sha when is_binary(sha) <- branch_or_nil_commit,
         {:ok, _} <- View.item_at(pid, sha, path) do
      {:error, Error.new(:conflict, "#{path} already exists", %{path: path})}
    else
      _ -> :ok
    end
  end
end

defmodule Ket.Ops.UiKit.Scaffold do
  @moduledoc false
  # the files of a new item per kind (19 §3 contracts): small, valid starting points; StarterFiles adds designs
  @titles %{
    "survey" => "Survey",
    "survey_kit" => "Survey kit",
    "consent_banner" => "Consent banner",
    "feedback_widget" => "Feedback widget",
    "crash_dialog" => "Crash dialog",
    "in_app" => "In-app message",
    "component" => "Component",
    "email" => "Email"
  }

  @doc false
  def files("email", _title, _format, _runtime) do
    %{
      "email.tsx" => """
      import { Body, Button, Html, Text } from "react-email";

      export default function Email() {
        return (
          <Html>
            <Body>
              <Text>Hello</Text>
              <Button href="https://example.com">Open</Button>
            </Body>
          </Html>
        );
      }
      """
    }
  end

  # the default kit (19 §9.2, #376) as forkable source: every built-in type, the same answers as @ket/ui/survey
  def files("survey_kit", title, _format, _runtime) do
    scale = "inputs/scale.tsx"

    %{
      "ui.json" => json(%{"kind" => "survey_kit", "title" => title || @titles["survey_kit"]}),
      "kit.json" =>
        json(%{
          "inputs" => %{
            "nps" => scale,
            "csat" => scale,
            "ces" => scale,
            "rating" => scale,
            "single_choice" => "inputs/choice.tsx",
            "multi_choice" => "inputs/choice.tsx",
            "open_text" => "inputs/text.tsx"
          }
        }),
      scale => kit_scale(),
      "inputs/choice.tsx" => kit_choice(),
      "inputs/text.tsx" => kit_text()
    }
  end

  def files("component", title, _format, runtime) do
    %{
      "ui.json" => json(manifest("component", title, "index.tsx", runtime)),
      "index.tsx" => """
      import type { ComponentChildren } from "preact";

      export function Card({ children }: { children: ComponentChildren }) {
        return <div class="rounded-lg bg-ket-surface p-4 text-ket-fg">{children}</div>;
      }
      """
    }
  end

  def files(kind, title, "html", runtime) do
    %{
      "ui.json" => json(manifest(kind, title, "index.html", runtime)),
      "index.html" => html(kind),
      "strings/en.json" => json(strings(kind)),
      "fixtures/default.json" => json(%{})
    }
  end

  def files(kind, title, _tsx, runtime) do
    %{
      "ui.json" => json(manifest(kind, title, "index.tsx", runtime)),
      "index.tsx" => tsx(kind),
      "strings/en.json" => json(strings(kind)),
      "fixtures/default.json" => json(%{})
    }
  end

  defp manifest(kind, title, entry, runtime),
    do: %{
      "kind" => kind,
      "title" => title || @titles[kind],
      "entry" => entry,
      "runtime" => runtime || "preact"
    }

  defp json(m), do: Jason.encode!(m, pretty: true) <> "\n"

  @doc false
  # the default texts of a shown kind (strings/en.json of new items and starters)
  def strings("consent_banner"),
    do: %{
      "title" => "Cookies",
      "body" => "We use cookies to improve the product.",
      "accept" => "Accept all",
      "deny" => "Reject all"
    }

  def strings("survey"),
    do: %{"next" => "Next", "back" => "Back", "submit" => "Send", "close" => "Close"}

  def strings("feedback_widget"),
    do: %{"title" => "Feedback", "placeholder" => "What can we improve?", "send" => "Send"}

  def strings("crash_dialog"),
    do: %{
      "title" => "Something went wrong",
      "placeholder" => "What happened?",
      "send" => "Send report"
    }

  def strings(_in_app), do: %{"close" => "Close"}

  defp kit_scale,
    do: """
    import type { KitInputProps } from "@ket/ui-kit";

    // nps 0..10, csat 1..5, ces 1..7, rating 1..scale (numbers or stars); a click answers and moves on
    const range = (q: KitInputProps["question"]) => {
      const [lo, hi] =
        q.type === "nps" ? [0, 10] : q.type === "csat" ? [1, 5] : q.type === "ces" ? [1, 7] : [1, q.scale ?? 5];
      return Array.from({ length: hi - lo + 1 }, (_, i) => lo + i);
    };

    export default function Scale({ question, value, onChange, onCommit, ids }: KitInputProps<number>) {
      const stars = question.type === "rating" && question.display === "stars";
      return (
        <fieldset aria-labelledby={ids.label} class="flex flex-col gap-2">
          <div role="radiogroup" class="flex flex-wrap gap-1">
            {range(question).map((n) => (
              <label class="inline-flex">
                <input
                  type="radio"
                  class="peer sr-only"
                  name={question.id}
                  value={n}
                  checked={value === n}
                  aria-label={stars ? `${n} stars` : String(n)}
                  onChange={() => onChange(n)}
                  onClick={(e) => e.detail > 0 && onCommit()}
                />
                <span
                  aria-hidden="true"
                  class="grid min-h-9 min-w-9 place-items-center rounded-ket border border-ket-border text-ket-fg peer-checked:bg-ket-accent peer-checked:text-ket-accent-fg peer-focus-visible:outline"
                >
                  {stars ? (value !== undefined && n <= value ? "★" : "☆") : n}
                </span>
              </label>
            ))}
          </div>
          {(question.low_label || question.high_label) && (
            <div aria-hidden="true" class="flex justify-between text-sm text-ket-muted">
              <span>{question.low_label}</span>
              <span>{question.high_label}</span>
            </div>
          )}
        </fieldset>
      );
    }
    """

  defp kit_choice,
    do: """
    import type { KitInputProps } from "@ket/ui-kit";

    // single_choice (a value) or multi_choice (a list); Other adds a text field, None of these is exclusive
    export default function Choice({ question, value, onChange, other, ids, strings }: KitInputProps<string | string[]>) {
      const multi = question.type === "multi_choice";
      const picked = new Set(Array.isArray(value) ? value : value ? [value] : []);
      const opts = [
        ...(question.choices ?? []),
        ...(question.other ? [{ value: "other", label: strings.other ?? "Other" }] : []),
        ...(multi && question.none ? [{ value: "none", label: strings.none ?? "None of these" }] : []),
      ];
      const toggle = (v: string, on: boolean) => {
        if (!multi) return onChange(v);
        const next = new Set(v === "none" ? [] : [...picked].filter((x) => x !== "none"));
        if (on) next.add(v);
        else next.delete(v);
        onChange(opts.map((o) => o.value).filter((x) => next.has(x)));
      };
      return (
        <fieldset aria-labelledby={ids.label} class="flex flex-col gap-1">
          {opts.map((o) => (
            <label class="flex items-center gap-2 text-ket-fg">
              <input
                type={multi ? "checkbox" : "radio"}
                name={question.id}
                value={o.value}
                checked={picked.has(o.value)}
                onChange={(e) => toggle(o.value, e.currentTarget.checked)}
              />
              <span>{o.label}</span>
            </label>
          ))}
          {picked.has("other") && (
            <input
              type="text"
              maxLength={500}
              aria-label={strings.otherPlaceholder ?? "Your answer"}
              placeholder={strings.otherPlaceholder ?? "Your answer"}
              value={other.value ?? ""}
              onInput={(e) => other.onChange(e.currentTarget.value.trim())}
              class="rounded-ket border border-ket-border bg-ket-surface px-2 py-1 text-ket-fg"
            />
          )}
        </fieldset>
      );
    }
    """

  defp kit_text,
    do: """
    import type { KitInputProps } from "@ket/ui-kit";

    export default function Text({ question, value, onChange, ids, strings }: KitInputProps<string | undefined>) {
      return (
        <textarea
          rows={3}
          maxLength={2000}
          aria-labelledby={ids.label}
          placeholder={question.placeholder ?? strings.answer ?? ""}
          value={value ?? ""}
          onInput={(e) => onChange(e.currentTarget.value.trim() || undefined)}
          class="w-full rounded-ket border border-ket-border bg-ket-surface p-2 text-ket-fg"
        />
      );
    }
    """

  defp tsx("consent_banner"),
    do: """
    import type { ConsentUiProps } from "@ket/ui-kit";

    export default function Banner({ strings, actions }: ConsentUiProps) {
      return (
        <div role="dialog" aria-label={strings.title}>
          <p>{strings.body}</p>
          <button type="button" onClick={() => actions.denyAll()}>{strings.deny}</button>
          <button type="button" onClick={() => actions.grantAll()}>{strings.accept}</button>
        </div>
      );
    }
    """

  defp tsx("survey"),
    do: """
    import { KitInput, type SurveyUiProps } from "@ket/ui-kit";

    export default function Survey({ survey, step, strings, actions }: SurveyUiProps) {
      const q = survey.questions[step];
      const last = step === survey.questions.length - 1;
      return (
        <div role="dialog" aria-label={q.prompt}>
          <KitInput question={q} />
          <button type="button" onClick={() => actions.dismiss()}>{strings.close}</button>
          <button type="button" onClick={() => (last ? actions.submit() : actions.next())}>
            {last ? strings.submit : strings.next}
          </button>
        </div>
      );
    }
    """

  defp tsx("feedback_widget"),
    do: """
    import { useState } from "preact/hooks";
    import type { FeedbackUiProps } from "@ket/ui-kit";

    export default function Widget({ strings, actions }: FeedbackUiProps) {
      const [text, setText] = useState("");
      return (
        <form onSubmit={(e) => { e.preventDefault(); actions.submit({ kind: "feedback", text }); }}>
          <label>{strings.title}<textarea value={text} onInput={(e) => setText(e.currentTarget.value)} placeholder={strings.placeholder} /></label>
          <button type="submit">{strings.send}</button>
        </form>
      );
    }
    """

  defp tsx("crash_dialog"),
    do: """
    import { useState } from "preact/hooks";
    import type { CrashDialogUiProps } from "@ket/ui-kit";

    export default function CrashDialog({ summary, strings, actions }: CrashDialogUiProps) {
      const [text, setText] = useState("");
      return (
        <div role="dialog" aria-label={strings.title}>
          <p>{summary}</p>
          <textarea value={text} onInput={(e) => setText(e.currentTarget.value)} placeholder={strings.placeholder} />
          <button type="button" onClick={() => actions.submit({ text })}>{strings.send}</button>
        </div>
      );
    }
    """

  defp tsx(_in_app),
    do: """
    import type { InAppUiProps } from "@ket/ui-kit";

    export default function Message({ message, strings, actions }: InAppUiProps) {
      return (
        <div role="dialog" aria-label={message.title}>
          <h2>{message.title}</h2>
          <p>{message.body}</p>
          {message.buttons?.map((b, i) => (
            <button type="button" onClick={() => actions.click(i)}>{b.label}</button>
          ))}
          <button type="button" onClick={() => actions.dismiss()}>{strings.close}</button>
        </div>
      );
    }
    """

  defp html("consent_banner"),
    do: """
    <div role="dialog" aria-label="{{ strings.title }}">
      <p>{{ strings.body }}</p>
      <button type="button" data-ket-action="denyAll">{{ strings.deny }}</button>
      <button type="button" data-ket-action="grantAll">{{ strings.accept }}</button>
    </div>
    """

  defp html("survey"),
    do: """
    <div role="dialog">
      <div data-ket-kit="current"></div>
      <button type="button" data-ket-action="dismiss">{{ strings.close }}</button>
      <button type="button" data-ket-action="next">{{ strings.next }}</button>
    </div>
    """

  defp html("feedback_widget"),
    do: """
    <form data-ket-action="submit">
      <label>{{ strings.title }}<textarea name="text" placeholder="{{ strings.placeholder }}"></textarea></label>
      <button type="submit">{{ strings.send }}</button>
    </form>
    """

  defp html("crash_dialog"),
    do: """
    <form role="dialog" data-ket-action="submit">
      <p>{{ summary }}</p>
      <textarea name="text" placeholder="{{ strings.placeholder }}"></textarea>
      <button type="submit">{{ strings.send }}</button>
    </form>
    """

  defp html(_in_app),
    do: """
    <div role="dialog">
      <h2>{{ message.title }}</h2>
      <p>{{ message.body }}</p>
      <button type="button" data-ket-action="dismiss">{{ strings.close }}</button>
    </div>
    """
end

defmodule Ket.Ops.UiKit.Create do
  @moduledoc "Op `ui_kit.create` (19 §14): a new UI Kit item committed on a branch."
  alias Ket.Error
  alias Ket.Ops.UiKit.{Commit, Scaffold, StarterFiles, View}
  alias Ket.UiKit.Manifest
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitCreateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        kind: %Schema{type: :string, enum: Manifest.kinds()},
        name: %Schema{
          type: :string,
          pattern: "^[a-z0-9][a-z0-9_-]{0,63}$",
          description: "directory name (email: the template key)"
        },
        branch: View.branch(),
        from: %Schema{
          type: :string,
          maxLength: 1024,
          description: "a new branch starts here (default: the default branch)"
        },
        title: %Schema{type: :string, maxLength: 200},
        format: %Schema{
          type: :string,
          enum: ["tsx", "html"],
          description: "entry format (default tsx)"
        },
        runtime: %Schema{type: :string, enum: ["preact", "react"], description: "default preact"},
        starter: %Schema{
          type: :string,
          maxLength: 100,
          description:
            "start from this ui_kit.starters id (`<kind>/<design>`) instead of the scaffold"
        },
        message: View.message(),
        files: %Schema{
          type: :array,
          maxItems: 200,
          description: "files to add or replace in the scaffold, paths relative to the item",
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{type: :string, minLength: 1, maxLength: 1024},
              content: %Schema{type: :string},
              encoding: %Schema{type: :string, enum: ["utf-8", "base64"]}
            },
            required: [:path, :content],
            additionalProperties: false
          }
        }
      },
      required: [:project_id, :kind, :name, :branch],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.create",
    summary: "Create a UI Kit item",
    description: """
    Commits a new UI Kit item on branch: `ui/<kind>/<name>/` (kinds survey, survey_kit, consent_banner,
    feedback_widget, crash_dialog, in_app, component) with ui.json, a TSX or HTML entry following the kind's
    contract, strings/en.json and a fixture; or `templates/<name>/email.tsx` (kind email, react-email). files add
    or replace scaffold files; starter (a ui_kit.starters id of the same kind) starts from a designed starter
    instead. The push checks run: a broken item refuses the commit with its first error. On
    env/<env> the commit deploys (or becomes a deploy request where approval is required). 409 when the path exists.
    """,
    permission: "ui:write",
    scope: :project,
    input: Input,
    output: View.CommitResult,
    http: {:post, "/api/v1/projects/:project_id/ui-kit/items"},
    risk: :write,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{
          project_id: View.ids().prj,
          kind: "consent_banner",
          name: "soft",
          branch: "ui/soft-banner",
          title: "Soft banner"
        },
        output:
          View.commit_example(
            View.item_example(%{
              kind: "consent_banner",
              path: "ui/consent_banner/soft",
              title: "Soft banner",
              envs: [],
              bindings: []
            })
          ),
        note: "a TSX banner on a branch"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, params} <- params(actor, opts[:target], input),
         do: Commit.prepare(actor, params, opts)
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, params} <- params(actor, opts[:target], input),
         do: Commit.run(actor, params, View.path_of(input.kind, input.name), opts)
  end

  defp params(actor, t, input) do
    path = View.path_of(input.kind, input.name)

    with {:ok, at} <- base(actor, t, input),
         :ok <- Commit.exists(t.project_id, at, path),
         {:ok, start} <- start_files(input) do
      files =
        start
        |> Map.merge(Map.new(input.files || [], &{String.trim(&1.path, "/"), &1}))
        |> Enum.sort()
        |> Enum.map(fn
          {rel, %{content: c} = f} ->
            %{
              "path" => View.repo_path(path, rel),
              "content" => c,
              "encoding" => Map.get(f, :encoding) || "utf-8"
            }

          {rel, body} ->
            %{"path" => View.repo_path(path, rel), "content" => body}
        end)

      {:ok, Commit.params(t, input, files, input.message || "Add #{path}\n")}
    end
  end

  defp start_files(%{starter: id} = input) when is_binary(id) do
    case StarterFiles.get(id) do
      %{kind: kind, files: files} when kind == input.kind ->
        {:ok, if(input.title, do: retitle(files, input.title), else: files)}

      _ ->
        {:error,
         Error.new(
           :invalid_input,
           "#{id} is not a #{input.kind} starter (see ui_kit.starters)",
           %{
             field: "starter"
           }
         )}
    end
  end

  defp start_files(input),
    do: {:ok, Scaffold.files(input.kind, input.title, input.format, input.runtime)}

  defp retitle(files, title) do
    m = files["ui.json"] |> Jason.decode!() |> Map.put("title", title)
    Map.put(files, "ui.json", Jason.encode!(m, pretty: true) <> "
")
  end

  # the commit the new item lands on: the branch head, else where the branch will start
  defp base(actor, t, input) do
    case View.head(t.project_id, input.branch) do
      nil -> if input.from, do: View.commit_of(actor, t, input.from), else: {:ok, nil}
      sha -> {:ok, sha}
    end
  end
end

defmodule Ket.Ops.UiKit.UpdateFiles do
  @moduledoc "Op `ui_kit.update_files` (19 §14): one commit of an item's files."
  alias Ket.Error
  alias Ket.Ops.UiKit.{Commit, View}
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitUpdateFilesInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref(),
        branch: View.branch(),
        message: View.message(),
        parent: %Schema{
          type: :string,
          description: "expected branch head (40-hex); 409 when it moved"
        },
        rebase: %Schema{
          type: :boolean,
          description: "with parent: commit on the new head when these paths are untouched there"
        },
        files: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 200,
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{
                type: :string,
                minLength: 1,
                maxLength: 1024,
                description: "relative to the item"
              },
              content: %Schema{type: :string},
              encoding: %Schema{type: :string, enum: ["utf-8", "base64"]},
              delete: %Schema{type: :boolean},
              from_path: %Schema{
                type: :string,
                maxLength: 1024,
                description: "rename from (relative)"
              }
            },
            required: [:path],
            additionalProperties: false
          }
        }
      },
      required: [:project_id, :item, :branch, :files],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.update_files",
    summary: "Change a UI Kit item's files",
    description: """
    Writes, deletes (delete true) or renames (from_path) files of a UI Kit item as one commit on branch; paths are
    relative to the item directory (an email item has only email.tsx). Pass parent to fail with 409 if the branch
    moved (rebase to commit on the new head when these files are untouched there). The push checks run (a broken
    item refuses the commit with its first error); on env/<env> the commit deploys or becomes a deploy request.
    """,
    permission: "ui:write",
    scope: :project,
    input: Input,
    output: View.CommitResult,
    http: {:post, "/api/v1/projects/:project_id/ui-kit/files"},
    risk: :write,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{
          project_id: View.ids().prj,
          item: "ui/survey/calm-nps",
          branch: "main",
          message: "Softer copy\n",
          files: [%{path: "strings/en.json", content: ~s({"next": "Continue"}\n)}]
        },
        output: View.commit_example(),
        note: "one strings file"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, params, _path} <- params(opts[:target], input),
         do: Commit.prepare(actor, params, opts)
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, params, path} <- params(opts[:target], input),
         do: Commit.run(actor, params, path, opts)
  end

  defp params(t, input) do
    with {:ok, i} <- UiKit.get(t.project_id, input.item),
         {:ok, files} <- files(i, input.files) do
      {:ok, Commit.params(t, input, files, input.message || "Update #{i.path}\n"), i.path}
    end
  end

  defp files(%{kind: "email", path: path}, files) do
    if Enum.all?(files, &(String.trim(&1.path, "/") == "email.tsx")),
      do: {:ok, Enum.map(files, &file(path, &1))},
      else: {:error, Error.new(:invalid_input, "an email item has one file: email.tsx")}
  end

  defp files(i, files), do: {:ok, Enum.map(files, &file(i.path, &1))}

  defp file(path, f) do
    %{"path" => View.repo_path(path, f.path)}
    |> put("content", Map.get(f, :content))
    |> put("encoding", Map.get(f, :encoding))
    |> put("delete", Map.get(f, :delete))
    |> put("from_path", from_path(path, Map.get(f, :from_path)))
  end

  defp from_path(_path, nil), do: nil
  defp from_path(path, rel), do: View.repo_path(path, rel)

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)
end

defmodule Ket.Ops.UiKit.Duplicate do
  @moduledoc "Op `ui_kit.duplicate` (19 §14): a copy of an item under a new name."
  alias Ket.Error
  alias Ket.Ops.UiKit.{Commit, View}
  alias Ket.UiKit
  alias Ket.UiKit.Source
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitDuplicateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref(),
        name: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_-]{0,63}$"},
        branch: View.branch(),
        from: %Schema{
          type: :string,
          maxLength: 1024,
          description:
            "copy the item as it is at this revision (default: the branch head, else HEAD)"
        },
        title: %Schema{type: :string, maxLength: 200},
        message: View.message()
      },
      required: [:project_id, :item, :name, :branch],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.duplicate",
    summary: "Duplicate a UI Kit item",
    description: """
    Copies a UI Kit item (its files at from, default the branch head, else HEAD) to a new name of the same kind as
    one commit on branch; title sets the copy's ui.json title (default "<title> copy"). 409 when the name exists.
    Bindings are not copied.
    """,
    permission: "ui:write",
    scope: :project,
    input: Input,
    output: View.CommitResult,
    http: {:post, "/api/v1/projects/:project_id/ui-kit/items/:item/duplicate"},
    risk: :write,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{
          project_id: View.ids().prj,
          item: "ui/survey/calm-nps",
          name: "calm-nps-b",
          branch: "main"
        },
        output:
          View.commit_example(
            View.item_example(%{
              path: "ui/survey/calm-nps-b",
              title: "Calm NPS copy",
              envs: [],
              bindings: []
            })
          ),
        note: "a copy on main"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, params, _path} <- params(actor, opts[:target], input),
         do: Commit.prepare(actor, params, opts)
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, params, path} <- params(actor, opts[:target], input),
         do: Commit.run(actor, params, path, opts)
  end

  defp params(actor, t, input) do
    pid = t.project_id

    with {:ok, i} <- UiKit.get(pid, input.item),
         path = View.path_of(i.kind, input.name),
         {:ok, src} <- Commit.source_commit(actor, t, input),
         {:ok, it} <- View.item_at(pid, src, i.path),
         :ok <- Commit.exists(pid, View.head(pid, input.branch) || src, path),
         :ok <- same(i.path, path) do
      files =
        pid
        |> Source.files(it)
        |> Enum.sort()
        |> Enum.map(fn {rel, {_sha, body}} ->
          Commit.file(View.repo_path(path, rel), retitle(rel, body, input.title || copy(i)))
        end)

      {:ok, Commit.params(t, input, files, input.message || "Duplicate #{i.path} as #{path}\n"),
       path}
    end
  end

  defp same(p, p), do: {:error, Error.new(:invalid_input, "the copy needs another name")}
  defp same(_, _), do: :ok

  defp copy(%{title: nil, path: p}), do: Path.basename(p) <> " copy"
  defp copy(%{title: t}), do: t <> " copy"

  defp retitle("ui.json", body, title) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> Jason.encode!(Map.put(m, "title", title), pretty: true) <> "\n"
      _ -> body
    end
  end

  defp retitle(_rel, body, _title), do: body
end

defmodule Ket.Ops.UiKit.Delete do
  @moduledoc "Op `ui_kit.delete` (19 §14): removes an item's files on a branch."
  alias Ket.Error
  alias Ket.Ops.UiKit.{Commit, View}
  alias Ket.UiKit
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitDeleteInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        item: View.item_ref(),
        branch: View.branch(),
        message: View.message()
      },
      required: [:project_id, :item, :branch],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.delete",
    summary: "Delete a UI Kit item",
    description: """
    Removes a UI Kit item's directory (or email file) as one commit on branch. Refused (409) while the item is
    bound in any env: unbind it first (ui_kit.unbind). On env/<env> the removal deploys (or becomes a deploy
    request); the item's history and versions stay readable.
    """,
    permission: "ui:write",
    scope: :project,
    input: Input,
    output: View.CommitResult,
    http: {:delete, "/api/v1/projects/:project_id/ui-kit/items/:item"},
    risk: :destructive,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, item: "ui/survey/old", branch: "main"},
        output: Map.put(View.commit_example(), :item, nil),
        note: "an unbound item"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, params, _path} <- params(opts[:target], input),
         do: Commit.prepare(actor, params, opts)
  end

  @impl true
  def run(actor, input, opts) do
    with {:ok, params, path} <- params(opts[:target], input),
         {:ok, out, changes} <- Commit.run(actor, params, path, opts),
         do: {:ok, %{out | item: nil}, changes}
  end

  defp params(t, input) do
    with {:ok, i} <- UiKit.get(t.project_id, input.item),
         :ok <- unbound(i) do
      file = %{"path" => i.path, "delete" => true}
      {:ok, Commit.params(t, input, [file], input.message || "Remove #{i.path}\n"), i.path}
    end
  end

  defp unbound(i) do
    if UiKit.bound?(i.id),
      do: {:error, Error.new(:conflict, "#{i.path} is bound; unbind it first", %{path: i.path})},
      else: :ok
  end
end
