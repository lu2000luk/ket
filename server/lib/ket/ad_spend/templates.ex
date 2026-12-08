defmodule Ket.AdSpend.Templates do
  @moduledoc """
  The script source pack (22 §9.7, R-41b): ready-made scripts for TikTok, Microsoft, Reddit, Snapchat, Pinterest
  and X Ads in `priv/ad_spend/templates/<id>.ts`, each with the shared helpers of `_common.ts` inlined at its
  `/*@common*/` line, so the file a project gets is one self-contained script.

  A template's header names its metadata (`// @version`, `@title`, `@api`, `@secrets`, `@hosts`, `@config`); its
  cron job is `schedules.cron("adSpend", ...)` and it writes to the source named after the template (`SOURCE`).
  It goes into the project repo as `scripts/ad-spend-<platform>/index.ts` (one script per platform, slug
  `ad-spend-<platform>`, since a `scripts/<slug>/` directory is one script).

  `status/2` compares the repo copy with the template: `missing`, `current`, `update_available` (the copy is an
  older shipped version, byte for byte, so it may be replaced) or `edited` (it matches no shipped version: the
  dashboard shows the diff and never overwrites it). When a template changes, add the old content's SHA-256 to
  `@history` under its id (`config :ket, #{inspect(__MODULE__)}, history:` replaces it in tests).
  """
  alias Ket.Error

  @dir Path.expand("../../../priv/ad_spend/templates", __DIR__)
  @ids ~w(tiktok_ads microsoft_ads reddit_ads snapchat_ads pinterest_ads x_ads)
  @common_path Path.join(@dir, "_common.ts")
  @external_resource @common_path
  for id <- @ids, do: @external_resource(Path.join(@dir, id <> ".ts"))

  # id => SHA-256 (hex) of every earlier shipped version's content
  @history %{}

  @list_fields ~w(secrets hosts config)
  @common File.read!(@common_path)

  @templates (for id <- @ids do
                raw = File.read!(Path.join(@dir, id <> ".ts"))
                content = String.replace(raw, "/*@common*/\n", @common)

                meta =
                  for [_, k, v] <- Regex.scan(~r{^// @(\w+) (.+)$}m, raw), into: %{} do
                    {k, if(k in @list_fields, do: String.split(v), else: String.trim(v))}
                  end

                [_, cron] = Regex.run(~r/schedules\.cron\("adSpend", "([^"]+)"\)/, raw)
                short = String.replace_suffix(id, "_ads", "")

                %{
                  id: id,
                  version: String.to_integer(meta["version"]),
                  title: meta["title"],
                  api: meta["api"],
                  secrets: meta["secrets"],
                  hosts: meta["hosts"],
                  config: meta["config"],
                  script: "ad-spend-" <> short,
                  path: "scripts/ad-spend-#{short}/index.ts",
                  job: "adSpend",
                  cron: cron,
                  content: content,
                  sha: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)
                }
              end)

  @doc "The template ids."
  @spec ids() :: [String.t()]
  def ids, do: @ids

  @doc "Every template (content included)."
  @spec list() :: [map()]
  def list, do: @templates

  @doc "One template by id."
  @spec get(term()) :: {:ok, map()} | {:error, Error.t()}
  def get(id) do
    case Enum.find(@templates, &(&1.id == id)) do
      nil ->
        {:error, Error.new(:invalid_input, "unknown template #{inspect(id)}", %{templates: @ids})}

      t ->
        {:ok, t}
    end
  end

  @doc "The SHA-256 (hex) of `content`."
  @spec sha(binary()) :: String.t()
  def sha(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)

  @doc "How the repo copy (`nil`: none) stands against the template (see the moduledoc)."
  @spec status(map(), binary() | nil) :: String.t()
  def status(_t, nil), do: "missing"

  def status(t, content) do
    s = sha(content)

    cond do
      s == t.sha -> "current"
      s in history(t.id) -> "update_available"
      true -> "edited"
    end
  end

  # `config :ket, Ket.AdSpend.Templates, history: %{id => [sha]}` replaces @history (tests)
  defp history(id),
    do:
      :ket
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:history, @history)
      |> Map.get(id, [])

  @doc """
  The source attributes a template fills (kind `script`, its script and job, the platform and the source name its
  `SOURCE` writes to) under the caller's `attrs`.
  """
  @spec source_attrs(map(), map()) :: map()
  def source_attrs(t, attrs) do
    Map.merge(
      %{
        "kind" => "script",
        "name" => t.id,
        "platform" => t.id,
        "script" => t.script,
        "job" => t.job,
        "template" => t.id
      },
      Map.reject(attrs, fn {_k, v} -> is_nil(v) end)
    )
  end
end
