defmodule Ket.Ops.CrashSettings.Settings do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Crashes.Settings, as: CrashSettings

  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CrashSettings",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      attachment_max_bytes: %Schema{
        type: :integer,
        description: "largest attachment item kept (default 20 MiB, at most 100 MiB)"
      },
      minidump_max_bytes: %Schema{
        type: :integer,
        description: "largest event.minidump attachment kept (default 100 MiB, at most 100 MiB)"
      },
      report_filter: %Schema{
        type: :object,
        description: "the crash.report invocation filter (06 §2.9.1)",
        properties: %{
          min_level: %Schema{type: :string, nullable: true},
          new_or_regressed_only: %Schema{type: :boolean},
          clients: %Schema{type: :array, nullable: true, items: %Schema{type: :string}},
          max_per_issue_per_minute: %Schema{type: :integer}
        }
      }
    }
  })

  @doc false
  def filter_example,
    do: %{
      "min_level" => nil,
      "new_or_regressed_only" => false,
      "clients" => nil,
      "max_per_issue_per_minute" => 60
    }

  @doc false
  def view(env) do
    s = CrashSettings.effective(env.settings)

    %{
      env_id: env.id,
      attachment_max_bytes: s["attachment_max_bytes"],
      minidump_max_bytes: s["minidump_max_bytes"],
      report_filter: CrashSettings.report_filter(env.settings)
    }
  end
end
