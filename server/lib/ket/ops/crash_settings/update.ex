defmodule Ket.Ops.CrashSettings.Update do
  @moduledoc "Op `crash_settings.update` (06 §2.3): change an environment's crash attachment limits."

  alias Ket.Crashes.Settings, as: Stored
  alias Ket.Ops.CrashSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        attachment_max_bytes: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 104_857_600,
          description: "0 drops every attachment"
        },
        minidump_max_bytes: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 104_857_600,
          description: "0 drops every minidump"
        },
        report_filter: %Schema{
          type: :object,
          description:
            "crash.report invocation filter: min_level, new_or_regressed_only, clients (slugs), max_per_issue_per_minute (0..10000); omitted keys default",
          properties: %{
            min_level: %Schema{
              type: :string,
              nullable: true,
              enum: ~w(debug info warning error fatal)
            },
            new_or_regressed_only: %Schema{type: :boolean},
            clients: %Schema{type: :array, nullable: true, items: %Schema{type: :string}},
            max_per_issue_per_minute: %Schema{type: :integer, minimum: 0, maximum: 10_000}
          },
          additionalProperties: false
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "crash_settings.update",
    summary: "Change an environment's crash attachment limits",
    description: """
    Sets the per-environment crash ingest limits, each 0..104857600 bytes (100 MiB): attachment_max_bytes (default
    20 MiB) and minidump_max_bytes (default 100 MiB). Omitted fields are kept. Edge nodes apply the change within
    seconds; items over a limit are skipped as item_too_large, the crash itself is still accepted. report_filter
    replaces the crash.report hook's invocation filter (checked before a script runs; default max 60 invocations
    per issue per minute).
    """,
    permission: "crashes:admin",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/crash-settings"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", attachment_max_bytes: 52_428_800},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          attachment_max_bytes: 52_428_800,
          minidump_max_bytes: 104_857_600,
          report_filter: Settings.filter_example()
        },
        note: "allow 50 MiB attachments"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent consent change
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = Stored.effective(env.settings)
    params = Ket.Op.params(input)

    new =
      Enum.reduce(Stored.keys(), old, fn key, acc ->
        case Map.fetch(params, String.to_existing_atom(key)) do
          {:ok, v} -> Map.put(acc, key, v)
          :error -> acc
        end
      end)

    stored = (env.settings || %{})["crashes"] || %{}

    with {:ok, filter} <- report_filter(params, stored),
         new = stored |> Map.merge(new) |> put_filter(filter),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "crashes", new)
           }) do
      Stored.changed(env.id)
      {:ok, Settings.view(env), %{crashes: [old, new]}}
    end
  end

  defp report_filter(%{report_filter: f}, _stored) do
    case Stored.validate_report_filter(f) do
      {:ok, v} -> {:ok, v}
      {:error, m} -> {:error, Ket.Error.new(:invalid_input, "report_filter: " <> m)}
    end
  end

  defp report_filter(_params, _stored), do: {:ok, nil}

  defp put_filter(settings, nil), do: settings
  defp put_filter(settings, f), do: Map.put(settings, "report_filter", f)
end
