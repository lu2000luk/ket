defmodule Ket.Cloudflare.TailWorker do
  @moduledoc """
  The Tail Worker of `packages/cloudflare-tail` (28 §19 idea 1, #587): a Worker that Cloudflare calls after each run of
  the workers that name it in `tail_consumers`, and that posts the outcome, logs and exceptions to Ket's
  `/otlp/v1/logs`. For accounts without Logpush or the OTLP export; it works on dispatch namespaces too. Its row is a
  destination of mode `tail`, so key, limits, counters and health are the same.

  - **By hand**: `Destinations.create_named/4` makes the row and the key, `guide/1` has the files and commands.
  - **Through the API**: `create/3` uploads the script with its key as a secret, `attach/3` and `detach/3` add it to or
    take it out of the `tail_consumers` of workers; other consumers stay. `Remote.rotate/5` uploads it again with the
    new key, `Remote.delete/3` detaches and deletes it.
  - `refresh/1` (with the install's health check) sees when the script is gone, or a deploy detached a worker:
    `wrangler deploy` writes the `tail_consumers` of the worker's config file over these.

  https://developers.cloudflare.com/workers/observability/logs/tail-workers/
  https://developers.cloudflare.com/workers/configuration/multipart-upload-metadata/
  """
  alias Ket.Cloudflare.{Api, Destination, Destinations}
  alias Ket.{Error, Repo}
  alias Ket.Integrations.Integration

  @source_path Path.expand("../../../priv/cloudflare/tail_worker.js", __DIR__)
  @external_resource @source_path
  @source File.read!(@source_path)

  @default_name "ket-tail"
  @compatibility_date "2026-12-01"
  @docs_url "https://developers.cloudflare.com/workers/observability/logs/tail-workers/"

  @doc "The script's name unless the caller gives one."
  def default_name, do: @default_name

  # --- by hand ------------------------------------------------------------------------------------------------------

  @doc "The files and commands of the Tail Worker named `name`; never a key."
  @spec guide(String.t()) :: map()
  def guide(name) do
    %{
      worker_js: @source,
      wrangler_toml: """
      name = "#{name}"
      main = "index.js"
      compatibility_date = "#{@compatibility_date}"

      [vars]
      KET_URL = "#{Destinations.endpoint(:logs)}"
      """,
      commands: ["npx wrangler deploy", "npx wrangler secret put KET_KEY"],
      consumer_toml: "[[tail_consumers]]\nservice = \"#{name}\"\n",
      consumer_jsonc: Jason.encode!(%{tail_consumers: [%{service: name}]}, pretty: true) <> "\n",
      docs_url: @docs_url,
      notes:
        [
          Destinations.public_note(),
          "Save worker_js as index.js next to wrangler.toml, run the commands and enter the key when asked.",
          "Add consumer_toml to the Wrangler config of each Worker to listen to, and deploy it.",
          "Cloudflare runs a Tail Worker on the Workers Paid and Enterprise plans, and bills its CPU time, not its " <>
            "requests."
        ]
        |> Enum.filter(& &1)
    }
  end

  # --- through the API ----------------------------------------------------------------------------------------------

  @doc """
  Uploads the Tail Worker with a key of its own and adds it to `attrs.workers`. `attrs`: `name` (default
  `#{@default_name}`), `account_id`, `workers`, `created_by` and the settings of `Destinations.create/2`. When the
  upload fails nothing stays. `{:ok, destination, results of attach/3, cloudflare request id}`.
  """
  @spec create(map(), Integration.t(), map()) ::
          {:ok, Destination.t(), [map()], String.t() | nil}
          | {:error, Error.t() | Ecto.Changeset.t()}
  def create(target, install, attrs) do
    name = attrs[:name] || @default_name

    with {:ok, api} <- Api.open(install),
         {:ok, account} <- Api.account(api, attrs[:account_id]),
         place = %{mode: :tail, integration_id: install.id, account_id: account},
         {:ok, d, req} <-
           Api.locked(api, fn -> make(api, target, name, Map.merge(attrs, place)) end) do
      workers = attrs[:workers] || []

      case attach(d, install, workers, &partial/1) do
        {:ok, d, results} -> {:ok, d, results, req}
        {:error, e} -> {:ok, d, Enum.map(workers, &result({&1, {:error, e}}, d)), req}
      end
    end
  end

  defp make(api, target, name, attrs) do
    with {:ok, scripts} <- scripts(api, attrs.account_id),
         :ok <- free(scripts, name),
         {:ok, {d, token}} <- Destinations.create_named(target, :logs, name, attrs) do
      case upload(api, d, token) do
        {:ok, _, req} ->
          {:ok, save(d, %{cloudflare_ref: name, cloudflare_workers: []} |> checked()), req}

        error ->
          undo(api, d, target, error)
      end
    end
  end

  # without an answer it may be there: a script whose key Ket no longer takes must not stay
  defp undo(api, d, target, {:error, e} = error) do
    if Api.unsure?(e), do: delete_script(api, d.account_id, d.name)
    Destinations.delete(d, target)
    error
  end

  # an upload would replace a worker of the same name
  defp free(scripts, name) do
    if Enum.any?(scripts, &(&1["id"] == name)),
      do:
        {:error,
         Error.new(
           :conflict,
           "The Cloudflare account already has a Worker named #{name}, which Ket will not overwrite. Use another name.",
           %{reason: "exists_at_cloudflare", name: name}
         )},
      else: :ok
  end

  @doc "Uploads the script of `d` with `token` as its key: `{:ok, nil, cloudflare request id}`."
  @spec upload(Api.t(), Destination.t(), String.t()) ::
          {:ok, nil, String.t() | nil} | {:error, Error.t()}
  def upload(api, d, token) do
    metadata = %{
      main_module: "index.js",
      compatibility_date: @compatibility_date,
      bindings: [
        %{type: "plain_text", name: "KET_URL", text: Destinations.endpoint(:logs)},
        %{type: "secret_text", name: "KET_KEY", text: token}
      ]
    }

    form =
      multipart([
        {"metadata", nil, "application/json", Jason.encode!(metadata)},
        {"index.js", "index.js", "application/javascript+module", @source}
      ])

    path = script_path(d.account_id, d.cloudflare_ref || d.name)

    case Api.request(api, "PUT", path, :scripts_write, form) do
      {:ok, _, meta} -> {:ok, nil, meta.request_id}
      error -> error
    end
  end

  defp multipart(parts) do
    boundary = "ket" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    body =
      for {name, file, type, content} <- parts do
        file = if file, do: ~s(; filename="#{file}"), else: ""

        ~s(--#{boundary}\r\nContent-Disposition: form-data; name="#{name}"#{file}\r\n) <>
          "Content-Type: #{type}\r\n\r\n#{content}\r\n"
      end

    [
      body: Enum.join(body) <> "--#{boundary}--\r\n",
      content_type: "multipart/form-data; boundary=#{boundary}"
    ]
  end

  # --- the workers it listens to ------------------------------------------------------------------------------------

  @doc """
  Adds the Tail Worker `d` to the `tail_consumers` of `workers`, without a deploy. One result per worker,
  `{:ok, destination, results}`; the first error when none worked.
  """
  @spec attach(Destination.t(), Integration.t(), [String.t()]) ::
          {:ok, Destination.t(), [map()]} | {:error, Error.t()}
  def attach(d, install, workers), do: attach(d, install, workers, &strict/1)

  defp attach(d, install, workers, answer) do
    change(d, install, workers, answer, fn consumers ->
      Enum.reject(consumers, &ours?(&1, d)) ++ [%{"service" => d.cloudflare_ref}]
    end)
  end

  @doc "Takes `d` out of the `tail_consumers` of `workers` again. Answers as `attach/3`."
  @spec detach(Destination.t(), Integration.t(), [String.t()]) ::
          {:ok, Destination.t(), [map()]} | {:error, Error.t()}
  def detach(d, install, workers),
    do: change(d, install, workers, &strict/1, fn cs -> Enum.reject(cs, &ours?(&1, d)) end)

  defp ours?(consumer, d), do: consumer["service"] == d.cloudflare_ref

  defp change(d, install, workers, answer, fun) do
    with {:ok, api} <- Api.open(install),
         do: Api.locked(api, fn -> rewrite(api, d, workers, answer, fun) end)
  end

  defp rewrite(api, d, workers, answer, fun) do
    done = for w <- Enum.uniq(workers), do: {w, consumers(api, d, w, fun)}
    with :ok <- answer.(done), do: {:ok, listens(d, done), Enum.map(done, &result(&1, d))}
  end

  defp strict([{_, {:error, e}} | _] = done),
    do: if(Enum.all?(done, &match?({_, {:error, _}}, &1)), do: {:error, e}, else: :ok)

  defp strict(_done), do: :ok

  # the Tail Worker itself is there: what became of each worker is in its result
  defp partial(_done), do: :ok

  defp consumers(_api, %{cloudflare_ref: name}, name, _fun),
    do:
      Api.invalid(
        "itself",
        "#{name} is the Tail Worker itself: listening to its own runs would never end."
      )

  defp consumers(api, d, worker, fun) do
    path = script_path(d.account_id, worker) ++ ["script-settings"]

    with {:ok, r, _} <- Api.request(api, "GET", path, :scripts_read),
         old = List.wrap(r["tail_consumers"]),
         new = fun.(old),
         true <- new != old or {:ok, attached?(new, d), nil},
         {:ok, _, meta} <-
           Api.request(api, "PATCH", path, :scripts_write, json: %{tail_consumers: new}) do
      {:ok, attached?(new, d), meta.request_id}
    else
      {:ok, _, nil} = same -> same
      {:error, e} -> {:error, no_worker(e, d, worker)}
    end
  end

  defp attached?(consumers, d), do: Enum.any?(consumers, &ours?(&1, d))

  defp no_worker(e, d, worker) do
    if Api.gone?(e),
      do: %{
        e
        | code: :not_found,
          details: Map.put(e.details, :reason, "not_found"),
          message:
            "There is no Worker #{worker} in the Cloudflare account #{d.account_id}. cloudflare_workers.list shows " <>
              "its workers."
      },
      else: e
  end

  # what `d` listens to now, on its row
  defp listens(d, done) do
    on = for {w, {:ok, true, _}} <- done, do: w
    off = for {w, {:ok, false, _}} <- done, do: w
    known = d.cloudflare_workers || []
    workers = Enum.sort(Enum.uniq((known -- off) ++ on))
    if workers == known, do: d, else: save(d, checked(%{cloudflare_workers: workers}))
  end

  defp result({worker, {:ok, _, req}}, d),
    do: %{
      script: worker,
      account_id: d.account_id,
      ok: true,
      changed: req != nil,
      error: nil,
      reason: nil,
      request_id: req
    }

  defp result({worker, {:error, e}}, d),
    do: %{
      script: worker,
      account_id: d.account_id,
      ok: false,
      changed: false,
      error: e.message,
      reason: to_string(e.details[:reason] || e.code),
      request_id: nil
    }

  # --- removing, health ---------------------------------------------------------------------------------------------

  @doc "Takes `d` out of every worker that names it, then deletes the script: `{:ok, [cloudflare request id]}`."
  @spec remove(Api.t(), Destination.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def remove(api, d) do
    with {:ok, scripts} <- scripts(api, d.account_id),
         named = for(s <- scripts, attached?(consumers(s), d), do: s["id"]),
         known = for(w <- d.cloudflare_workers || [], Enum.any?(scripts, &(&1["id"] == w)), do: w),
         {:ok, detached} <- detach_all(api, d, Enum.uniq(named ++ known)),
         {:ok, req} <- delete_script(api, d.account_id, d.cloudflare_ref),
         do: {:ok, Enum.filter(detached ++ [req], & &1)}
  end

  defp detach_all(api, d, workers) do
    without = fn cs -> Enum.reject(cs, &ours?(&1, d)) end

    Enum.reduce_while(workers, {:ok, []}, fn w, {:ok, acc} ->
      case consumers(api, d, w, without) do
        {:ok, _, req} -> {:cont, {:ok, [req | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp delete_script(api, account, name) do
    case Api.request(api, "DELETE", script_path(account, name), :scripts_write) do
      {:ok, _, meta} -> {:ok, meta.request_id}
      {:error, e} -> if Api.gone?(e), do: {:ok, nil}, else: {:error, e}
    end
  end

  @doc "Reads Cloudflare's side of every Tail Worker of an install: what is wrong with them, in words."
  @spec refresh(Api.t()) :: [String.t()]
  def refresh(api) do
    api.install_id
    |> Destinations.of_install()
    |> Enum.filter(&(&1.mode == :tail and &1.cloudflare_ref != nil))
    |> Enum.group_by(& &1.account_id)
    |> Enum.flat_map(fn {account, rows} ->
      case scripts(api, account) do
        {:ok, scripts} -> Enum.map(rows, &look(&1, scripts))
        # an outage says nothing new
        {:error, _} -> rows
      end
    end)
    |> Enum.filter(& &1.cloudflare_problem)
    |> Enum.map(&"#{&1.name}: #{&1.cloudflare_problem}")
  end

  defp look(d, scripts) do
    there? = Enum.any?(scripts, &(&1["id"] == d.cloudflare_ref))
    known = d.cloudflare_workers || []
    listed = for s <- scripts, is_map_key(s, "tail_consumers"), do: {s["id"], consumers(s)}
    named = for {id, consumers} <- listed, attached?(consumers, d), do: id
    lost = for {id, consumers} <- listed, id in known, not attached?(consumers, d), do: id

    problem =
      cond do
        not there? ->
          "The Worker does not exist at Cloudflare any more. cloudflare_destinations.rotate_key uploads it again."

        lost != [] ->
          "A deploy detached it from #{Enum.join(lost, ", ")}. Add tail_consumers to the Worker's Wrangler config " <>
            "(cloudflare_tail.guide), or attach it again with cloudflare_tail.attach."

        true ->
          nil
      end

    # a lost worker stays on the list until it is attached again or detached here; a deleted one leaves it
    gone = known -- Enum.map(scripts, & &1["id"])
    workers = Enum.sort(Enum.uniq((known -- gone) ++ named))
    save(d, checked(%{cloudflare_workers: workers, cloudflare_problem: problem}))
  end

  defp consumers(script), do: List.wrap(script["tail_consumers"])

  defp checked(changes), do: Map.put(changes, :cloudflare_checked_at, DateTime.utc_now())

  defp save(d, changes) do
    case Repo.update(Ecto.Changeset.change(d, changes), stale_error_field: :id) do
      {:ok, new} -> new
      # deleted meanwhile
      {:error, _} -> struct(d, changes)
    end
  end

  # the endpoint has no pages
  defp scripts(api, account) do
    with {:ok, rows, _} <-
           Api.request(api, "GET", ["accounts", account, "workers", "scripts"], :scripts_read),
         do: {:ok, List.wrap(rows)}
  end

  defp script_path(account, name), do: ["accounts", account, "workers", "scripts", name]
end
