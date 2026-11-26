defmodule Ket.OAuth.Scopes do
  @moduledoc """
  OAuth scopes (07 §4.11): the permission strings of 01 §4.5 (`<resource>:<action>` and the specials), plus the
  family wildcard `<resource>:*` (= admin). `mcp:connect` is always granted: every `/mcp` call needs it. The
  hierarchy (`admin ⊃ delete ⊃ write ⊃ read`, `deploy ⊃ write` for scripts and flags) is `Ket.Authz.covers?/2`.
  """
  alias Ket.Authz

  # 07 §4.10: protected resource metadata lists only the minimal read set; write scopes come through step-up
  # (+ projects:read: `projects_list` is where every session starts)
  @supported ~w(mcp:connect projects:read analytics:read insights:read flags:read crashes:read users:read
    scripts:read ai:read feedback:read)
  @max 100

  @doc "The scopes the protected resource metadata advertises (and the default when a client asks for none)."
  @spec supported() :: [String.t()]
  def supported, do: @supported

  @doc "Every scope a client may ask for (AS metadata `scopes_supported`)."
  @spec all() :: [String.t()]
  def all, do: Authz.permissions()

  @doc "Whether `scope` is a registered permission or a `<resource>:*` family wildcard."
  @spec valid?(String.t()) :: boolean()
  def valid?(scope) when is_binary(scope) do
    case String.split(scope, ":") do
      [r, "*"] -> Authz.valid?("#{r}:read")
      _ -> Authz.valid?(scope)
    end
  end

  def valid?(_scope), do: false

  @doc """
  Parses a space-separated `scope` parameter: `{:ok, scopes}` (deduplicated, `mcp:connect` first; nil or blank =
  `supported/0`) or `{:error, unknown}` listing the scopes Ket does not know.
  """
  @spec parse(String.t() | nil) :: {:ok, [String.t()]} | {:error, [String.t()]}
  def parse(nil), do: {:ok, @supported}

  def parse(scope) when is_binary(scope) do
    case String.split(scope, " ", trim: true) do
      [] ->
        {:ok, @supported}

      list when length(list) > @max ->
        {:error, ["(more than #{@max} scopes)"]}

      list ->
        case Enum.reject(list, &valid?/1) do
          [] -> {:ok, normalize(list)}
          bad -> {:error, bad}
        end
    end
  end

  def parse(_scope), do: {:error, ["(not a string)"]}

  @doc "`mcp:connect` first, then the rest without duplicates."
  @spec normalize([String.t()]) :: [String.t()]
  def normalize(scopes), do: Enum.uniq(["mcp:connect" | scopes])

  @doc "Only the reading scopes (the consent screen's read-only switch): `*:read`, `mcp:connect`, `pii:read`."
  @spec read_only([String.t()]) :: [String.t()]
  def read_only(scopes),
    do:
      Enum.filter(scopes, &(String.ends_with?(&1, ":read") or &1 == "mcp:connect"))
      |> normalize()

  @doc "Whether the granted `scopes` cover permission `needed` (07 §4.11 hierarchy)."
  @spec covers?([String.t()], String.t()) :: boolean()
  def covers?(scopes, needed), do: Enum.any?(scopes, &Authz.covers?(&1, needed))

  @verbs %{
    "read" => "Read",
    "write" => "Create and change",
    "delete" => "Delete",
    "deploy" => "Deploy",
    "admin" => "Administer",
    "*" => "Fully manage"
  }

  @specials %{
    "mcp:connect" => "Connect to Ket and read its docs",
    "pii:read" => "See personal data of your app's users",
    "data:export" => "Export data",
    "members:manage" => "Manage org members",
    "secrets:reveal" => "Reveal secret values",
    "scripts:grant" => "Grant capabilities to scripts",
    "ai:debug" => "Read AI request bodies",
    "messaging:send" => "Send messages to your app's users",
    "audiences:sync" => "Sync audiences to ad platforms",
    "instance:admin" => "Administer this Ket instance"
  }

  @doc "A human sentence for the consent screen, e.g. `flags:write` → \"Create and change flags\"."
  @spec describe(String.t()) :: String.t()
  def describe(scope) do
    case {@specials[scope], String.split(scope, ":")} do
      {nil, [r, a]} -> "#{Map.get(@verbs, a, a)} #{String.replace(r, "_", " ")}"
      {nil, _} -> scope
      {text, _} -> text
    end
  end

  @doc "Whether `scope` only reads (the consent screen groups and badges it)."
  @spec read?(String.t()) :: boolean()
  def read?(scope), do: String.ends_with?(scope, ":read") or scope == "mcp:connect"
end
