defmodule Ket.Cloudflare.Remote do
  @moduledoc """
  Destinations Ket writes at Cloudflare with an install's token (28 §8.4, §6.3): `create/3`, `adopt/3`, `rotate/5` and
  `delete/3` through `/accounts/{id}/workers/observability/destinations`, and `refresh/1`, which reads Cloudflare's
  side of their health. `rotate/5` and `delete/3` take a Tail Worker Ket uploaded too (`Ket.Cloudflare.TailWorker`).

  Cloudflare tests the endpoint and the key before it saves a destination, so Ket's row and key are committed first and
  taken back when Cloudflare refuses. When a call ends without an answer, Ket reads the destination back to find out
  what happened. The API returns the headers, and with them the key: they are compared, never kept or logged.

  https://developers.cloudflare.com/api/resources/workers/subresources/observability/subresources/destinations/
  """
  alias Ket.Cloudflare.{Api, Destination, Destinations, State, TailWorker, WorkerExports}
  alias Ket.{Error, Keys, Repo}
  alias Ket.Integrations.Integration

  @default_grace_s 86_400

  @doc "How long the old key of a rotation works at most, unless the caller says otherwise."
  def default_grace_s, do: @default_grace_s

  # --- writing ------------------------------------------------------------------------------------------------------

  @doc """
  Makes one destination per signal in Ket and at Cloudflare; `attrs` as `Destinations.create/2` and `account_id`. All
  or none: when Cloudflare refuses one, those made before it are deleted again.
  `{:ok, [{destination, cloudflare request id}]}`.
  """
  @spec create(map(), Integration.t(), map()) ::
          {:ok, [{Destination.t(), String.t() | nil}]} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(target, install, attrs) do
    with {:ok, api} <- Api.open(install),
         {:ok, account} <- Api.account(api, attrs[:account_id]) do
      place = %{mode: :api, integration_id: install.id, account_id: account}
      Api.locked(api, fn -> make(api, target, Map.merge(attrs, place)) end)
    end
  end

  defp make(api, target, attrs) do
    with {:ok, remote, _} <- list(api, attrs.account_id),
         names = Enum.map(remote, & &1["name"]),
         :ok <- free(attrs, names),
         {:ok, made} <- Destinations.create(target, Map.put(attrs, :taken, names)),
         do: push(api, target, made, [])
  end

  defp free(%{name: base} = attrs, names) when is_binary(base) do
    wanted = Enum.map(attrs[:signals] || Destinations.signals(), &"#{base}-#{&1}")

    case Enum.filter(wanted, &(&1 in names)) do
      [] ->
        :ok

      [name | _] ->
        {:error,
         Error.new(
           :conflict,
           "The Cloudflare account already has a destination #{name}. Take it over with " <>
             "cloudflare_destinations.adopt, or use another name.",
           %{reason: "exists_at_cloudflare", name: name}
         )}
    end
  end

  defp free(_attrs, _names), do: :ok

  defp push(_api, _target, [], done), do: {:ok, Enum.reverse(done)}

  defp push(api, target, [{d, token} | rest], done) do
    body = %{
      name: d.name,
      enabled: true,
      configuration:
        Map.put(configuration(d, token), :logpushDataset, "opentelemetry-#{d.signal}")
    }

    case Api.request(api, "POST", path(d.account_id), :destinations_write, json: body) do
      {:ok, r, meta} ->
        push(api, target, rest, [
          {seen(d, r, %{cloudflare_ref: r["slug"] || d.name}), meta.request_id} | done
        ])

      {:error, e} ->
        stays = undo(api, target, d, e, Enum.map(done, &elem(&1, 0)))
        Enum.each(rest, fn {d, _} -> Destinations.delete(d, target) end)
        {:error, explain(e, stays)}
    end
  end

  defp configuration(d, token),
    do: %{
      type: "logpush",
      url: Destinations.endpoint(d.signal),
      headers: %{"Authorization" => "Bearer " <> token}
    }

  # what could not be taken back, by name
  defp undo(api, target, failed, error, made) do
    made_too? = Api.unsure?(error) and not match?({:ok, nil}, find(api, failed, failed.name))
    if not made_too?, do: Destinations.delete(failed, target)

    # the ref stays on a row that cannot be deleted now, so that a later delete reaches it
    failed = if made_too?, do: [save(failed, %{cloudflare_ref: failed.name})], else: []
    for d <- failed ++ made, not match?({:ok, _}, erase(api, d, target)), do: d.name
  end

  defp explain(e, stays) do
    message =
      [
        e.message,
        Destinations.public_note(),
        stays != [] &&
          "Ket could not delete #{Enum.join(stays, ", ")} at Cloudflare again: delete it with " <>
            "cloudflare_destinations.delete or at Cloudflare."
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")

    %{e | message: message}
  end

  @doc """
  Takes over the destination `attrs.name` that is at Cloudflare already: Ket's row of that name in the env, or a new
  one, gets a new key, and Cloudflare its URL and header. Only one that points at this Ket, or that has a row in the
  env, can be adopted: anything else would lose its receiver. `attrs`: `name`, `account_id`, `created_by` and the
  settings of `Destinations.create/2`. `{:ok, destination, cloudflare request id}`.
  """
  @spec adopt(map(), Integration.t(), map()) ::
          {:ok, Destination.t(), String.t() | nil} | {:error, Error.t() | Ecto.Changeset.t()}
  def adopt(target, install, attrs) do
    with {:ok, api} <- Api.open(install),
         {:ok, account} <- Api.account(api, attrs[:account_id]) do
      Api.locked(api, fn -> take(api, account, target, attrs) end)
    end
  end

  defp take(api, account, target, attrs) do
    with {:ok, remote, _} <- list(api, account),
         {:ok, r} <- named(remote, attrs.name, account),
         {:ok, signal} <- signal(r),
         {:ok, row} <- adoptable(target, r, signal, account) do
      link = %{
        mode: :api,
        integration_id: api.install_id,
        account_id: account,
        cloudflare_ref: r["slug"] || r["name"]
      }

      take_over(api, target, row, signal, Map.merge(attrs, link), link)
    end
  end

  defp named(remote, name, account) do
    case Enum.find(remote, &(&1["name"] == name or &1["slug"] == name)) do
      nil ->
        {:error,
         Error.new(
           :not_found,
           "There is no destination #{name} in the Cloudflare account #{account}. Create it with " <>
             "cloudflare_destinations.create."
         )}

      r ->
        {:ok, r}
    end
  end

  defp signal(r) do
    case (r["configuration"] || %{})["logpushDataset"] do
      "opentelemetry-traces" ->
        {:ok, :traces}

      "opentelemetry-logs" ->
        {:ok, :logs}

      other ->
        Api.invalid(
          "unsupported_signal",
          "#{r["name"]} carries #{other}: Ket takes traces and logs."
        )
    end
  end

  # Ket's row for it, or nil when there is none
  defp adoptable(target, r, signal, account) do
    same = for d <- Destinations.of_org(target.org_id), d.name == r["name"], do: d
    here = Enum.find(same, &(&1.env_id == target.env_id))
    held = Enum.find(same, &(managed?(&1) and (&1.account_id == account or &1 == here)))

    cond do
      held ->
        conflict(
          "already_managed",
          "Ket already manages a destination #{r["name"]}: #{held.id} in #{held.env_id}, account #{held.account_id}."
        )

      here ->
        pasted(here, signal)

      true ->
        unknown(r, same)
    end
  end

  defp pasted(%{signal: signal} = d, signal), do: {:ok, d}

  defp pasted(d, signal),
    do:
      conflict(
        "other_signal",
        "#{d.id} has this name here but carries #{d.signal}, not #{signal}."
      )

  defp unknown(r, [other | _]),
    do:
      conflict(
        "other_environment",
        "#{r["name"]} belongs to environment #{other.env_id} (#{other.id}): adopt it there."
      )

  defp unknown(r, []) do
    if ours?(r),
      do: {:ok, nil},
      else:
        conflict(
          "elsewhere",
          "#{r["name"]} sends to #{host(url(r)) || "another service"}, not to this Ket, and would stop doing so. " <>
            "Create a destination of its own with cloudflare_destinations.create."
        )
  end

  # a row whose install was removed can be taken over again
  defp managed?(d), do: install(d) != nil

  defp conflict(reason, message),
    do: {:error, Error.new(:conflict, message, %{reason: reason})}

  defp take_over(api, target, nil, signal, attrs, link) do
    with {:ok, {d, token}} <- Destinations.create_named(target, signal, attrs.name, attrs),
         {:sent, _d, {:ok, r, req}} <- {:sent, d, patch(api, link.cloudflare_ref, d, token)} do
      {:ok, seen(d, r, link), req}
    else
      {:sent, d, {:error, e}} ->
        # without an answer Cloudflare may use the new key: the row stays, and adopting again goes on with it
        if not Api.unsure?(e), do: Destinations.delete(d, target)
        {:error, e}

      error ->
        error
    end
  end

  defp take_over(api, target, d, _signal, attrs, link),
    do: swap(api, Map.merge(d, link), d, target, @default_grace_s, attrs[:created_by], link)

  @doc """
  A new key for `d`, written into its header at Cloudflare; the old one works until data arrived with the new one, at
  most `grace_s`. Sets the URL and turns the destination on again too. When Cloudflare refuses, nothing changes.
  """
  @spec rotate(Destination.t(), Integration.t(), map(), non_neg_integer(), String.t() | nil) ::
          {:ok, Destination.t(), String.t() | nil} | {:error, Error.t()}
  def rotate(%Destination{} = d, install, target, grace_s, created_by) do
    with {:ok, api} <- Api.open(install),
         do: Api.locked(api, fn -> renew(api, d, target, grace_s, created_by) end)
  end

  # read under the lock: another rotation may have changed the key since the caller read `d`
  defp renew(api, d, target, grace_s, by) do
    with {:ok, d} <- Destinations.get(d.env_id, d.id),
         do: swap(api, d, d, target, grace_s, by, %{})
  end

  # `at` is `d` with its place at Cloudflare; `link` what the row takes over from it
  defp swap(api, at, d, target, grace_s, by, link) do
    with {:ok, token, key} <- Destinations.next_key(d, target, by),
         {:sent, _key, {:ok, r, req}} <- {:sent, key, patch(api, at.cloudflare_ref, at, token)} do
      old = Keys.get(target.org_id, d.key_id)
      keys = %{key_id: key.id, previous_key_id: retire(old, grace_s)}
      {:ok, seen(d, r, Map.merge(link, keys)), req}
    else
      {:sent, key, {:error, e}} ->
        # with no answer at all the new key may be in place there: it stays valid, as does the old one
        if not Api.unsure?(e), do: Keys.revoke(key.id)
        {:error, if(Api.gone?(e), do: gone(d), else: e)}

      error ->
        error
    end
  end

  # the old key, when it is still in use for a while
  defp retire(old, grace_s) do
    cond do
      not Destinations.live?(old) ->
        nil

      grace_s == 0 ->
        Keys.revoke(old.id)
        nil

      true ->
        until = DateTime.add(DateTime.utc_now(), grace_s, :second)
        until = if old.expires_at, do: Enum.min([old.expires_at, until], DateTime), else: until
        {:ok, _} = Keys.update(old, %{expires_at: until})
        old.id
    end
  end

  defp gone(d),
    do:
      Error.new(
        :not_found,
        "#{d.name} does not exist at Cloudflare any more. Delete it here and create it again.",
        %{reason: "gone_at_cloudflare"}
      )

  # a Tail Worker holds its key as a secret, which only an upload replaces
  defp patch(api, _slug, %{mode: :tail} = d, token), do: TailWorker.upload(api, d, token)

  defp patch(api, slug, d, token) do
    body = %{
      enabled: true,
      configuration: Map.put(configuration(d, token), :replaceHeaders, true)
    }

    case Api.request(api, "PATCH", path(d.account_id, slug), :destinations_write, json: body) do
      {:ok, r, meta} -> {:ok, r, meta.request_id}
      {:error, e} -> patched(api, d, token, slug, e)
    end
  end

  # no answer: whether the new key is there says if it was done
  defp patched(api, d, token, slug, e) do
    with true <- Api.unsure?(e),
         {:ok, r} <- find(api, d, slug) do
      if r &&
           Map.values((r["configuration"] || %{})["headers"] || %{})
           |> Enum.member?("Bearer " <> token),
         do: {:ok, r, nil},
         else: {:error, %{e | details: %{reason: "not_changed"}}}
    else
      _ -> {:error, e}
    end
  end

  @doc """
  Deletes `d` at Cloudflare and in Ket: first the workers Ket turned on stop naming it, then the destination goes, then
  the row and its keys. When a step fails the rest stays, and a second try goes on from there.
  `{:ok, [cloudflare request id]}`.
  """
  @spec delete(Destination.t(), Integration.t(), map()) :: {:ok, [String.t()]} | {:error, term()}
  def delete(%Destination{} = d, install, target) do
    with {:ok, api} <- Api.open(install), do: Api.locked(api, fn -> erase(api, d, target) end)
  end

  defp erase(api, %{mode: :tail} = d, target) do
    with {:ok, reqs} <- TailWorker.remove(api, d),
         :ok <- Destinations.delete(d, target),
         do: {:ok, reqs}
  end

  defp erase(api, d, target) do
    with {:ok, reqs} <- WorkerExports.drop(api, d),
         {:ok, req} <- erase_remote(api, d),
         :ok <- Destinations.delete(d, target),
         do: {:ok, Enum.filter(reqs ++ [req], & &1)}
  end

  defp erase_remote(api, d) do
    case Api.request(api, "DELETE", path(d.account_id, d.cloudflare_ref), :destinations_write) do
      {:ok, _, meta} -> {:ok, meta.request_id}
      {:error, e} -> if Api.gone?(e), do: {:ok, nil}, else: {:error, e}
    end
  end

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc "The live install that manages `d` at Cloudflare, or nil (pasted, or the connection was removed)."
  @spec install(Destination.t()) :: Integration.t() | nil
  def install(%Destination{mode: mode, integration_id: id, cloudflare_ref: ref})
      when mode in [:api, :tail] and is_binary(id) and is_binary(ref) do
    case Repo.get(Integration, id) do
      %Integration{deleted_at: nil} = i -> i
      _ -> nil
    end
  end

  def install(_d), do: nil

  @doc """
  Destinations in the install's accounts that send to this Ket but are not managed by it (a pasted one, or one of
  another connection): what `adopt/3` can take over. `{:ok, rows, truncated?}`.
  """
  @spec unmanaged(Integration.t()) :: {:ok, [map()], boolean()} | {:error, Error.t()}
  def unmanaged(install) do
    with {:ok, api} <- Api.open(install) do
      known = MapSet.new(Destinations.of_install(install.id), &{&1.account_id, &1.cloudflare_ref})

      Enum.reduce_while(api.accounts, {:ok, [], false}, &unmanaged(api, known, &1, &2))
    end
  end

  defp unmanaged(api, known, account, {:ok, acc, cut?}) do
    case list(api, account) do
      {:ok, rows, more?} ->
        {:cont, {:ok, acc ++ candidates(rows, account, known), cut? or more?}}

      error ->
        {:halt, error}
    end
  end

  defp candidates(rows, account, known) do
    for r <- rows, ours?(r), {account, r["slug"]} not in known do
      %{
        account_id: account,
        name: r["name"],
        signal: signal_name(signal(r)),
        enabled: r["enabled"] == true,
        workers: r["scripts"] || []
      }
    end
  end

  defp signal_name({:ok, signal}), do: to_string(signal)
  defp signal_name(_), do: nil

  @doc "Reads Cloudflare's side of every destination of an install: what is wrong with them, in words."
  @spec refresh(Api.t()) :: [String.t()]
  def refresh(api) do
    api.install_id
    |> Destinations.of_install()
    |> Enum.filter(&(&1.mode == :api and &1.account_id != nil))
    |> Enum.group_by(& &1.account_id)
    |> Enum.flat_map(fn {account, rows} ->
      case list(api, account) do
        {:ok, remote, cut?} -> Enum.flat_map(rows, &checked(&1, remote, cut?))
        # an outage at Cloudflare says nothing new about the destinations: what was wrong still is
        {:error, _} -> Enum.flat_map(rows, &known/1)
      end
    end)
  end

  defp checked(d, remote, cut?) do
    d =
      case Enum.find(remote, &(&1["slug"] == d.cloudflare_ref or &1["name"] == d.name)) do
        nil when cut? ->
          d

        nil ->
          save(d, %{
            cloudflare_problem:
              "It does not exist at Cloudflare any more. Delete it here and create it again.",
            cloudflare_workers: [],
            cloudflare_checked_at: DateTime.utc_now()
          })

        r ->
          seen(d, r)
      end

    known(d)
  end

  defp known(%{cloudflare_problem: nil}), do: []
  defp known(d), do: ["#{d.name}: #{d.cloudflare_problem}"]

  # what Cloudflare says of `d`, on its row
  defp seen(d, r, extra \\ %{})

  defp seen(%{mode: :tail} = d, _r, extra),
    do:
      save(
        d,
        Map.merge(%{cloudflare_problem: nil, cloudflare_checked_at: DateTime.utc_now()}, extra)
      )

  defp seen(d, r, extra) do
    config = r["configuration"] || %{}
    job = config["jobStatus"] || %{}

    save(
      d,
      Map.merge(
        %{
          cloudflare_last_complete: time(job["last_complete"]),
          cloudflare_last_error: time(job["last_error"]),
          cloudflare_error: text(job["error_message"]),
          cloudflare_problem: problem(d, r),
          cloudflare_workers: if(is_list(r["scripts"]), do: r["scripts"], else: []),
          cloudflare_checked_at: DateTime.utc_now()
        },
        extra
      )
    )
  end

  defp save(d, changes) do
    case Repo.update(Ecto.Changeset.change(d, changes), stale_error_field: :id) do
      {:ok, new} ->
        if new.key_id != d.key_id or new.account_id != d.account_id, do: State.changed(d.id)
        new

      # deleted meanwhile
      {:error, _} ->
        struct(d, changes)
    end
  end

  defp problem(d, r) do
    cond do
      r["enabled"] == false ->
        "It is turned off at Cloudflare. cloudflare_destinations.rotate_key turns it on again."

      url(r) != nil and url(r) != Destinations.endpoint(d.signal) ->
        "It sends to #{mask_url(url(r))} instead of #{Destinations.endpoint(d.signal)}. " <>
          "cloudflare_destinations.rotate_key corrects it."

      true ->
        nil
    end
  end

  # another receiver's URL can carry a key in its query
  defp mask_url(url) do
    uri = URI.parse(url)
    URI.to_string(%{uri | query: nil, userinfo: nil})
  end

  defp url(r), do: (r["configuration"] || %{})["url"]
  defp host(url), do: URI.parse(url || "").host
  defp ours?(r), do: host(url(r)) != nil and host(url(r)) == host(Destinations.public_url())

  defp time(value) do
    with true <- is_binary(value), {:ok, at, _} <- DateTime.from_iso8601(value) do
      {us, _} = at.microsecond
      %{at | microsecond: {us, 6}}
    else
      _ -> nil
    end
  end

  defp text(t) when is_binary(t) and t != "", do: t |> Api.mask() |> String.slice(0, 500)
  defp text(_), do: nil

  defp list(api, account),
    do: Api.list(api, path(account), :destinations_read, per_page_param: :perPage)

  defp find(api, d, ref) do
    with {:ok, rows, _} <- list(api, d.account_id),
         do: {:ok, Enum.find(rows, &(&1["slug"] == ref or &1["name"] == ref))}
  end

  defp path(account), do: ["accounts", account, "workers", "observability", "destinations"]
  defp path(account, slug), do: path(account) ++ [slug]
end
