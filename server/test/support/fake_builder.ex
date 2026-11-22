defmodule Ket.Test.FakeBuilder do
  @moduledoc """
  The build stand-in of git tests (`config :ket, Ket.Scripts.GitDeploy, builder:`), with `Ket.Scripts.Build.run/2`'s
  contract: no esbuild or workerd. The entry's comment lines give the manifest: `// caps: {"kv":"write"}`,
  `// hooks: crash.report events.trigger:signup`; `// fail: <message>` fails the build with that diagnostic.
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.Repo
  alias Ket.Scripts.{Hook, Version}

  def run(%Version{} = v, build) do
    src = Map.get(build.files, build.entry, "")

    case Regex.run(~r{^// fail: (.*)$}m, src) do
      [_, msg] ->
        diag = %{"source" => "esbuild", "severity" => "error", "message" => msg}
        {:error, update(v, status: :failed, diagnostics: [diag])}

      nil ->
        hooks = words(~r{^// hooks: (.*)$}m, src, ["crash.report"])
        caps = json(~r{^// caps: (.*)$}m, src) || %{}

        Repo.insert_all(
          Hook,
          for(
            h <- hooks,
            do: %{
              script_version_id: v.id,
              hook_id: h,
              durable: false,
              timeout_ms: 50,
              priority: 100,
              options: %{}
            }
          )
        )

        {:ok,
         update(v,
           status: :ready,
           bundle_sha256: :crypto.hash(:sha256, src),
           bundle_bytes: byte_size(src),
           manifest: %{
             "hooks" => for(h <- hooks, do: %{"id" => h, "options" => %{}}),
             "capabilities" => caps,
             "schedules" => []
           }
         )}
    end
  end

  defp update(v, attrs), do: Repo.update!(Ecto.Changeset.change(v, attrs))

  defp words(re, src, default) do
    case Regex.run(re, src) do
      [_, list] -> String.split(list, " ", trim: true)
      nil -> default
    end
  end

  defp json(re, src) do
    with [_, text] <- Regex.run(re, src), {:ok, m} <- Jason.decode(text), do: m, else: (_ -> nil)
  end
end
