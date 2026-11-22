defmodule Ket.Ops.CrashSettings.Get do
  @moduledoc "Op `crash_settings.get` (06 §2.3): an environment's crash attachment limits."

  alias Ket.Ops.CrashSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "crash_settings.get",
    summary: "Read an environment's crash attachment limits and report filter",
    description: """
    Reads the per-environment crash ingest limits: the largest attachment item the edge keeps
    (attachment_max_bytes, default 20 MiB) and the largest minidump (minidump_max_bytes, default 100 MiB). Larger
    items are skipped as item_too_large while the crash itself is still accepted. report_filter is the crash.report
    hook's invocation filter (min_level, new_or_regressed_only, clients, max_per_issue_per_minute, default 60).
    """,
    permission: "crashes:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/crash-settings"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          attachment_max_bytes: 20_971_520,
          minidump_max_bytes: 104_857_600,
          report_filter: Settings.filter_example()
        },
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end
