defmodule Ket.Cloudflare.LogpushJobs do
  @moduledoc """
  The Logpush jobs that deliver to an environment (28 §10.4, §12): each has its own `ket_sk_` key bound to it, which
  Cloudflare sends as a header it reads from the job's `destination_conf`.

  - **By hand**: `create/2` makes the row and the key; the admin enters `destination_conf` and `body/2` at Cloudflare.
  - **Through the API**: `create_remote/3`, `adopt/3`, `update_remote/3`, `rotate_remote/5` and `delete_remote/2` also
    write to Cloudflare with an install's token. Cloudflare tests a destination with an upload before it accepts it, so
    the row and key are committed before the call and taken back when it fails: call these outside a transaction. One
    write at a time per install. A new key is told to Cloudflare first and only then does the old one get its end.

  A job is Ket's when the host of its `destination_conf` is `KET_PUBLIC_URL`'s (`unmanaged/1`, `adopt/3`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{BoundKey, Client, Delivery, Destinations, LogpushJob, State, TokenCheck}
  alias Ket.Cloudflare.Logpush.{Datasets, Mapper}
  alias Ket.{Error, Integrations, Keys, Repo, Tenancy}
  alias Ket.Repo.Page

  @binding "cloudflare_logpush"
  @ownership_s 600
  @min_upload 5_000_000
  # Cloudflare's default of max_upload_records
  @default_records 100_000
  @max_zones 50

  # static files are most requests of a zone: their cache hits without an error stay at Cloudflare (28 §11.2)
  @default_filter Jason.encode!(%{
                    where: %{
                      or: [
                        %{
                          key: "CacheCacheStatus",
                          operator: "!in",
                          value: ["hit", "stale", "revalidated"]
                        },
                        %{key: "EdgeResponseStatus", operator: "geq", value: 400}
                      ]
                    }
                  })

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc "The jobs of `env_id`, oldest first, paged; `dataset` and `integration_id` filter."
  @spec list(String.t(), keyword()) ::
          {:ok, {[LogpushJob.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts \\ []) do
    q = from(j in LogpushJob, where: j.env_id == ^env_id)
    q = if d = opts[:dataset], do: from(j in q, where: j.dataset == ^d), else: q
    q = if i = opts[:integration_id], do: from(j in q, where: j.integration_id == ^i), else: q
    Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The jobs of install `integration_id` in every env, oldest first, at most 200."
  @spec of_install(String.t()) :: [LogpushJob.t()]
  def of_install(integration_id),
    do:
      Repo.all(
        from(j in LogpushJob,
          where: j.integration_id == ^integration_id,
          limit: 200,
          order_by: [asc: j.inserted_at, asc: j.id]
        )
      )

  @spec get(String.t(), String.t()) :: {:ok, LogpushJob.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, id} <- Ecto.Type.cast(LogpushJob.__schema__(:type, :id), id),
         %LogpushJob{} = j <- Repo.get_by(LogpushJob, id: id, env_id: env_id) do
      {:ok, j}
    else
      _ ->
        {:error,
         Error.new(
           :not_found,
           "There is no Logpush job #{inspect(String.slice(id, 0, 64))} in this environment. " <>
             "cloudflare_logpush.list shows its jobs."
         )}
    end
  end

  @doc "Job `id` for a delivery (`State.fetch/3`)."
  @spec fetch(String.t()) :: {:ok, LogpushJob.t() | nil} | {:error, Error.t()}
  def fetch(id), do: State.fetch(id, "Logpush job", fn -> Repo.get(LogpushJob, id) end)

  @doc "Marks the first request that reached Ket, the test upload included."
  defdelegate verified(job), to: State

  @doc "Keeps the ownership token Cloudflare wrote to the destination, for 10 minutes."
  @spec ownership(LogpushJob.t(), String.t()) :: :ok
  def ownership(job, token) do
    Repo.update_all(from(j in LogpushJob, where: j.id == ^job.id),
      set: [ownership_challenge: token, ownership_at: DateTime.utc_now()]
    )

    :ok
  end

  # --- jobs made by hand --------------------------------------------------------------------------------------------

  @doc """
  Creates a job row and its key in `target`'s env. `attrs`: `dataset`, `scope`, `scope_id`, `scope_name`, `name`,
  `fields`, `filter` (a JSON string; absent = the default of `http_requests`), `sample_rate`, `edge_mode`, `annotate`,
  `enabled`, `created_by`, and `mode`, `integration_id` and `cloudflare_job_id` of an API job. `{:ok, job, token}`.
  """
  @spec create(map(), map()) ::
          {:ok, LogpushJob.t(), String.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(target, attrs) do
    Repo.transact_write(fn ->
      with {:ok, dataset} <- dataset(attrs.dataset),
           {:ok, scope} <- scope(dataset, attrs[:scope]),
           :ok <- room(target.env_id),
           job = %LogpushJob{
             id: Ket.ID.generate("cfj"),
             env_id: target.env_id,
             dataset: dataset.name,
             scope: scope,
             scope_id: attrs[:scope_id],
             scope_name: attrs[:scope_name],
             mode: attrs[:mode] || :paste,
             integration_id: attrs[:integration_id],
             cloudflare_job_id: attrs[:cloudflare_job_id],
             created_by: attrs[:created_by]
           },
           %{valid?: true} = cs <- LogpushJob.changeset(job, defaults(target, dataset, attrs)),
           {:ok, token, key} <-
             BoundKey.issue(
               @binding,
               job.id,
               Ecto.Changeset.get_field(cs, :name),
               target,
               job.created_by
             ),
           {:ok, job} <- Repo.insert(Ecto.Changeset.change(cs, key_id: key.id)) do
        {:ok, {job, token}}
      else
        %Ecto.Changeset{} = cs -> {:error, %{cs | action: :insert}}
        {:error, _} = e -> e
      end
    end)
    |> case do
      {:ok, {job, token}} -> {:ok, job, token}
      error -> error
    end
  end

  defp defaults(target, dataset, attrs) do
    set =
      attrs
      |> Map.take([
        :name,
        :fields,
        :filter,
        :sample_rate,
        :edge_mode,
        :annotate,
        :enabled,
        :silence_after_s
      ])
      |> Map.reject(fn {k, v} -> is_nil(v) and k != :filter end)

    Map.merge(
      %{
        name: default_name(target, dataset.name),
        fields: Mapper.job_fields(dataset.name),
        filter: default_filter(dataset.name),
        annotate: Mapper.default_groups()
      },
      set
    )
  end

  defp default_name(target, dataset),
    do: Destinations.slug("ket-#{Tenancy.get_environment(target.env_id).slug}") <> "-" <> dataset

  @doc "The filter of a new job of `dataset`, as Cloudflare takes it, or nil."
  @spec default_filter(String.t()) :: String.t() | nil
  def default_filter("http_requests"), do: @default_filter
  def default_filter(_dataset), do: nil

  @doc "Dataset `name`, or why Ket does not take it."
  @spec dataset(String.t()) :: {:ok, Datasets.t()} | {:error, Error.t()}
  def dataset(name) do
    case Datasets.get(name) do
      nil ->
        invalid(
          "unknown_dataset",
          "Ket does not take the Logpush dataset #{inspect(String.slice(name, 0, 64))}. It takes: " <>
            "#{Enum.join(Datasets.names(), ", ")}."
        )

      dataset ->
        {:ok, dataset}
    end
  end

  # the first scope of a dataset is the usual one
  defp scope(%{scopes: [first | _]}, nil), do: {:ok, String.to_existing_atom(first)}

  defp scope(dataset, scope) do
    if to_string(scope) in dataset.scopes,
      do: {:ok, scope},
      else:
        invalid(
          "wrong_scope",
          "Cloudflare has #{dataset.name} per #{Enum.join(dataset.scopes, " or ")}, not per #{scope}."
        )
  end

  defp room(env_id) do
    max = Cloudflare.setting(:logpush_max_jobs)
    n = Repo.aggregate(from(j in LogpushJob, where: j.env_id == ^env_id), :count)

    if n < max,
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "This environment has #{n} Logpush jobs, the most KET_LOGPUSH_MAX_JOBS allows. Delete one, or raise the " <>
             "limit.",
           %{reason: "max_jobs", limit: max}
         )}
  end

  @doc "Changes a job in Ket: `{:ok, job, changes}`."
  @spec update(LogpushJob.t(), map()) ::
          {:ok, LogpushJob.t(), map()} | {:error, Ecto.Changeset.t()}
  def update(%LogpushJob{} = job, attrs) do
    cs = LogpushJob.changeset(job, attrs)

    with {:ok, new} <- Repo.update(cs) do
      State.changed(job.id)
      {:ok, new, Map.new(cs.changes, fn {k, v} -> {k, [Map.get(job, k), v]} end)}
    end
  end

  @doc "A new key for a job made by hand; the old one works `grace_s` more seconds. `{:ok, job, token}`."
  @spec rotate_key(LogpushJob.t(), map(), non_neg_integer(), String.t() | nil) ::
          {:ok, LogpushJob.t(), String.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def rotate_key(%LogpushJob{} = job, target, grace_s, created_by) do
    Repo.transact_write(fn ->
      with {:ok, token, key} <- BoundKey.rotate(@binding, job, target, grace_s, created_by),
           {:ok, new} <- Repo.update(Ecto.Changeset.change(job, key_id: key.id)),
           do: {:ok, {new, token}}
    end)
    |> case do
      {:ok, {new, token}} ->
        State.changed(job.id)
        {:ok, new, token}

      error ->
        error
    end
  end

  @doc "Deletes the job in Ket and revokes its keys on every node."
  @spec delete(LogpushJob.t(), map()) :: :ok | {:error, term()}
  def delete(%LogpushJob{} = job, target) do
    Repo.transact_write(fn ->
      # a failed create may already have taken it back
      Repo.delete_all(from(j in LogpushJob, where: j.id == ^job.id))
      BoundKey.revoke(target.org_id, job.key_id)
      {:ok, :deleted}
    end)
    |> case do
      {:ok, _} -> State.changed(job.id)
      error -> error
    end
  end

  # --- jobs at Cloudflare -------------------------------------------------------------------------------------------

  @doc "Creates the job at Cloudflare too, with `install`'s token. `{:ok, job, token, cloudflare_request_id}`."
  @spec create_remote(map(), Integrations.Integration.t(), map()) ::
          {:ok, LogpushJob.t(), String.t(), String.t() | nil} | {:error, term()}
  def create_remote(target, install, attrs) do
    with {:ok, api} <- api(install),
         {:ok, dataset} <- dataset(attrs.dataset),
         {:ok, scope} <- scope(dataset, attrs[:scope]),
         {:ok, place} <- place(install, api, scope, attrs[:scope_id]),
         attrs = Map.merge(attrs, Map.merge(place, %{mode: :api, integration_id: install.id})),
         {:ok, job, key_token} <- create(target, attrs) do
      install
      |> locked(fn -> post(api, job, body(job, key_token)) end)
      |> created(job, target, key_token)
    end
  end

  defp created({:ok, %{"id" => id} = remote, meta}, job, _target, key_token) do
    {:ok, job} =
      Repo.update(Ecto.Changeset.change(job, [cloudflare_job_id: to_string(id)] ++ seen(remote)))

    State.changed(job.id)
    {:ok, job, key_token, meta.request_id}
  end

  defp created({:ok, _odd, _meta}, job, target, _key_token) do
    delete(job, target)

    {:error,
     Error.new(:upstream_error, "Cloudflare's API answered without the job's id. Try again.", %{
       reason: "api"
     })}
  end

  defp created({:error, e}, job, target, key_token) do
    delete(job, target)
    {:error, mask(e, key_token)}
  end

  # a HTTP destination needs no ownership proof today; Cloudflare may ask for one
  defp post(api, job, body) do
    with {:error, %Error{details: %{reason: "api"}, message: m} = e} <-
           request(api, "POST", jobs_path(job), job, json: body),
         true <- m =~ ~r/ownership/i || {:error, e},
         conf = %{"destination_conf" => body["destination_conf"]},
         {:ok, _, _} <-
           request(api, "POST", path(job) ++ ["logpush", "ownership"], job, json: conf),
         token when is_binary(token) <- challenge(job.id) || {:error, e},
         proof = Map.put(conf, "ownership_challenge", token),
         {:ok, _, _} <-
           request(api, "POST", path(job) ++ ["logpush", "ownership", "validate"], job,
             json: proof
           ),
         do: request(api, "POST", jobs_path(job), job, json: Map.merge(body, proof))
  end

  defp challenge(id) do
    from = DateTime.add(DateTime.utc_now(), -@ownership_s, :second)

    Repo.one(
      from(j in LogpushJob,
        where: j.id == ^id and j.ownership_at > ^from,
        select: j.ownership_challenge
      )
    )
  end

  @doc """
  Takes over a job of the account that already points at this Ket: a row and a key of its own, which replace the key
  in its destination. `attrs`: `scope`, `scope_id`, `cloudflare_job_id`, `edge_mode`, `annotate`, `created_by`.
  `{:ok, job, cloudflare_request_id}`.
  """
  @spec adopt(map(), Integrations.Integration.t(), map()) ::
          {:ok, LogpushJob.t(), String.t() | nil} | {:error, term()}
  def adopt(target, install, attrs) do
    with {:ok, api} <- api(install),
         {:ok, place} <- place(install, api, attrs.scope, attrs[:scope_id]),
         ref = Map.merge(place, %{scope: attrs.scope, cloudflare_job_id: attrs.cloudflare_job_id}),
         {:ok, remote, _} <- request(api, "GET", job_path(ref), ref, []),
         {:ok, dataset} <- adoptable(remote, ref),
         {:ok, job, key_token} <- create(target, adopted(remote, dataset, ref, install, attrs)) do
      case put(install, api, job, body(job, key_token)) do
        {:ok, remote, meta} ->
          {:ok, job} = Repo.update(Ecto.Changeset.change(job, seen(remote)))
          State.changed(job.id)
          {:ok, job, meta.request_id}

        {:error, e} ->
          delete(job, target)
          {:error, mask(e, key_token)}
      end
    end
  end

  defp adoptable(%{} = remote, ref) do
    options = remote["output_options"] || %{}

    cond do
      not ours?(remote["destination_conf"]) ->
        invalid(
          "elsewhere",
          "Job #{ref.cloudflare_job_id} delivers to another host than #{Destinations.public_url()}. Ket adopts only " <>
            "jobs that already point at it."
        )

      known?(ref) ->
        {:error,
         Error.new(
           :conflict,
           "Job #{ref.cloudflare_job_id} already belongs to a Logpush job in Ket.",
           %{
             reason: "adopted"
           }
         )}

      options["output_type"] not in [nil, "", "ndjson"] or
          options["record_template"] not in [nil, ""] ->
        invalid(
          "output_type",
          "Job #{ref.cloudflare_job_id} sends #{options["output_type"] || "a custom template"}. Set its output type " <>
            "to ndjson, without a template, at Cloudflare, then adopt it."
        )

      true ->
        dataset(to_string(remote["dataset"]))
    end
  end

  defp known?(ref) do
    Repo.exists?(
      from(j in LogpushJob,
        where: j.cloudflare_job_id == ^ref.cloudflare_job_id and j.scope_id == ^ref.scope_id
      )
    )
  end

  defp adopted(remote, dataset, ref, install, attrs) do
    options = remote["output_options"] || %{}
    known = for f <- List.wrap(options["field_names"]), f in dataset.fields, do: f
    rate = options["sample_rate"]

    ref
    |> Map.merge(Map.take(attrs, [:edge_mode, :annotate, :created_by]))
    |> Map.merge(%{
      dataset: dataset.name,
      name:
        remote["name"]
        |> to_string()
        |> String.slice(0, 128)
        |> then(&if(&1 == "", do: nil, else: &1)),
      fields: if(known == [], do: nil, else: Enum.uniq(Mapper.required(dataset.name) ++ known)),
      filter: if(remote["filter"] in [nil, ""], do: nil, else: remote["filter"]),
      sample_rate: if(is_number(rate) and rate > 0 and rate <= 1, do: rate / 1),
      enabled: remote["enabled"] == true,
      mode: :api,
      integration_id: install.id
    })
  end

  @doc "Changes the job at Cloudflare to `attrs` (already valid for `update/2`): `{:ok, cloudflare_request_id}`."
  @spec update_remote(LogpushJob.t(), Integrations.Integration.t(), map()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def update_remote(job, install, attrs) do
    with %{valid?: true} = cs <- LogpushJob.changeset(job, attrs),
         new = Ecto.Changeset.apply_changes(cs),
         {:ok, api} <- api(install),
         body = Map.drop(body(new, nil), ["destination_conf", "dataset"]),
         # an empty filter clears the old one
         body = Map.put_new(body, "filter", ""),
         {:ok, _, meta} <- put(install, api, job, body) do
      {:ok, meta.request_id}
    else
      %Ecto.Changeset{} = cs -> {:error, %{cs | action: :update}}
      error -> error
    end
  end

  @doc """
  A new key for a job at Cloudflare: its destination gets the new key first, then the old one ends after `grace_s`.
  When Cloudflare refuses, nothing changed. `{:ok, job, cloudflare_request_id}`.
  """
  @spec rotate_remote(
          LogpushJob.t(),
          Integrations.Integration.t(),
          map(),
          integer(),
          String.t() | nil
        ) ::
          {:ok, LogpushJob.t(), String.t() | nil} | {:error, term()}
  def rotate_remote(job, install, target, grace_s, created_by) do
    old = Keys.get(target.org_id, job.key_id)

    with {:ok, api} <- api(install),
         {:ok, token, key} <-
           BoundKey.issue(@binding, job.id, job.name, target, created_by, BoundKey.family(old)) do
      body = %{"destination_conf" => destination_conf(job.dataset, token)}
      install |> put(api, job, body) |> rotated(job, old, {key, token}, grace_s)
    end
  end

  defp rotated({:ok, _, meta}, job, old, {key, _token}, grace_s) do
    {:ok, new} = Repo.update(Ecto.Changeset.change(job, key_id: key.id))
    if BoundKey.live?(old), do: Keys.update(old, %{expires_at: ends(old, grace_s)})
    State.changed(job.id)
    {:ok, new, meta.request_id}
  end

  defp rotated({:error, e}, _job, _old, {key, token}, _grace_s) do
    Keys.revoke(key.id)
    {:error, mask(e, token)}
  end

  defp ends(old, grace_s) do
    until = DateTime.add(DateTime.utc_now(), grace_s, :second)

    if old.expires_at && DateTime.compare(old.expires_at, until) == :lt,
      do: old.expires_at,
      else: until
  end

  @doc "Deletes the job at Cloudflare (one that is gone already is fine): `{:ok, cloudflare_request_id}`."
  @spec delete_remote(LogpushJob.t(), Integrations.Integration.t()) ::
          {:ok, String.t() | nil} | {:error, Error.t()}
  def delete_remote(job, install) do
    with {:ok, api} <- api(install),
         {:ok, _, meta} <-
           locked(install, fn -> request(api, "DELETE", job_path(job), job, []) end) do
      {:ok, meta.request_id}
    else
      {:error, %Error{details: %{status: 404}}} -> {:ok, nil}
      error -> error
    end
  end

  @doc """
  The jobs of the install's accounts and zones that deliver to this Ket but are not in it: `{:ok, rows, truncated?}`.
  Accounts and zones whose Logpush jobs the token may not read are left out. At most #{@max_zones} zones are read.
  """
  @spec unmanaged(Integrations.Integration.t()) :: {:ok, [map()], boolean()} | {:error, Error.t()}
  def unmanaged(install) do
    with {:ok, api} <- api(install),
         {:ok, zones, more?} <- zones(api, install),
         accounts = for(id <- install.config["account_ids"] || [], do: {:account, id, nil}),
         {:ok, found} <- remote_jobs(api, accounts ++ zones) do
      known =
        MapSet.new(
          Repo.all(
            from(j in LogpushJob,
              where: not is_nil(j.cloudflare_job_id),
              select: {j.scope_id, j.cloudflare_job_id}
            )
          )
        )

      rows =
        for {{_, id, _} = place, job} <- found,
            ours?(job["destination_conf"]),
            not MapSet.member?(known, {id, to_string(job["id"])}),
            do: unmanaged_view(place, job)

      {:ok, rows, more?}
    end
  end

  defp zones(api, install) do
    accounts = install.config["account_ids"] || []

    case Client.list(api.token, ["zones"], per_page: @max_zones, permission: "Zone · Zone · Read") do
      {:ok, zones, more?} ->
        mine =
          for z <- zones,
              get_in(z, ["account", "id"]) in accounts,
              do: {:zone, z["id"], z["name"]}

        {:ok, Enum.take(mine, @max_zones), more? or length(mine) > @max_zones}

      {:error, %Error{code: :forbidden}} ->
        {:ok, [], false}

      error ->
        error
    end
  end

  defp remote_jobs(api, places) do
    Enum.reduce_while(places, {:ok, []}, fn {scope, id, _} = place, {:ok, acc} ->
      ref = %{scope: scope, scope_id: id}

      case request(api, "GET", jobs_path(ref), ref, []) do
        {:ok, jobs, _} -> {:cont, {:ok, acc ++ for(%{} = j <- List.wrap(jobs), do: {place, j})}}
        {:error, %Error{code: :forbidden}} -> {:cont, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp unmanaged_view({scope, id, name}, job) do
    %{
      cloudflare_job_id: to_string(job["id"]),
      name: job["name"],
      dataset: job["dataset"],
      scope: to_string(scope),
      scope_id: id,
      scope_name: name,
      enabled: job["enabled"] == true,
      # never the header, which holds a key
      destination: job["destination_conf"] |> String.split("?", parts: 2) |> hd(),
      supported: Datasets.get(to_string(job["dataset"])) != nil,
      error: job["error_message"]
    }
  end

  @doc """
  Reads what Cloudflare says of the install's jobs (28 §9), for the health check: `:ok`, or `{:degraded, message}`
  while one of them fails. What cannot be read changes nothing. `inst` is a resolved install.
  """
  @spec refresh(map()) :: :ok | {:degraded, String.t()}
  def refresh(inst) do
    jobs = for %{mode: :api, cloudflare_job_id: id} = j <- of_install(inst.id), id != nil, do: j
    api = %{token: inst.credentials["token"]}

    failing =
      jobs
      |> Enum.group_by(&{&1.scope, &1.scope_id})
      |> Enum.flat_map(fn {{scope, id}, jobs} ->
        ref = %{scope: scope, scope_id: id}

        case request(api, "GET", jobs_path(ref), ref, []) do
          {:ok, remote, _} -> Enum.filter(jobs, &check(&1, List.wrap(remote)))
          {:error, _} -> []
        end
      end)

    case failing do
      [] ->
        :ok

      [j | _] ->
        {:degraded,
         "Logpush job #{j.name} fails at Cloudflare. cloudflare_logpush.get shows why; data it cannot deliver is lost."}
    end
  end

  # stores the state of `job` and says whether it is failing
  defp check(job, remote) do
    case Enum.find(remote, &(to_string(&1["id"]) == job.cloudflare_job_id)) do
      nil ->
        set = [
          cloudflare_error: "The job no longer exists at Cloudflare.",
          cloudflare_checked_at: now()
        ]

        Repo.update_all(from(j in LogpushJob, where: j.id == ^job.id), set: set)
        true

      r ->
        set = seen(r)
        Repo.update_all(from(j in LogpushJob, where: j.id == ^job.id), set: set)
        complete = set[:cloudflare_last_complete]
        error = set[:cloudflare_last_error]

        r["enabled"] == true and error != nil and
          (complete == nil or DateTime.compare(error, complete) == :gt)
    end
  end

  defp seen(remote) do
    [
      cloudflare_last_complete: time(remote["last_complete"]),
      cloudflare_last_error: time(remote["last_error"]),
      cloudflare_error: remote["error_message"] |> text(500),
      cloudflare_checked_at: now()
    ]
  end

  defp now, do: DateTime.utc_now()

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> %{dt | microsecond: {elem(dt.microsecond, 0), 6}}
      _ -> nil
    end
  end

  defp time(_), do: nil

  # Cloudflare may quote the destination, and with it the key
  defp text(s, max) when is_binary(s) and s != "",
    do: s |> String.replace(~r/ket_sk_[A-Za-z0-9]+/, "[key]") |> String.slice(0, max)

  defp text(_, _), do: nil

  # --- calls --------------------------------------------------------------------------------------------------------

  defp api(install) do
    case Integrations.resolved(install, install.env_id) do
      {:ok, %{credentials: %{"token" => token}}} -> {:ok, %{token: token}}
      {:error, _} = e -> e
      _ -> invalid("no_token", "The Cloudflare connection #{install.name} has no API token.")
    end
  end

  defp put(install, api, job, body),
    do: locked(install, fn -> request(api, "PUT", job_path(job), job, json: body) end)

  defp request(api, method, path, %{scope: scope}, opts) do
    kind = if method == "GET", do: "read", else: "write"
    feature = if scope == :zone, do: "zone_logpush_#{kind}", else: "logpush_#{kind}"
    permission = TokenCheck.permissions()[String.to_existing_atom(feature)]
    Client.request(api.token, method, path, [permission: permission] ++ opts)
  end

  defp path(%{scope: :zone, scope_id: id}), do: ["zones", id]
  defp path(%{scope: :account, scope_id: id}), do: ["accounts", id]
  defp jobs_path(ref), do: path(ref) ++ ["logpush", "jobs"]
  defp job_path(ref), do: jobs_path(ref) ++ [ref.cloudflare_job_id]

  # one write in flight per install, on every node (28 §23)
  defp locked(install, fun), do: :global.trans({{__MODULE__, install.id}, self()}, fun)

  @doc "The zone `ref` (id or domain) of the install's accounts: `%{scope: :zone, scope_id, scope_name}`."
  @spec zone(Integrations.Integration.t(), map(), String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def zone(install, api, ref), do: place(install, api, :zone, ref)

  @doc """
  The zones of the install's accounts by domain, read from Cloudflare now: `{:ok, {rows, next}, truncated?}`; `opts`:
  `limit`, `after`, `q` (domain).
  """
  @spec list_zones(Integrations.Integration.t(), keyword()) ::
          {:ok, {[map()], String.t() | nil}, boolean()} | {:error, Error.t()}
  def list_zones(install, opts) do
    accounts = install.config["account_ids"] || []
    q = String.downcase(opts[:q] || "")

    with {:ok, api} <- api(install),
         {:ok, zones, more?} <-
           Client.list(api.token, ["zones"],
             per_page: @max_zones,
             permission: "Zone · Zone · Read"
           ),
         rows =
           for(
             %{"id" => id} = z <- zones,
             account = get_in(z, ["account", "id"]),
             account in accounts,
             name = z["name"] || id,
             String.contains?(String.downcase(name), q),
             do: %{id: id, name: name, account_id: account}
           ),
         {:ok, page} <-
           Repo.Page.list(rows, &"#{&1.name}/#{&1.id}", opts[:limit], opts[:after]),
         do: {:ok, page, more?}
  end

  # the account or zone a job reads, which must be one of the install's
  defp place(install, _api, :account, id) do
    accounts = install.config["account_ids"] || []

    cond do
      id == nil and match?([_], accounts) ->
        {:ok, %{scope: :account, scope_id: hd(accounts), scope_name: nil}}

      id in accounts ->
        {:ok, %{scope: :account, scope_id: id, scope_name: nil}}

      true ->
        invalid(
          "unknown_account",
          "scope_id must be one of the accounts of #{install.name}: #{Enum.join(accounts, ", ")}."
        )
    end
  end

  defp place(_install, _api, :zone, nil),
    do:
      invalid(
        "zone_required",
        "scope_id is missing: name the zone by its id or domain. cloudflare.token_check lists the zones a token reaches."
      )

  defp place(install, api, :zone, ref) do
    permission = [permission: "Zone · Zone · Read"]

    found =
      if ref =~ ".",
        do: Client.request(api.token, "GET", ["zones"], [query: [name: ref]] ++ permission),
        else: Client.request(api.token, "GET", ["zones", ref], permission)

    with {:ok, zones, _} <- found do
      zone = zones |> List.wrap() |> Enum.find(&(&1["id"] == ref or &1["name"] == ref))

      if zone && get_in(zone, ["account", "id"]) in (install.config["account_ids"] || []),
        do: {:ok, %{scope: :zone, scope_id: zone["id"], scope_name: zone["name"]}},
        else:
          invalid(
            "unknown_zone",
            "The accounts of #{install.name} have no zone #{inspect(String.slice(ref, 0, 255))}. " <>
              "cloudflare.token_check lists the zones a token reaches."
          )
    end
  end

  # the answer of a refused job may quote its destination
  defp mask(%Error{} = e, token), do: %{e | message: String.replace(e.message, token, "[key]")}
  defp mask(e, _token), do: e

  defp invalid(reason, message),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}

  # --- what goes to Cloudflare --------------------------------------------------------------------------------------

  @doc "Ket's address for `dataset`, without the key."
  @spec endpoint(String.t()) :: String.t()
  def endpoint(dataset), do: Destinations.public_url() <> "/logpush/v1/" <> dataset

  @doc "The destination of a job: Cloudflare turns `header_*` parameters into request headers."
  @spec destination_conf(String.t(), String.t()) :: String.t()
  def destination_conf(dataset, token),
    do:
      endpoint(dataset) <>
        "?header_Authorization=" <> URI.encode("Bearer " <> token, &URI.char_unreserved?/1)

  # whether a destination_conf is an address of this Ket
  defp ours?(conf) when is_binary(conf) do
    ket = URI.parse(Destinations.public_url())
    uri = URI.parse(conf)

    {uri.host, uri.port} == {ket.host, ket.port} and
      String.starts_with?(uri.path || "", "/logpush/v1/")
  rescue
    _ -> false
  end

  defp ours?(_), do: false

  @doc "The body of the jobs API for `job` (28 §12); without a token the key in `destination_conf` is a placeholder."
  @spec body(LogpushJob.t(), String.t() | nil) :: map()
  def body(job, token) do
    max = max(min(Cloudflare.setting(:logpush_max_body_mb), 1_000) * 1_000_000, @min_upload)
    lines = Cloudflare.setting(:logpush_max_lines)

    %{
      "name" => job.name,
      "destination_conf" => destination_conf(job.dataset, token || "ket_sk_..."),
      "dataset" => job.dataset,
      "enabled" => job.enabled,
      "output_options" => %{
        "output_type" => "ndjson",
        "field_names" => job.fields,
        "timestamp_format" => "unixnano",
        "sample_rate" => job.sample_rate
      },
      "max_upload_bytes" => max,
      "max_upload_interval_seconds" => Cloudflare.setting(:logpush_upload_interval_s)
    }
    |> then(&if(job.filter, do: Map.put(&1, "filter", job.filter), else: &1))
    |> then(&if(lines < @default_records, do: Map.put(&1, "max_upload_records", lines), else: &1))
  end

  @doc "A command that creates `job` at Cloudflare with the caller's own API token."
  @spec curl(LogpushJob.t(), String.t() | nil) :: String.t()
  def curl(job, token) do
    place = if job.scope == :zone, do: "zones", else: "accounts"
    id = job.scope_id || if(job.scope == :zone, do: "$ZONE_ID", else: "$ACCOUNT_ID")
    json = job |> body(token) |> Jason.encode!(pretty: true) |> String.replace("'", "'\\''")

    """
    curl -X POST "https://api.cloudflare.com/client/v4/#{place}/#{id}/logpush/jobs" \\
      -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" \\
      -d '#{json}'
    """
  end

  @doc_url "https://developers.cloudflare.com/logs/logpush/logpush-job/enable-destinations/http/"

  @doc """
  What to enter at Cloudflare for a job of `dataset` (28 §10.4): `job` is the row to show, or nil for the values
  `create/2` would give. Never contains a key.
  """
  @spec guide(map(), Datasets.t(), LogpushJob.t() | nil, map()) ::
          {:ok, map()} | {:error, Error.t()}
  def guide(target, dataset, job, attrs) do
    with {:ok, scope} <- scope(dataset, attrs[:scope]) do
      row =
        job ||
          struct(
            %LogpushJob{dataset: dataset.name, scope: scope, scope_id: attrs[:scope_id]},
            defaults(target, dataset, %{})
          )

      body = body(row, nil)

      {:ok,
       %{
         id: job && job.id,
         dataset: dataset.name,
         scopes: dataset.scopes,
         scope: to_string(row.scope),
         destination_conf: body["destination_conf"],
         job: body,
         curl: curl(row, nil),
         fields: dataset.fields,
         required_fields: Mapper.required(dataset.name),
         dashboard_url:
           if(row.scope == :zone,
             do: "https://dash.cloudflare.com/?to=/:account/:zone/analytics/logs",
             else: "https://dash.cloudflare.com/?to=/:account/logs"
           ),
         token_url: Destinations.token_url(),
         docs_url: @doc_url,
         notes: notes(job, dataset)
       }}
    end
  end

  defp notes(job, dataset) do
    [
      job == nil &&
        "Create the job in Ket first (cloudflare_logpush.create): it issues the key and returns destination_conf " <>
          "with it once.",
      job != nil &&
        "The key is not shown again. If it is lost, issue a new one with cloudflare_logpush.rotate_key.",
      Destinations.public_note(),
      dataset.name == "http_requests" &&
        "The filter leaves cache hits without an error at Cloudflare; without it every request of the zone is sent.",
      "Cloudflare sends a test file when the job is created: Ket answers it and sets verified_at.",
      "Cloudflare does not send again what a failing job could not deliver."
    ]
    |> Enum.filter(&is_binary/1)
  end

  # --- views --------------------------------------------------------------------------------------------------------

  @doc "What the Ops show of a job; `key` is its key row."
  @spec view(LogpushJob.t(), Keys.Key.t() | nil) :: map()
  def view(%LogpushJob{} = j, key) do
    %{
      id: j.id,
      env_id: j.env_id,
      name: j.name,
      dataset: j.dataset,
      scope: to_string(j.scope),
      scope_id: j.scope_id,
      scope_name: j.scope_name,
      mode: to_string(j.mode),
      integration_id: j.integration_id,
      cloudflare_job_id: j.cloudflare_job_id,
      endpoint: endpoint(j.dataset),
      key_id: j.key_id,
      key_prefix: key && key.display_prefix,
      key_live: BoundKey.live?(key),
      fields: j.fields,
      filter: filter(j.filter),
      sample_rate: j.sample_rate,
      edge_mode: to_string(j.edge_mode),
      annotate: j.annotate,
      enabled: j.enabled,
      verified_at: j.verified_at,
      last_delivery_at: j.last_delivery_at,
      last_error: j.last_error,
      last_error_at: j.last_error_at,
      silence_after_s: j.silence_after_s,
      delivery: Delivery.job(j),
      cloudflare: %{
        last_complete: j.cloudflare_last_complete,
        last_error: j.cloudflare_last_error,
        error: j.cloudflare_error,
        checked_at: j.cloudflare_checked_at
      },
      counters: Map.take(j, [:requests, :items, :bytes, :rejected, :deduped, :sampled, :limited]),
      created_by: j.created_by,
      created_at: j.inserted_at,
      updated_at: j.updated_at
    }
  end

  # an adopted job's filter is Cloudflare's text
  defp filter(f) do
    case Jason.decode(f || "") do
      {:ok, %{} = filter} -> filter
      _ -> nil
    end
  end

  @doc "`view/2` of `jobs` with their key rows."
  @spec views([LogpushJob.t()]) :: [map()]
  def views(jobs) do
    keys = BoundKey.by_id(jobs)
    Enum.map(jobs, &view(&1, keys[&1.key_id]))
  end
end
