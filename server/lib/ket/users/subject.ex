defmodule Ket.Users.Subject do
  @moduledoc """
  Data subject resolution for DSRs (06 §5.6.3 step `ResolveSubject`, §9 `Ket.Users.resolve_subject/2`): from one
  identifier to every id the person has in the environment, across identity merges and devices.

    1. seeds: an `app_user_id` or `anonymous_id` gives its derived `usr_` id (`Ket.ID.derive_user/3`); a `user_id`
       is itself; an `email` is every user whose `$email` (or `email`) profile property is that address;
    2. each seed's canonical id (`Ket.Users.Identity.canonical/2`) and every id merged into it
       (`Ket.Users.Identity.merged_ids/2`);
    3. the distinct ids those users' events and identity overrides carry (`events.anonymous_id` / `app_user_id`,
       `user_id_overrides.from_distinct_id`), and their `user_devices` device ids.

  Returns plain lists (`usr_` ids, strings, device UUID strings); `Ket.Compliance.Subject` wraps them. ClickHouse:
  `opts[:conn]`, else `config :ket, Ket.Users, ch:`, else `:read`.
  """
  alias Ket.Error
  alias Ket.Users.Identity

  @type set :: %{
          user_ids: [String.t()],
          app_user_ids: [String.t()],
          anonymous_ids: [String.t()],
          device_ids: [String.t()]
        }

  @doc "Resolves `{kind, value}` (`:app_user_id | :anonymous_id | :user_id | :email`) in `env_id`."
  @spec resolve(String.t(), {atom(), String.t()}, keyword()) :: {:ok, set()} | {:error, Error.t()}
  def resolve(env_id, {kind, value}, opts \\ []) when is_binary(value) do
    with {:ok, seeds, base} <- seeds(env_id, kind, value, opts),
         {:ok, users} <- expand(env_id, seeds),
         {:ok, apps, anons} <- distinct_ids(env_id, users, opts),
         {:ok, devices} <- devices(env_id, users, opts) do
      {:ok,
       %{
         user_ids: Enum.sort(users),
         app_user_ids: Enum.sort(Enum.uniq(base.app ++ apps)),
         anonymous_ids: Enum.sort(Enum.uniq(base.anon ++ anons)),
         device_ids: Enum.sort(devices)
       }}
    end
  end

  defp seeds(env_id, :app_user_id, v, _opts),
    do: {:ok, [Ket.ID.derive_user(env_id, :app_user, v)], %{app: [v], anon: []}}

  defp seeds(env_id, :anonymous_id, v, _opts),
    do: {:ok, [Ket.ID.derive_user(env_id, :anonymous, v)], %{app: [], anon: [v]}}

  defp seeds(_env_id, :user_id, v, _opts) do
    case Ket.ID.decode(v, "usr") do
      {:ok, _} -> {:ok, [v], %{app: [], anon: []}}
      :error -> {:error, Error.new(:invalid_input, "user_id must be a usr_ id")}
    end
  end

  defp seeds(env_id, :email, v, opts) do
    d = Ket.Analytics.dialect()
    email = d.json_string("value")

    sql = """
    SELECT DISTINCT #{d.str("user_id")} FROM #{d.final("user_properties")}
    WHERE env_id = {env:UUID} AND key IN ('$email', 'email') AND is_deleted = 0
      AND (#{d.lower(email)} = #{d.lower("{v:String}")}
        OR #{d.in_list(email, "{h:Array(String)}")})
    """

    params = %{"env" => env_uuid(env_id), "v" => v, "h" => opts[:hashes] || []}

    with {:ok, rows} <- query(opts, sql, params),
         do: {:ok, Enum.map(rows, fn [u] -> usr(u) end), %{app: [], anon: []}}
  end

  defp seeds(_env_id, _kind, _v, _opts),
    do: {:error, Error.new(:invalid_input, "unknown subject kind")}

  # a canonical lookup that fails keeps the seed: erasure must not stop at an unreachable identity cache
  defp expand(env_id, seeds) do
    Enum.reduce_while(seeds, {:ok, MapSet.new(seeds)}, fn seed, {:ok, acc} ->
      canonical =
        case Identity.canonical(env_id, seed) do
          {:ok, c} -> c
          _ -> seed
        end

      case Identity.merged_ids(env_id, canonical) do
        {:ok, ids} ->
          {:cont, {:ok, acc |> MapSet.put(canonical) |> MapSet.union(MapSet.new(ids))}}

        {:error, _} = e ->
          {:halt, e}
      end
    end)
    |> case do
      {:ok, set} -> {:ok, MapSet.to_list(set)}
      e -> e
    end
  end

  defp distinct_ids(_env_id, [], _opts), do: {:ok, [], []}

  defp distinct_ids(env_id, users, opts) do
    p = %{"env" => env_uuid(env_id), "us" => Enum.map(users, &uuid/1)}
    d = Ket.Analytics.dialect()
    us = "{us:Array(UUID)}"

    events = """
    SELECT DISTINCT anonymous_id, app_user_id FROM events
    WHERE env_id = {env:UUID} AND #{d.in_list("user_id", us)}
    """

    overrides = """
    SELECT DISTINCT #{d.str("from_user_id")}, from_distinct_id FROM user_id_overrides
    WHERE env_id = {env:UUID} AND (#{d.in_list("from_user_id", us)} OR #{d.in_list("to_user_id", us)})
      AND from_distinct_id != ''
    """

    with {:ok, ev} <- query(opts, events, p),
         {:ok, ov} <- query(opts, overrides, p) do
      apps = for [_, a] <- ev, a != "", do: a
      anons = for [a, _] <- ev, a != "", do: a
      # an override's distinct id is the anonymous or app id its from-user was derived from
      ov_anons =
        for [from, d] <- ov, Ket.ID.derive_user(env_id, :anonymous, d) == usr(from), do: d

      ov_apps = for [from, d] <- ov, Ket.ID.derive_user(env_id, :app_user, d) == usr(from), do: d

      {:ok, Enum.uniq(apps ++ ov_apps), Enum.uniq(anons ++ ov_anons)}
    end
  end

  defp devices(_env_id, [], _opts), do: {:ok, []}

  defp devices(env_id, users, opts) do
    d = Ket.Analytics.dialect()

    sql = """
    SELECT DISTINCT #{d.str("device_id")} FROM user_devices
    WHERE env_id = {env:UUID} AND #{d.in_list("user_id", "{us:Array(UUID)}")}
    """

    with {:ok, rows} <-
           query(opts, sql, %{"env" => env_uuid(env_id), "us" => Enum.map(users, &uuid/1)}),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  defp query(opts, sql, params) do
    conn = opts[:conn] || Application.get_env(:ket, Ket.Users, [])[:ch] || :read

    case Ket.Analytics.query({sql, params}, conn: conn) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp env_uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp uuid(usr_id) do
    {:ok, bin} = Ket.ID.decode(usr_id, "usr")
    Ecto.UUID.cast!(bin)
  end

  defp usr(uuid), do: Ket.ID.encode("usr", Ecto.UUID.dump!(uuid))
end
