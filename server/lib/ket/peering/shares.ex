defmodule Ket.Peering.Shares do
  @moduledoc """
  Shares and their keys (21 §8.1–§8.2). A share has one active `ket_shr_` key whose authority is exactly the share:
  the key cache row carries the share's scope (`Ket.Keys`), so an edit or a revoke re-broadcasts that row and
  applies on every node within a second.
  """
  import Ecto.Query, only: [from: 2]

  alias Ecto.Changeset, as: C
  alias Ket.{Error, Keys, Repo, Tenancy}
  alias Ket.Peering.{Instance, Request, Share}
  alias Ket.Repo.Page

  @doc "One page of `org_id`'s shares, newest first: `limit`, `after`, `q` (name), `revoked` (include them)."
  def list(org_id, opts) do
    q = from(s in Share, where: s.org_id == ^org_id)
    q = if opts[:revoked], do: q, else: from(s in q, where: is_nil(s.revoked_at))

    q
    |> Page.search([:name, :description], opts[:q])
    |> Page.query([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc "The share `id` of `org_id` (revoked ones too)."
  @spec get(String.t(), String.t()) :: {:ok, Share.t()} | {:error, Error.t()}
  def get(org_id, id) do
    with {:ok, id} <- Ecto.Type.cast(Share.__schema__(:type, :id), id),
         %Share{} = share <- Repo.one(from s in Share, where: s.id == ^id and s.org_id == ^org_id) do
      {:ok, share}
    else
      _ -> {:error, Error.new(:not_found, "share not found")}
    end
  end

  @doc "Creates a share and its key: `{:ok, share, token}`, the token shown once."
  @spec create(String.t(), map(), String.t() | nil) ::
          {:ok, Share.t(), String.t()} | {:error, Error.t() | C.t()}
  def create(org_id, attrs, by) do
    base = %Share{org_id: org_id, created_by: by}

    Repo.transact_write(fn ->
      with {:ok, share} <- base |> Share.changeset(attrs) |> in_org(org_id) |> Repo.insert(),
           {:ok, token, _key} <- issue(share, by),
           do: {:ok, {share, token}}
    end)
    |> case do
      {:ok, {share, token}} -> {:ok, share, token}
      error -> error
    end
  end

  defp issue(share, by) do
    Keys.issue(%{
      kind: :shr,
      org_id: share.org_id,
      share_id: share.id,
      name: "share " <> String.slice(share.name, 0, 190),
      surfaces: Share.surfaces(share),
      created_by: member(by)
    })
  end

  defp member("mem_" <> _ = id), do: id
  defp member(_by), do: nil

  @doc """
  Changes a live share; `reset_peer: true` also forgets the pinned peer, so the next handshake pins again. Every
  node has the new scope within a second. `{:ok, share, changes}`.
  """
  def update(share, attrs, by)

  def update(%Share{revoked_at: nil} = share, attrs, by) do
    {reset, attrs} = Map.pop(attrs, :reset_peer)
    pin = if reset, do: [peer_instance_id: nil, peer_pinned_at: nil, peer: %{}], else: []

    cs =
      share
      |> Share.changeset(attrs)
      |> in_org(share.org_id)
      |> C.change([updated_by: by] ++ pin)

    Repo.transact_write(fn ->
      with {:ok, new} <- Repo.update(cs) do
        Keys.share_changed(new.id, Share.surfaces(new))
        {:ok, new}
      end
    end)
    |> case do
      {:ok, new} -> {:ok, new, diff(share, new)}
      error -> error
    end
  end

  def update(_share, _attrs, _by), do: revoked()

  defp revoked, do: {:error, Error.new(:conflict, "the share is revoked; create a new one")}

  defp diff(old, new) do
    for f <- Share.fields() ++ [:peer_instance_id],
        a = Map.get(old, f),
        b = Map.get(new, f),
        a != b,
        into: %{},
        do: {f, [a, b]}
  end

  @doc "Revokes a share and its keys on every node at once."
  @spec revoke(Share.t(), String.t() | nil) :: {:ok, Share.t()} | {:error, Error.t()}
  def revoke(%Share{revoked_at: nil} = share, by) do
    Repo.transact_write(fn ->
      with {:ok, share} <-
             share
             |> C.change(revoked_at: DateTime.utc_now(), revoked_by: by)
             |> Repo.update() do
        Keys.revoke_share(share.id)
        # a key still sealed for its requester is dead now
        Repo.update_all(from(r in Request, where: r.share_id == ^share.id), set: [sealed: nil])
        {:ok, share}
      end
    end)
  end

  def revoke(_share, _by), do: revoked()

  @doc "A new key for the share; the old one works for `grace_s` more seconds (at most `KET_PEERING_MAX_GRACE_DAYS`)."
  @spec rotate_key(Share.t(), non_neg_integer(), String.t() | nil) ::
          {:ok, String.t(), Keys.Key.t()} | {:error, term()}
  def rotate_key(%Share{revoked_at: nil} = share, grace_s, by) do
    days = Instance.setting(:peering_max_grace_days)

    case Keys.share_keys(share.id) do
      _ when grace_s > days * 86_400 ->
        {:error,
         Error.new(
           :invalid_input,
           "grace_s: an old key works at most #{days} days longer (#{days * 86_400}); KET_PEERING_MAX_GRACE_DAYS changes that"
         )}

      [key | older] ->
        replace_key(key, older, grace_s, by)

      [] ->
        issue(share, by)
    end
  end

  def rotate_key(_share, _grace_s, _by), do: revoked()

  # one rotation at a time keeps "one active key" true: earlier graces end now
  defp replace_key(key, older, grace_s, by) do
    rotated =
      Repo.transact_write(fn ->
        for k <- older, do: Keys.revoke(k.id)
        with {:ok, token, new} <- Keys.rotate(key, grace_s, member(by)), do: {:ok, {token, new}}
      end)

    with {:ok, {token, new}} <- rotated, do: {:ok, token, new}
  end

  @doc "The environments a share reaches now: `[%{id, slug, name, kind, project_id, project_slug}]`."
  @spec environments(map()) :: [map()]
  def environments(share) do
    for p <- Tenancy.list_projects(share.org_id),
        share.projects == nil or p.id in share.projects,
        e <- Tenancy.list_environments(p.id),
        share.envs == nil or e.id in share.envs,
        do: %{
          id: e.id,
          slug: e.slug,
          name: e.name,
          kind: to_string(e.kind),
          project_id: p.id,
          project_slug: p.slug
        }
  end

  # projects, envs and push targets must exist in the org, and an env in the share's projects
  defp in_org(cs, org_id) do
    projects = Tenancy.list_projects(org_id)
    chosen = C.get_field(cs, :projects)
    ids = Enum.map(projects, & &1.id)
    bad = if is_list(chosen), do: chosen -- ids, else: []
    in_scope = if is_list(chosen), do: Enum.filter(ids, &(&1 in chosen)), else: ids
    env_ids = for id <- in_scope, e <- Tenancy.list_environments(id), do: e.id
    envs = C.get_field(cs, :envs)
    bad_envs = if is_list(envs), do: envs -- env_ids, else: []
    reach = if is_list(envs), do: envs, else: env_ids

    push =
      for {k, %{"env_id" => e}} <- C.get_field(cs, :push) || %{}, e not in reach, do: "#{k}: #{e}"

    cs
    |> listed(:projects, chosen)
    |> listed(:envs, envs)
    |> unknown(:projects, bad, "not projects of this org")
    |> unknown(:envs, bad_envs, "not environments of the share's projects")
    |> unknown(:push, push, "environments outside the share")
  end

  defp listed(cs, field, []),
    do: C.add_error(cs, field, "must name at least one, or be \"*\"")

  defp listed(cs, _field, _value), do: cs

  defp unknown(cs, _field, [], _msg), do: cs

  defp unknown(cs, field, bad, msg),
    do: C.add_error(cs, field, "#{msg}: #{Enum.map_join(bad, ", ", &text/1)}")

  defp text(v) when is_binary(v), do: v
  defp text(v), do: inspect(v)

  # --- the peer -----------------------------------------------------------------------------------------------------

  @doc """
  Pins `instance_id` as the share's peer on the first handshake and records what the peer said about itself
  (`info`). `peer_identity_changed` for another instance than the pinned one.
  """
  @spec handshake(String.t(), String.t(), map()) :: {:ok, Share.t()} | {:error, Error.t()}
  def handshake(share_id, instance_id, info) do
    now = DateTime.utc_now()

    {pinned, _} =
      Repo.update_all(
        from(s in Share,
          where: s.id == ^share_id and is_nil(s.peer_instance_id) and is_nil(s.revoked_at)
        ),
        set: [peer_instance_id: instance_id, peer_pinned_at: now]
      )

    case Repo.get(Share, share_id) do
      %Share{revoked_at: nil, peer_instance_id: ^instance_id} = share ->
        info = Map.put(info, "last_hello_at", DateTime.to_iso8601(now))
        known = share.peer["name"]
        {:ok, share} = share |> C.change(peer: info) |> Repo.update()
        # the pin and the peer's name are on the cached key
        if pinned == 1 or info["name"] != known, do: Keys.share_changed(share_id)
        claim(share_id)
        {:ok, share}

      %Share{revoked_at: nil} ->
        {:error, identity_changed()}

      _ ->
        {:error, Error.new(:unauthenticated, "invalid, expired or revoked credentials")}
    end
  end

  @doc false
  def identity_changed,
    do:
      Error.new(
        :peer_identity_changed,
        "this share is pinned to another Ket instance; an admin of the sharing instance can pin it again with ket_shares.update {reset_peer: true}"
      )

  # the requester has its key: the sealed copy goes
  defp claim(share_id) do
    Repo.update_all(
      from(r in Request, where: r.share_id == ^share_id and r.status == :approved),
      set: [status: :claimed, sealed: nil, updated_at: DateTime.utc_now()]
    )
  end
end
