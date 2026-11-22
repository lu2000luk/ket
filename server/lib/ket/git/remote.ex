defmodule Ket.Git.Remote do
  @moduledoc """
  A linked remote (`git_remotes`, 03 §21.3, §21.6): a GitHub, GitLab or Gitea repository pull-mirrored into the
  project's repository. `branch_map` is `[%{"remote" => glob, "local" => template}]` (first match wins; `*` in the
  remote glob captures, `$1`..`$9` in the local template insert the captures). `auth_secret` names a project secret
  whose value in `env_id` is the token, sent as HTTP Basic `<username>:<token>` (`username` defaults per `kind`:
  `x-access-token` GitHub, `oauth2` GitLab, the token owner for Gitea). `env_id` also holds the incoming webhook
  endpoint `webhook_id`. `state`: `branches` (per remote branch its last imported `sha`, `local` branch, `commit`,
  `error`), `error`, `failures` (consecutive failed syncs), `paused_reason`, `last_trigger`.
  """
  use Ket.ID.Schema, prefix: "rmt"

  alias Ket.Git.Client

  @type t :: %__MODULE__{}

  @kinds [:github, :gitlab, :gitea]
  @modes [:off, :canary, :stable]

  @doc "The host kinds (verification and auth presets)."
  def kinds, do: @kinds

  @doc "The `auto_deploy` modes."
  def modes, do: @modes

  schema "git_remotes" do
    field :repo_id, Ket.ID.Type, prefix: "repo"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :kind, Ecto.Enum, values: @kinds
    field :url, :string
    field :username, :string
    field :auth_secret, :string
    field :path_prefix, :string, default: ""
    field :branch_map, Ket.Types.JSON
    field :auto_deploy, Ecto.Enum, values: @modes, default: :off
    field :canary_percent, :integer, default: 10
    field :webhook_id, Ket.ID.Type, prefix: "whk"
    field :poll_seconds, :integer, default: 300
    field :enabled, :boolean, default: true
    field :state, Ket.Types.JSON, default: %{}
    field :last_sync_at, :utc_datetime_usec
    field :created_by, :string
    timestamps()
  end

  @fields ~w(env_id kind url username auth_secret path_prefix branch_map auto_deploy canary_percent poll_seconds enabled)a

  @doc false
  def changeset(r, attrs) do
    r
    |> cast(attrs, @fields)
    |> update_change(:path_prefix, &String.trim(&1, "/"))
    |> validate_required([:env_id, :kind, :url, :branch_map])
    |> validate_length(:url, max: 2048)
    |> validate_change(:url, &url/2)
    |> validate_format(:username, ~r/\A[^:\s]{1,200}\z/,
      message: "must be 1-200 characters without : or spaces"
    )
    |> validate_format(:auth_secret, ~r/\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/,
      message: "must be a secret name"
    )
    |> validate_length(:path_prefix, max: 500)
    |> validate_change(:path_prefix, &path_prefix/2)
    |> validate_number(:canary_percent, greater_than_or_equal_to: 1, less_than_or_equal_to: 100)
    |> validate_change(:poll_seconds, &poll/2)
    |> validate_change(:branch_map, &branch_map/2)
    |> unique_constraint(:webhook_id)
  end

  # https only in v1 (03 §21.6); `config :ket, Ket.Git.Client, allow_http: true` lets tests use a local server
  defp url(:url, url) do
    allowed = if Client.allow_http?(), do: ["https", "http"], else: ["https"]

    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(h) and h != "" ->
        if s in allowed, do: [], else: [url: "must be an https:// URL"]

      {:ok, %URI{userinfo: u}} when is_binary(u) ->
        [url: "must not carry credentials (use auth_secret)"]

      _ ->
        [url: "must be an https:// URL without query or fragment"]
    end
  end

  defp path_prefix(:path_prefix, ""), do: []

  defp path_prefix(:path_prefix, p) do
    if Enum.all?(
         String.split(p, "/"),
         &(&1 not in ["", ".", ".."] and String.downcase(&1) != ".git")
       ),
       do: [],
       else: [path_prefix: "must be a relative directory path"]
  end

  defp poll(:poll_seconds, s) when s == 0 or (is_integer(s) and s >= 60 and s <= 86_400), do: []
  defp poll(:poll_seconds, _), do: [poll_seconds: "must be 0 (no polling) or 60..86400"]

  defp branch_map(:branch_map, m) when is_list(m) and m != [] and length(m) <= 50 do
    case Enum.find_value(m, &entry_error/1) || duplicate(m) do
      nil -> []
      msg -> [branch_map: msg]
    end
  end

  defp branch_map(:branch_map, _), do: [branch_map: "must list 1-50 {remote, local} entries"]

  defp entry_error(%{"remote" => r, "local" => l} = e)
       when is_binary(r) and is_binary(l) and map_size(e) == 2 do
    stars = r |> String.graphemes() |> Enum.count(&(&1 == "*"))
    caps = for [_, n] <- Regex.scan(~r/\$(\d)/, l), do: String.to_integer(n)
    env? = String.starts_with?(l, "env/")

    Enum.find_value(
      [
        {Ket.Git.valid_ref_name?("refs/heads/" <> String.replace(r, "*", "x")),
         "#{inspect(r)} is not a branch glob"},
        {Ket.Git.valid_ref_name?("refs/heads/" <> String.replace(l, ~r/\$\d/, "x")),
         "#{inspect(l)} is not a branch name"},
        {Enum.all?(caps, &(&1 in 1..stars//1)),
         "#{inspect(l)} uses a capture #{inspect(r)} does not have"},
        {not env? or (caps == [] and stars == 0),
         "env branches are mapped one remote branch each"}
      ],
      fn {ok?, msg} -> if !ok?, do: msg end
    )
  end

  defp entry_error(_), do: "each entry is {\"remote\": glob, \"local\": branch}"

  defp duplicate(m) do
    literals = for %{"local" => l} <- m, not String.contains?(l, "$"), do: l

    if length(literals) == length(Enum.uniq(literals)),
      do: nil,
      else: "a local branch is mapped twice"
  end
end
