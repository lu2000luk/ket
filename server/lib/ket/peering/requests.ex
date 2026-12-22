defmodule Ket.Peering.Requests do
  @moduledoc """
  Pairing by code, remote side (21 §8.3). `create/2` is public: it answers only while the instance takes requests
  (`Ket.Peering.Instance.requests/0`), at most `KET_PEERING_REQUESTS_PER_HOUR` per address (IPv6 per /64) and
  `KET_PEERING_MAX_PENDING` pending. `approve/4` creates the share and seals its key to the requester; `status/2`
  hands the sealed key to who holds the poll secret until the peer's first handshake or the expiry.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Peering.{Instance, Request, Scope, Seal, Share, Shares}
  alias Ket.Repo.Page

  @doc """
  Stores a request: `attrs` = `instance_id`, `name`, `url`, `version`, `public_key` (base64), `requested`.
  `{:ok, request, %{code, poll_secret}}`.
  """
  @spec create(map(), String.t() | nil) :: {:ok, Request.t(), map()} | {:error, Error.t()}
  def create(attrs, ip) do
    ip = ip && address(ip)

    with :ok <- open(),
         {:ok, key} <- public_key(attrs[:public_key]),
         {:ok, url} <- url(attrs[:url]),
         {:ok, requested} <- requested(attrs[:requested]),
         do: insert(attrs, key, url, requested, ip)
  end

  defp insert(attrs, key, url, requested, ip) do
    now = DateTime.utc_now()
    id = Ket.ID.generate("kpr")
    nonce = :crypto.strong_rand_bytes(16)
    secret = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    code = Seal.code(id, key, attrs[:instance_id], nonce)

    Repo.transact_write(fn ->
      with :ok <- limits(ip, now) do
        Repo.insert(%Request{
          id: id,
          requester_instance_id: attrs[:instance_id],
          requester_name: attrs[:name],
          requester_url: url,
          requester_version: attrs[:version],
          requester_ip: ip,
          public_key: key,
          nonce: nonce,
          code_hash: Seal.digest(code),
          poll_secret_hash: Seal.digest(secret),
          requested: requested,
          expires_at: DateTime.add(now, Instance.setting(:peering_request_ttl_s), :second)
        })
      end
    end)
    |> case do
      {:ok, r} -> {:ok, r, %{code: code, poll_secret: secret}}
      error -> error
    end
  end

  defp open do
    case Instance.requests() do
      {:off, _} ->
        {:error,
         Error.new(
           :forbidden,
           "this Ket instance does not take pairing requests; its instance admin opens it with peering_settings.update {requests: \"window\"}",
           %{reason: "requests_off"}
         )}

      _ ->
        :ok
    end
  end

  defp public_key(text) do
    case is_binary(text) && Base.decode64(text) do
      {:ok, <<_::binary-32>> = key} -> {:ok, key}
      _ -> invalid("public_key must be a base64 X25519 key (32 bytes)")
    end
  end

  # shown to an admin and never fetched
  defp url(text) do
    case Ket.Egress.parse(text) do
      {:ok, %URI{userinfo: nil} = uri} when byte_size(text) <= 500 ->
        {:ok, URI.to_string(%{uri | query: nil, fragment: nil})}

      _ ->
        invalid("url must be the requesting instance's http(s) address")
    end
  end

  defp requested(req) do
    with {:error, errors} <- Scope.cast(req), do: invalid(Enum.join(errors, "; "))
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  defp limits(ip, now) do
    since = DateTime.add(now, -3600, :second)
    per_hour = Instance.setting(:peering_requests_per_hour)

    recent =
      if ip,
        do: count(from(r in Request, where: r.requester_ip == ^ip and r.inserted_at > ^since)),
        else: 0

    pending = count(from(r in Request, where: r.status == :pending and r.expires_at > ^now))

    cond do
      recent >= per_hour ->
        {:error,
         Error.new(:rate_limited, "at most #{per_hour} pairing requests per hour", %{
           retry_after: 3600
         })}

      pending >= Instance.setting(:peering_max_pending) ->
        {:error,
         Error.new(
           :rate_limited,
           "too many pairing requests wait for an answer on that instance",
           %{retry_after: 3600}
         )}

      true ->
        :ok
    end
  end

  defp count(q), do: Repo.aggregate(q, :count)

  # one subscriber's IPv6 prefix counts as one address
  defp address(ip) do
    case :inet.parse_address(to_charlist(ip)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, _, _}} ->
        ip

      {:ok, {a, b, c, d, _, _, _, _}} ->
        "#{:inet.ntoa({a, b, c, d, 0, 0, 0, 0})}/64"

      _ ->
        ip
    end
  end

  @doc "The request `id` for who holds its `secret`; anything else is `not_found`."
  @spec status(String.t(), term()) :: {:ok, Request.t()} | {:error, Error.t()}
  def status(id, secret) do
    with true <- is_binary(secret),
         {:ok, r} <- fetch(id),
         true <- :crypto.hash_equals(r.poll_secret_hash, Seal.digest(secret)) do
      {:ok, r}
    else
      _ -> not_found()
    end
  end

  defp not_found, do: {:error, Error.new(:not_found, "pairing request not found")}

  # a request past its expiry reads as expired before the sweep marks it
  defp fetch(id) do
    with {:ok, id} <- Ecto.Type.cast(Request.__schema__(:type, :id), id),
         %Request{} = r <- Repo.get(Request, id) do
      {:ok, current(r)}
    else
      _ -> not_found()
    end
  end

  defp current(%Request{status: s} = r) when s in [:pending, :approved] do
    if DateTime.after?(r.expires_at, DateTime.utc_now()),
      do: r,
      else: %{r | status: :expired, sealed: nil}
  end

  defp current(r), do: r

  @doc "The requests `org_id` may see: every pending one and those it decided. `status`, `code`, `limit`, `after`."
  def list(org_id, opts) do
    now = DateTime.utc_now()

    q =
      from(r in Request,
        where: r.org_id == ^org_id or (r.status == :pending and r.expires_at > ^now)
      )

    q = if s = opts[:status], do: from(r in q, where: r.status == ^s), else: q

    q =
      if code = opts[:code],
        do: from(r in q, where: r.code_hash == ^Seal.digest(Seal.normalize_code(code))),
        else: q

    with {:ok, {rows, next}} <-
           Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after]),
         do: {:ok, {Enum.map(rows, &current/1), next}}
  end

  @doc "One request as `list/2` sees it."
  @spec get(String.t(), String.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def get(org_id, id) do
    case fetch(id) do
      # nobody decided it: pending, or expired since
      {:ok, %{org_id: owner} = r} when owner in [nil, org_id] -> {:ok, r}
      _ -> not_found()
    end
  end

  @doc "The code both admins compare."
  @spec code(Request.t()) :: String.t()
  def code(r), do: Seal.code(r.id, r.public_key, r.requester_instance_id, r.nonce)

  @doc "What the seal is bound to: the request and the instance that made it."
  @spec context(String.t(), String.t()) :: String.t()
  def context(id, instance_id), do: "#{id}|#{instance_id}"

  @doc """
  Approves a pending request with the share fields `attrs` (`Ket.Peering.Scope.narrow/3`): creates the share and
  its key and seals the key to the requester. The peer has `KET_PEERING_REQUEST_TTL_S` more seconds to take it.
  """
  @spec approve(Request.t(), String.t(), map(), String.t() | nil) ::
          {:ok, Request.t(), Share.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def approve(r, org_id, attrs, by) do
    now = DateTime.utc_now()
    attrs = Map.put_new_lazy(attrs, :name, fn -> free_name(org_id, r.requester_name) end)

    Repo.transact_write(fn ->
      with {:ok, r} <- decide(r, org_id, :approved, by, now, []),
           {:ok, share, token} <- Shares.create(org_id, attrs, by),
           {:ok, sealed} <- seal(r, token),
           {:ok, r} <-
             r
             |> Ecto.Changeset.change(
               share_id: share.id,
               sealed: sealed,
               expires_at: DateTime.add(now, Instance.setting(:peering_request_ttl_s), :second)
             )
             |> Repo.update(),
           do: {:ok, {r, share}}
    end)
    |> case do
      {:ok, {r, share}} -> {:ok, r, share}
      error -> error
    end
  end

  defp seal(r, token) do
    case Seal.seal(token, r.public_key, context(r.id, r.requester_instance_id)) do
      {:ok, sealed} -> {:ok, sealed}
      {:error, _} -> invalid("the request's public key is unusable; reject it")
    end
  end

  # two instances may ask with one name
  defp free_name(org_id, name) do
    taken =
      from(s in Share, where: s.org_id == ^org_id and is_nil(s.revoked_at), select: s.name)
      |> Repo.all()
      |> MapSet.new()

    [name]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{name} #{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  @doc "Rejects a pending request; `reason` is shown to the requester."
  @spec reject(Request.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, Request.t()} | {:error, Error.t()}
  def reject(r, org_id, reason, by),
    do: decide(r, org_id, :rejected, by, DateTime.utc_now(), reason: reason)

  # the condition in the update: two admins deciding at once cannot both win
  defp decide(r, org_id, status, by, now, set) do
    set =
      [status: status, org_id: org_id, decided_at: now, decided_by: by, updated_at: now] ++ set

    {n, _} =
      Repo.update_all(
        from(x in Request, where: x.id == ^r.id and x.status == :pending and x.expires_at > ^now),
        set: set
      )

    if n == 1,
      do: {:ok, Repo.get(Request, r.id)},
      else: {:error, Error.new(:conflict, "the pairing request was already decided or expired")}
  end

  @doc """
  The hourly sweep: requests past their expiry become `expired`, an approved one nobody claimed also loses its
  sealed key and its share, and rows older than `keep_days` go.
  """
  @spec sweep(pos_integer()) :: :ok
  def sweep(keep_days) do
    now = DateTime.utc_now()

    unclaimed =
      Repo.all(from(r in Request, where: r.status == :approved and r.expires_at <= ^now))

    for %{share_id: id, org_id: org} when is_binary(id) <- unclaimed,
        {:ok, %{revoked_at: nil, peer_instance_id: nil} = share} <- [Shares.get(org, id)],
        do: Shares.revoke(share, "system")

    Repo.update_all(
      from(r in Request, where: r.status in [:pending, :approved] and r.expires_at <= ^now),
      set: [status: :expired, sealed: nil, updated_at: now]
    )

    old = DateTime.add(now, -keep_days * 86_400, :second)

    Repo.delete_all(
      from(r in Request, where: r.status not in [:pending, :approved] and r.updated_at < ^old)
    )

    :ok
  end
end
