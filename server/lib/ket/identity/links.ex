defmodule Ket.Identity.Links do
  @moduledoc """
  Linked environments (02 §8.6, OD-31): an env opted in with `environments.identity_link_env_id` reads the linked
  env's end users, read only. The id is derived with the linked env (`Ket.ID.derive_user/3`), then resolved to its
  canonical id there, so the same person is found although `usr_` ids differ per env.

  Readable: properties (the canonical id and its merged set, 02 §8.5) and User Store keys (`$` keys excluded).
  This module has no write: every write stays in the caller's own env. For the scripts bridge (`ctx.user.linked`),
  the dashboard and the `users.linked_get` Op.
  """
  alias Ket.{Error, Identity, Tenancy}

  @type kind :: :anonymous | :app_user

  @doc "Sets (`link_env_id`) or clears (`nil`) the env's link; `Ket.Tenancy` validates it (same project, no chains)."
  def set(env, link_env_id),
    do: Tenancy.update_environment(env, %{identity_link_env_id: link_env_id})

  @doc """
  The linked env and canonical `usr_` id there of the end user with `distinct_id` of `kind` in `env_id`.
  Opts: `:conn`, `:database` (`Ket.Identity`).
  """
  @spec resolve(String.t(), kind, String.t(), keyword) ::
          {:ok, %{env_id: String.t(), user_id: String.t()}} | {:error, Error.t()}
  def resolve(env_id, kind, distinct_id, opts \\ []) do
    with {:ok, link} <- link_of(env_id),
         {:ok, link_uuid} <- Identity.uuid(link, "env"),
         {:ok, uuid} <- Identity.uuid(Ket.ID.derive_user(link, kind, distinct_id), "usr") do
      ch = Identity.ch(opts, Ket.CH.Read)

      %{rows: rows} =
        Ch.query!(
          ch.conn,
          "SELECT toString(to_user_id) FROM #{ch.db}.user_id_overrides_latest " <>
            "WHERE env_id = {e:UUID} AND from_user_id = {u:UUID}",
          %{"e" => link_uuid, "u" => uuid}
        )

      canonical = if rows == [], do: uuid, else: hd(hd(rows))
      {:ok, %{env_id: link, user_id: Identity.id(canonical, "usr")}}
    end
  end

  @doc "`resolve/4` plus the user's properties (`%{key => %{value, type}}`) and non-`$` User Store entries."
  @spec profile(String.t(), kind, String.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def profile(env_id, kind, distinct_id, opts \\ []) do
    with {:ok, %{env_id: link, user_id: user} = ref} <- resolve(env_id, kind, distinct_id, opts),
         {:ok, kv} <- Ket.UserKV.list(link, user) do
      {:ok,
       Map.merge(ref, %{
         properties: properties(link, user, opts),
         kv: Enum.reject(kv, &String.starts_with?(&1.key, "$"))
       })}
    end
  end

  @doc "One User Store key of the linked user; `$` keys are never shared."
  def kv_get(env_id, kind, distinct_id, key, opts \\ [])

  def kv_get(_env_id, _kind, _distinct_id, "$" <> _, _opts),
    do:
      {:error,
       Error.new(:invalid_input, "reserved keys are not shared", %{reason: "reserved_key"})}

  def kv_get(env_id, kind, distinct_id, key, opts) do
    with {:ok, %{env_id: link, user_id: user}} <- resolve(env_id, kind, distinct_id, opts),
         do: Ket.UserKV.get(link, user, key)
  end

  defp link_of(env_id) do
    case Tenancy.get_environment(env_id) do
      %{identity_link_env_id: link} when is_binary(link) ->
        if Tenancy.get_environment(link),
          do: {:ok, link},
          else: {:error, Error.new(:not_found, "linked environment not found")}

      %{} ->
        {:error, Error.new(:not_found, "environment has no identity link")}

      nil ->
        {:error, Error.new(:not_found, "environment not found")}
    end
  end

  defp properties(link, user, opts) do
    ch = Identity.ch(opts, Ket.CH.Read)
    {:ok, e} = Identity.uuid(link, "env")
    {:ok, u} = Identity.uuid(user, "usr")

    Ch.query!(
      ch.conn,
      """
      SELECT key, argMax(value, version), toString(argMax(value_type, version))
      FROM #{ch.db}.user_properties
      WHERE env_id = {e:UUID} AND (user_id = {u:UUID} OR user_id IN (
        SELECT from_user_id FROM #{ch.db}.user_id_overrides FINAL
        WHERE env_id = {e:UUID} AND to_user_id = {u:UUID} AND is_deleted = 0))
      GROUP BY key HAVING argMax(is_deleted, version) = 0
      """,
      %{"e" => e, "u" => u}
    ).rows
    |> Map.new(fn [k, v, t] -> {k, %{value: v, type: t}} end)
  end
end
