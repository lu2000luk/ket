defmodule Ket.Ops.Crashes.Symbolicate do
  @moduledoc """
  Op `crashes.symbolicate` (added #86, 06 §2.5): symbolicates a crash event against the project's debug artifacts
  without storing anything, so a release's uploads can be checked (CLI, dashboard, app API).
  """
  alias Ket.Crashes.{Normalize, Symbolicator}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesSymbolicateInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        event: %Schema{
          type: :object,
          additionalProperties: true,
          description: "a ket.crash item or Sentry event (06 §2.2.2), normalized first"
        },
        context_lines: %Schema{type: :integer, minimum: 0, maximum: 10, description: "default 5"}
      },
      required: [:project_id, :event],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesSymbolicateOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ~w(none ok partial missing failed)},
        event: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the normalized, symbolicated event"
        }
      }
    })
  end

  @frame %{
    "function" => "applyCoupon",
    "filename" => "src/coupon.ts",
    "abs_path" => "src/coupon.ts",
    "lineno" => 4,
    "colno" => 11,
    "context_line" => ~s{    throw new TypeError("empty coupon");},
    "symbolicated" => true,
    "raw" => %{
      "abs_path" => "https://app.example.com/assets/app.js",
      "lineno" => 1,
      "colno" => 56
    }
  }

  use Ket.Op,
    name: "crashes.symbolicate",
    summary: "Symbolicate a crash event",
    description: """
    Runs symbolication on a crash event (a ket.crash item or a Sentry event) with the project's debug artifacts
    and returns the normalized event with symbolicated frames, stored nowhere. status: none (nothing to
    symbolicate), ok, partial, missing (no artifact matched: check the debug ids, release, dist and paths of
    artifacts.list) or failed (no symbolizer answered). Symbolicated frames carry symbolicated: true, the
    original values in raw, and inlined: true for inlined calls; JS frames get source context.
    """,
    permission: "crashes:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/crashes/symbolicate"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          event: %{
            platform: "javascript",
            release: "web@1.4.2",
            exception: [
              %{
                type: "TypeError",
                value: "empty coupon",
                stacktrace: %{
                  frames: [
                    %{abs_path: "https://app.example.com/assets/app.js", lineno: 1, colno: 56}
                  ]
                }
              }
            ]
          }
        },
        output: %{
          status: "ok",
          event: %{
            "platform" => "javascript",
            "release" => "web@1.4.2",
            "exception" => [
              %{
                "type" => "TypeError",
                "value" => "empty coupon",
                "stacktrace" => %{"frames" => [@frame]}
              }
            ]
          }
        },
        note: "a minified browser frame against an uploaded source map"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    now = System.system_time(:millisecond)
    raw = input.event |> Jason.encode!() |> Jason.decode!()
    type = if is_map(raw["exception"]), do: "event", else: "ket.crash"

    case Normalize.event(raw, type, %{}, now) do
      {:ok, event} ->
        {status, event} =
          Symbolicator.symbolicate(event,
            project_id: opts[:target].project_id,
            context_lines: input.context_lines || 5
          )

        {:ok, %{status: Atom.to_string(status), event: event}}

      :error ->
        {:error, Ket.Error.new(:invalid_input, "event must be a JSON object")}
    end
  end
end
