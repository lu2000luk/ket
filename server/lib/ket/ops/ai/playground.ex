defmodule Ket.Ops.AI.Playground.Run do
  @moduledoc "Op `ai_playground.run` (04 §15.2)."
  alias Ket.AI.{Playground, Prompts}
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPlaygroundRunInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        targets: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 4,
          items: %Schema{type: :string, minLength: 1, maxLength: 512},
          description: "1 to 4 models to compare: aliases or <provider>/<model>"
        },
        messages: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :object, additionalProperties: true},
          description: "[{role, content}] (or use prompt)"
        },
        prompt: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "{slug, label?, version?, variables?}: render a managed prompt as the messages"
        },
        params: %Schema{
          type: :object,
          additionalProperties: true,
          description: "request fields in OpenAI Chat names (temperature, max_tokens, ...)"
        },
        run_id: %Schema{
          type: :string,
          pattern: "^[A-Za-z0-9_-]{8,64}$",
          description:
            "client-chosen id of the run's stream (ai_playground.stream); default generated"
        },
        timeout_ms: %Schema{type: :integer, minimum: 1000, maximum: 300_000},
        stream: %Schema{
          type: :boolean,
          description:
            "stream each model and publish its text as it arrives on the run's stream (ai_playground.stream)"
        }
      },
      required: [:env_id, :targets],
      additionalProperties: false
    })
  end

  defmodule Result do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPlaygroundResult",
      type: :object,
      properties: %{
        index: %Schema{type: :integer, description: "position in targets"},
        model: %Schema{type: :string},
        request_id: %Schema{
          type: :string,
          nullable: true,
          description: "the call's row in the AI request log (ai_requests.get)"
        },
        provider_id: %Schema{type: :string, nullable: true},
        upstream_model: %Schema{type: :string, nullable: true},
        format: %Schema{type: :string, nullable: true},
        ok: %Schema{type: :boolean},
        status: %Schema{type: :integer, nullable: true},
        text: %Schema{type: :string, nullable: true},
        finish_reason: %Schema{type: :string, nullable: true},
        latency_ms: %Schema{type: :integer, nullable: true},
        ttft_ms: %Schema{
          type: :integer,
          nullable: true,
          description: "time to the first token when streamed"
        },
        usage: %Schema{type: :object, additionalProperties: true, nullable: true},
        cost_micros: %Schema{type: :integer, nullable: true},
        error: %Schema{type: :object, additionalProperties: true, nullable: true}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPlaygroundRunOutput",
      type: :object,
      properties: %{
        run_id: %Schema{type: :string},
        results: %Schema{type: :array, items: Result}
      }
    })
  end

  use Ket.Op,
    name: "ai_playground.run",
    summary: "Compare AI models in the playground",
    description: """
    Sends one conversation to 1 to 4 models side by side (aliases or <provider>/<model> with direct access on)
    and returns each answer with usage, cache tokens, cost (when the provider reports it) and latency (04 §15.2).
    Give messages ([{role, content}]) or prompt {slug, label | version, variables} to render a managed prompt.
    Calls are real provider requests: they count toward the environment's spend and budgets
    (origin ket_feature, purpose playground); each result names its request_id in the AI request log.
    With stream true each model is streamed and its text published as it arrives on the run's stream
    (ai_playground.stream with the same run_id); the answer still holds every full result.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/playground/runs"},
    risk: :write,
    toolset: :ai,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          targets: ["oai/gpt-5-mini", "ant/claude-haiku-5"],
          messages: [%{"role" => "user", "content" => "Say hi"}]
        },
        output: %{
          run_id: "9f2c41d07a3b55e1",
          results: [
            %{
              index: 0,
              model: "oai/gpt-5-mini",
              request_id: "air_01h455vb4pex5vsknk084sn02q",
              provider_id: "prv_01h455vb4pex5vsknk084sn02q",
              upstream_model: "gpt-5-mini",
              format: "oa_chat",
              ok: true,
              status: 200,
              text: "Hi!",
              finish_reason: "stop",
              latency_ms: 420,
              ttft_ms: nil,
              usage: %{"input" => 9, "output" => 2, "cache_read" => 0},
              cost_micros: nil,
              error: nil
            }
          ]
        },
        note: "compare two models"
      }
    ]

  # the provider calls run here, outside the Op's write transaction
  @impl true
  def prepare(_actor, input, opts) do
    t = opts[:target]
    run_id = input.run_id || Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    with {:ok, messages} <- messages(t, input),
         {:ok, out} <-
           Playground.run(
             t,
             run_id,
             input.targets,
             messages,
             Guardrail.strings(input.params || %{}),
             timeout_ms: input.timeout_ms || 60_000,
             stream: input.stream == true
           ) do
      {:ok, Keyword.put(opts, :result, out)}
    end
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        # called inside an outer transaction (prepare was skipped): run now
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      out ->
        {:ok, out, %{run_id: [nil, out.run_id], targets: [nil, input.targets]}}
    end
  end

  defp messages(_t, %{messages: [_ | _] = msgs, prompt: nil}), do: valid(Guardrail.strings(msgs))

  defp messages(t, %{prompt: %{} = p}) do
    p = Guardrail.strings(p)

    with {:ok, prompt} <- Prompts.fetch(t.project_id, to_string(p["slug"] || "")),
         {:ok, v} <- version(prompt, t, p),
         do: Prompts.messages(v, p["variables"] || %{})
  end

  defp messages(_t, _input),
    do: {:error, Ket.Error.new(:invalid_input, "give messages or prompt")}

  defp version(prompt, _t, %{"version" => n}) when is_integer(n),
    do: Prompts.version(prompt, n)

  defp version(prompt, t, p) do
    label = p["label"] || Prompts.default_label()

    case Enum.find(
           Prompts.details(prompt).labels,
           &(&1.env_id == t.env_id and &1.label == label)
         ) do
      nil -> {:error, Ket.Error.new(:not_found, "label #{label} is not set in this environment")}
      l -> Prompts.version(prompt, l.version_id)
    end
  end

  defp valid(msgs) do
    if Enum.all?(
         msgs,
         &match?(%{"role" => r, "content" => c} when is_binary(r) and is_binary(c), &1)
       ),
       do: {:ok, Enum.map(msgs, &Map.take(&1, ["role", "content"]))},
       else: {:error, Ket.Error.new(:invalid_input, "messages are [{role, content: text}]")}
  end
end

defmodule Ket.Ops.AI.Playground.Stream do
  @moduledoc """
  Op `ai_playground.stream` (04 §15.2, as built Milestone F): authorizes following a playground run. As a call it
  answers the run id; `GET .../ai/playground/runs/:run_id/stream` with `accept: text/event-stream` streams the run
  live (`KetWeb.PlaygroundStream`, which runs this Op with `opts[:subscribe]`).
  """
  alias Ket.AI.Playground
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPlaygroundStreamInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{
          type: :string,
          pattern: "^[A-Za-z0-9_-]{8,64}$",
          description: "the run_id the caller passes to ai_playground.run"
        }
      },
      required: [:env_id, :run_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPlaygroundStreamOutput",
      type: :object,
      properties: %{run_id: %Schema{type: :string}}
    })
  end

  use Ket.Op,
    name: "ai_playground.stream",
    summary: "Follow a playground run live",
    description: """
    Streams a playground run as Server-Sent Events: open it with a run_id of your choice, wait for the ready
    event, then call ai_playground.run with that run_id and stream true. Events: delta {index, text} as a model
    writes, result (one full result, with its index) as each model finishes, then done. The stream ends after
    done or 6 minutes. A stream, so it is not available to models.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/playground/runs/:run_id/stream"},
    risk: :read,
    toolset: :ai,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", run_id: "9f2c41d07a3b55e1"},
        output: %{run_id: "9f2c41d07a3b55e1"},
        note: "the run to follow"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    if opts[:subscribe],
      do:
        Phoenix.PubSub.subscribe(Ket.PubSub, Playground.topic(opts[:target].env_id, input.run_id))

    {:ok, %{run_id: input.run_id}}
  end
end
