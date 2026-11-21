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
      }
    }
  })

  @doc false
  def view(env) do
    s = CrashSettings.effective(env.settings)

    %{
      env_id: env.id,
      attachment_max_bytes: s["attachment_max_bytes"],
      minidump_max_bytes: s["minidump_max_bytes"]
    }
  end
end
