defmodule Ket.Scripts.Capabilities do
  @moduledoc """
  The capability manifest (03 §9.4; the `Ket.Capabilities` shape of 03 §7): what `capabilities({...})` in a script
  requests. `validate/1` checks it at build time, `escalation/2` is the diff a deploy is gated on (`scripts:grant`),
  and `grants/1` turns the approved set (`script_deployments.granted_caps`) into the bridge permissions an
  invocation runs with (`Ket.Scripts.Bridge.Catalog`, checked with `Ket.Authz.covers?/2`).

  Shape: `kv`, `users`, `computed`, `policies`, `experiments`: `"read" | "write"`; `flags`: `"read" |
  "override" | "write"`; `events`: a list of event names or `"*"`; `connectors`: `%{name => "read" | "write"}`;
  `ai`: a subset of `["decide", "complete", "prompts"]`; `notify`: a list of integration names or `"*"` (12 §2.5);
  `jobs`, `offers`, `journeys`, `messaging`, `pii`: booleans (`journeys` and `messaging` grant
  `messaging:send`, R-28). As built (Milestone B): `cohorts`,
  `insights` and `sql` take `"read"` too, so the bridge's read ops of those resources can be granted.
  As built (Milestone G, #422): `adSpend: "read" | "write"` grants `ad_spend:read` / `ad_spend:write`
  (`utils.adSpend`). As built (#431): `annotations: "read" | "write"` grants `annotations:read` /
  `annotations:write` (`utils.annotations`, 22 §20). As built (#424): `legal: "read" | "write"` grants `legal:read` /
  `legal:write` (`utils.legal`, 22 §18). As built (#554, 26 §15.2): `metrics: "read"` grants
  `metrics:read` (`utils.metrics`: KRM series, PromQL and the monitors, each bridge op adding the Op permission it
  runs with). As built (#565, 27 §18.1):
  `railway: "read" | "admin"` grants `railway:read` / `railway:admin` (`utils.railway`); `all` includes `read` only,
  `admin` (it changes the deployment) must be named.
  As built (#413, 21 §10): `ketPeers: %{name => "read" | "write"}`, the `ket` integrations `utils.ket.connect` may
  call (`ket_peers:read`; `write` adds Ops that are not reads: `Ket.Scripts.Bridge.Grants.peer/2`), and
  `obs: "read"` for `utils.obs`, which grants `obs:read` and, for its PromQL, `metrics:read`.
  As built (#586, 28 §18.1): `cloudflare: "read" | "admin"` grants
  `cloudflare:read` / `cloudflare:admin` (`utils.cloudflare`) by railway's rule: `admin` changes the Cloudflare account.

  `capabilities("all")` (R-26) is stored as `%{"all" => true}` and must stand alone: every capability at its widest
  level, including ones a later Ket version adds (`all?/1`; `Ket.Scripts.Bridge.Grants` passes every fine-grained
  check for it, the hook variant's allowlist still applies).
  """
  alias Ket.Scripts.Bridge.Catalog

  @rw ~w(read write)
  @leveled %{
    "kv" => @rw,
    "users" => @rw,
    "computed" => @rw,
    "policies" => @rw,
    "experiments" => @rw,
    "flags" => ~w(read override write),
    "cohorts" => ~w(read),
    "insights" => ~w(read),
    "sql" => ~w(read),
    "adSpend" => @rw,
    "annotations" => @rw,
    "legal" => @rw,
    "metrics" => ~w(read),
    "railway" => ~w(read admin),
    "obs" => ~w(read),
    "cloudflare" => ~w(read admin)
  }
  # %{name => "read" | "write"}
  @named ~w(connectors ketPeers)
  # never part of `all`: they change the deployment (R-46) or the Cloudflare account (R-47), so they are granted by name
  @by_name_only ~w(railway:admin cloudflare:admin)
  @flags ~w(jobs offers journeys messaging pii)
  @ai ~w(decide complete prompts)
  @name ~r/^[A-Za-z0-9_$.:\-]{1,128}$/
  @all_label "all capabilities (current and future)"
  # what `all` grants today, as a capability map (grants/1)
  @widest %{
    "kv" => "write",
    "users" => "write",
    "computed" => "write",
    "policies" => "write",
    "experiments" => "write",
    "flags" => "write",
    "cohorts" => "read",
    "insights" => "read",
    "sql" => "read",
    "adSpend" => "write",
    "annotations" => "write",
    "legal" => "write",
    "metrics" => "read",
    "railway" => "read",
    "obs" => "read",
    "ketPeers" => %{"*" => "write"},
    "cloudflare" => "read",
    "events" => "*",
    "connectors" => %{"*" => "write"},
    "notify" => "*",
    "ai" => ["complete", "decide", "prompts"],
    "jobs" => true,
    "offers" => true,
    "journeys" => true,
    "messaging" => true,
    "pii" => true
  }

  @doc ~s|Whether `caps` is `capabilities("all")` (`%{"all" => true}`, string or atom key).|
  @spec all?(term()) :: boolean()
  def all?(%{"all" => true}), do: true
  def all?(%{all: true}), do: true
  def all?(_), do: false

  @doc "Whether `caps` grants `ai: [\"decide\"]` (the AI decision deadlines, 03 §6.2; `all` does)."
  @spec decide?(term()) :: boolean()
  def decide?(caps) when is_map(caps), do: all?(caps) or "decide" in List.wrap(caps["ai"])
  def decide?(_), do: false

  @doc "Validates a requested capability map; `nil` is none. Returns the map with `false` flags dropped."
  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(nil), do: {:ok, %{}}
  def validate("all"), do: {:ok, %{"all" => true}}

  def validate(caps) when is_map(caps) and (is_map_key(caps, "all") or is_map_key(caps, :all)) do
    if map_size(caps) == 1 and all?(caps),
      do: {:ok, %{"all" => true}},
      else: {:error, "capabilities.all: expected {all: true} alone (or capabilities(\"all\"))"}
  end

  def validate(caps) when is_map(caps) do
    Enum.reduce_while(caps, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case check(to_string(k), v) do
        :drop -> {:cont, {:ok, acc}}
        {:ok, v} -> {:cont, {:ok, Map.put(acc, to_string(k), v)}}
        {:error, msg} -> {:halt, {:error, "capabilities.#{k}: #{msg}"}}
      end
    end)
  end

  def validate(_), do: {:error, "capabilities must be an object or \"all\""}

  defp check(k, v) when is_map_key(@leveled, k) do
    levels = Map.fetch!(@leveled, k)
    if v in levels, do: {:ok, v}, else: {:error, "expected one of #{Enum.join(levels, ", ")}"}
  end

  defp check(k, v) when k in @flags and is_boolean(v), do: if(v, do: {:ok, true}, else: :drop)
  defp check(k, _) when k in @flags, do: {:error, "expected a boolean"}
  defp check("events", "*"), do: {:ok, "*"}
  defp check("notify", "*"), do: {:ok, "*"}

  defp check("notify", names) when is_list(names) do
    if Enum.all?(names, &(is_binary(&1) and &1 =~ @name)),
      do: {:ok, names |> Enum.uniq() |> Enum.sort()},
      else: {:error, "expected \"*\" or a list of integration names"}
  end

  defp check("events", names) when is_list(names) do
    if Enum.all?(names, &(is_binary(&1) and &1 =~ @name)),
      do: {:ok, names |> Enum.uniq() |> Enum.sort()},
      else: {:error, "expected \"*\" or a list of event names"}
  end

  defp check("ai", list) when is_list(list) do
    if Enum.all?(list, &(&1 in @ai)),
      do: {:ok, list |> Enum.uniq() |> Enum.sort()},
      else: {:error, "expected a subset of #{inspect(@ai)}"}
  end

  defp check(k, m) when k in @named and is_map(m) do
    if Enum.all?(m, fn {n, l} -> to_string(n) =~ @name and l in @rw end),
      do: {:ok, Map.new(m, fn {n, l} -> {to_string(n), l} end)},
      else: {:error, "expected {name: \"read\" | \"write\"}"}
  end

  defp check(k, _) when k in ["events", "ai", "connectors", "ketPeers", "notify"],
    do: {:error, "invalid value"}

  defp check(_k, _), do: {:error, "unknown capability"}

  @doc """
  The capabilities `new` requests beyond `old` (both stored maps), as sorted `"<path>: <level>"` strings such as
  `"connectors.main: write"` or `"events: signup"`. Empty when `new` asks for nothing more (removing needs no
  approval, 03 §9.4). Going to `all` from anything else is `"all capabilities (current and future)"`; going from
  `all` to anything is a removal (R-26).
  """
  @spec escalation(map() | nil, map() | nil) :: [String.t()]
  def escalation(old, new) do
    cond do
      all?(old) -> []
      all?(new) -> [@all_label]
      true -> diff(old, new)
    end
  end

  defp diff(old, new) do
    have = entries(old || %{})

    for(
      {path, level, label} <- entries(new || %{}),
      not covered?(have, path, level),
      uniq: true,
      do: label
    )
    |> Enum.sort()
  end

  defp covered?(have, path, level) do
    Enum.any?(have, fn {p, l, _} ->
      l >= level and
        (p == path or (p == "events.*" and String.starts_with?(path, "events.")) or
           (p == "notify.*" and String.starts_with?(path, "notify.")))
    end)
  end

  # {path, rank, label}: a higher rank covers a lower one on the same path
  defp entries(caps) do
    Enum.flat_map(caps, fn
      {k, v} when is_map_key(@leveled, k) ->
        rank = Enum.find_index(Map.fetch!(@leveled, k), &(&1 == v)) + 1
        [{k, rank, "#{k}: #{v}"}]

      {"events", "*"} ->
        [{"events.*", 1, "events: *"}]

      {"events", names} ->
        for n <- names, do: {"events." <> n, 1, "events: #{n}"}

      {"notify", "*"} ->
        [{"notify.*", 1, "notify: *"}]

      {"notify", names} ->
        for n <- names, do: {"notify." <> n, 1, "notify: #{n}"}

      {"ai", list} ->
        for a <- list, do: {"ai." <> a, 1, "ai: #{a}"}

      {k, m} when k in @named ->
        Enum.map(m, &named(k, &1))

      {k, true} ->
        [{k, 1, "#{k}: true"}]

      _ ->
        []
    end)
  end

  defp named(k, {n, l}), do: {"#{k}.#{n}", if(l == "write", do: 2, else: 1), "#{k}.#{n}: #{l}"}

  @doc "The bridge permissions (`kv:write`, `events:write`, ...) a deployment with `caps` grants its invocations."
  @spec grants(map() | nil) :: [String.t()]
  def grants(caps) do
    if all?(caps),
      # every coarse permission the bridge knows, so an op a later version adds is covered too
      do: Enum.sort(Enum.uniq(grant_list(@widest) ++ Catalog.capabilities()) -- @by_name_only),
      else: grant_list(caps)
  end

  defp grant_list(caps) do
    (caps || %{})
    |> Enum.flat_map(fn
      {"flags", "read"} ->
        ["flags:read"]

      {"flags", _} ->
        ["flags:write"]

      # 22 §9.4: the script capability `adSpend` stands for the `ad_spend` resource
      {"adSpend", v} ->
        ["ad_spend:#{v}"]

      # obs.promql is a bridge op of `metrics` too
      {"obs", v} ->
        ["obs:#{v}", "metrics:read"]

      {k, v} when is_map_key(@leveled, k) ->
        ["#{k}:#{v}"]

      {"events", _} ->
        ["events:write"]

      {"connectors", m} when map_size(m) > 0 ->
        [if("write" in Map.values(m), do: "connectors:write", else: "connectors:read")]

      {"ketPeers", m} when map_size(m) > 0 ->
        [if("write" in Map.values(m), do: "ket_peers:write", else: "ket_peers:read")]

      {"ai", list} ->
        Enum.map(list, &if(&1 in ["decide", "prompts"], do: "ai:read", else: "ai:write"))

      {"jobs", true} ->
        ["jobs:write"]

      {"offers", true} ->
        ["offers:write"]

      # enrolling or messaging an end user is a send (R-28)
      {"journeys", true} ->
        ["messaging:send"]

      {"messaging", true} ->
        ["messaging:send"]

      {"pii", true} ->
        ["pii:read"]

      _ ->
        []
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end
end
