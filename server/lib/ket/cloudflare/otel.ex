defmodule Ket.Cloudflare.Otel do
  @moduledoc """
  OTLP from Cloudflare Workers Observability (28 §4–§5), on the normal receiver paths `/otlp/v1/traces` and
  `/otlp/v1/logs`. The bound key says which destination a request belongs to; `export/1` then wraps
  `Ket.Otel.export/1` with

    * **dedupe** of whole requests, the unit Cloudflare retries: `sha256` of the decompressed body per destination,
      kept `KET_CLOUDFLARE_DEDUPE_S` on this node and in Valkey when it is configured, and only after the WAL
      acknowledged the data. A repeat answers 200 and writes nothing. shortcut: two copies in flight at the same
      moment are both written; mark requests before the write if Cloudflare turns out to send them in parallel.
    * **mapping** (`map/3`, 28 §4.3) of the decoded message, before normalization, linking and the PII policy;
    * the destination's **limit** (429 with `Retry-After`; items the WAL did not take are not charged) and **sampling** (by trace id, so a trace stays whole;
      `ERROR` spans and logs at `ERROR` or above are always kept);
    * `source` and `integration_id` on every row, the counters, and `verified_at` for the first request, an empty
      preflight included.
  """
  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Destination, Destinations, State, Valkey}
  alias Ket.{Error, Keys}
  alias Ket.Ingest.{Decompress, Dedup, RateLimit}
  alias Ket.Otel.{Decode, Normalize}

  import Normalize, only: [g: 2]

  # https://developers.cloudflare.com/workers/observability/traces/spans-and-attributes/ (cloudflare.outcome)
  @error_outcomes ~w(exception exceededCpu exceededMemory)
  @status_error 2
  @severity_error 17
  @fallback_service "cloudflare-worker"

  @doc """
  The auth of a request whose key is bound to a Cloudflare destination: `{:ok, auth}`, `:unbound` for every other
  key, or an error (403 for the other signal, 401 when the destination is deleted). Refusals show on the destination.
  """
  @spec authenticate(term(), Ket.Otel.signal(), String.t() | nil) ::
          {:ok, map()} | :unbound | {:error, Error.t()}
  def authenticate(token, signal, ip) do
    case Keys.authenticate_bound(token, ip) do
      {:ok, %{binding: %{"kind" => "cloudflare_destination", "id" => id}} = auth} ->
        destination(auth, id, signal)

      {:ok, _other} ->
        {:error,
         Error.new(
           :forbidden,
           "This key belongs to another kind of Cloudflare delivery, not OTLP."
         )}

      :error ->
        :unbound
    end
  end

  defp destination(%{env_id: env_id} = auth, id, signal) do
    case Destinations.fetch(id) do
      {:ok, %Destination{env_id: ^env_id, signal: ^signal} = d} ->
        {:ok, Map.put(auth, :destination, d)}

      {:ok, %Destination{env_id: ^env_id} = d} ->
        e =
          Error.new(
            :forbidden,
            "The destination #{d.name} takes #{d.signal} only, and this request went to #{signal}. Set its " <>
              "endpoint at Cloudflare to #{Destinations.endpoint(d.signal)}.",
            %{reason: "wrong_signal"}
          )

        State.error(id, e.message)
        {:error, e}

      {:ok, _gone} ->
        {:error, Error.new(:unauthenticated, "This Cloudflare destination was deleted in Ket.")}

      error ->
        error
    end
  end

  @doc "Runs a request authenticated by `authenticate/3`; the answer of `Ket.Otel.export/1`."
  @spec export(Ket.Otel.request()) :: {:ok, iodata(), String.t()} | {:error, Error.t()}
  def export(%{auth: %{destination: d}} = req) do
    max = Ket.Otel.max_bytes(req.auth)

    # a body that does not decompress gets its error from Ket.Otel.export/1
    {body, encoding} =
      case Decompress.run(req.encoding, req.body, max) do
        {:ok, body} -> {body, nil}
        {:error, _} -> {req.body, req.encoding}
      end

    digest = :crypto.hash(:sha256, body)
    size = byte_size(req.body)

    if seen?(d.id, digest) do
      State.count(d.id, %{requests: 1, bytes: size, deduped: 1})
      Ket.Otel.empty_response(req.signal, req.content_type)
    else
      auth =
        Map.merge(req.auth, %{
          prepare: &map(&1, req.signal, d),
          route: &route(&1, d),
          unstored: &unstored(&1, d),
          accepted: &accepted(&1, d, digest, size, req.auth[:key_id])
        })

      %{req | auth: auth, body: body, encoding: encoding}
      |> Ket.Otel.export()
      |> noted(d)
    end
  end

  defp noted({:ok, _, _} = ok, _d), do: ok

  defp noted({:error, e}, d) do
    State.error(d.id, e.message)
    {:error, e}
  end

  # --- dedupe -------------------------------------------------------------------------------------------------------

  defp seen?(id, digest) do
    ttl_ms() > 0 and (Dedup.seen?(id, digest) or Valkey.seen?(valkey_key(id, digest)))
  end

  defp remember(id, digest) do
    ttl = ttl_ms()

    if ttl > 0 do
      Dedup.put(id, digest, ttl)
      Valkey.put(valkey_key(id, digest), ttl)
    end
  end

  defp valkey_key(id, digest),
    do: "ket:cf:dd:#{id}:" <> Base.url_encode64(digest, padding: false)

  defp ttl_ms, do: Cloudflare.setting(:cloudflare_dedupe_s) * 1000

  defp accepted(result, d, digest, size, key_id) do
    State.count(d.id, %{
      requests: 1,
      items: length(result.entries),
      bytes: size,
      rejected: result.rejected,
      sampled: Map.get(result, :sampled, 0)
    })

    # an empty request writes nothing, so repeating it is fine
    if result.items > 0, do: remember(d.id, digest)
    State.delivered(d.id)

    # data, not Cloudflare's test request, with the key a rotation put there: the old one can end
    if result.items > 0 and d.previous_key_id != nil and key_id == d.key_id,
      do: Destinations.settled(d)

    Destinations.verified(d)
  end

  # --- limit, sampling, source ----------------------------------------------------------------------------------------

  defp route(%{items: 0} = result, _d), do: {:ok, result}

  defp route(%{items: n} = result, d) do
    case RateLimit.check_bucket({:cloudflare, d.id}, n, rate(d)) do
      :ok ->
        entries = Enum.filter(result.entries, &keep?(&1, d.sample_ratio))

        {:ok,
         result
         |> Map.put(:sampled, length(result.entries) - length(entries))
         |> Map.put(:entries, stamp(entries, d))}

      {:error, retry} ->
        State.count(d.id, %{requests: 1, limited: n})

        {:error,
         Error.new(
           :rate_limited,
           "The destination #{d.name} is over its limit of #{per_min(d)} items per minute. Lower the worker's " <>
             "head_sampling_rate, or raise items_per_min on the destination.",
           %{retry_after: retry}
         )}
    end
  end

  # the resend must not be charged twice
  defp unstored(%{items: 0}, _d), do: :ok
  defp unstored(%{items: n}, d), do: RateLimit.give_back({:cloudflare, d.id}, n, rate(d))

  defp rate(d), do: {max(div(per_min(d), 60), 1), per_min(d)}
  defp per_min(d), do: d.items_per_min || Cloudflare.setting(:cloudflare_items_per_min)

  defp stamp(entries, d) do
    source = if d.mode == :tail, do: "cloudflare:tail", else: "cloudflare"
    extra = %{source: source, integration_id: integration_bin(d.integration_id)}
    Enum.map(entries, fn {kind, columns} -> {kind, Map.merge(columns, extra)} end)
  end

  defp integration_bin(id) do
    case Ket.ID.decode(id, "int") do
      {:ok, bin} -> bin
      :error -> <<0::128>>
    end
  end

  defp keep?(_entry, ratio) when ratio >= 1, do: true
  defp keep?({:otel_span, %{status_code: @status_error}}, _ratio), do: true
  defp keep?({:otel_log, %{severity_number: n}}, _ratio) when n >= @severity_error, do: true
  # a log outside any trace is sampled on its own
  defp keep?({_, %{trace_id: ""}}, ratio), do: :rand.uniform() < ratio

  defp keep?({_, %{trace_id: trace_id}}, ratio) do
    <<h::32, _::binary>> = :crypto.hash(:sha256, trace_id)
    h / 0x100000000 < ratio
  end

  # --- mapping --------------------------------------------------------------------------------------------------------

  @doc """
  Cloudflare's attributes mapped onto Ket's (28 §4.3) in a decoded request, JSON or protobuf: spans and logs are
  regrouped into resources by service (`service_map`, `service.name`, the script's name, or the script of another
  item of the same invocation), the ray id of an invocation is copied to its other items, and an error outcome sets
  an unset span status. Everything else stays as sent.
  """
  @spec map(map(), Ket.Otel.signal(), Destination.t()) :: map()
  def map(msg, signal, d) do
    {res_key, scope_key, items_key} = keys(signal)

    groups =
      for r <- list(g(msg, res_key)),
          res = strings(g(g(r, :resource), :attributes)),
          s <- list(g(r, scope_key)),
          items = Enum.map(list(g(s, items_key)), &facts(&1, res)),
          do: {r, s, items}

    known = invocations(groups)

    resources =
      for {r, s, items} <- groups,
          {service, items} <- by_service(items, known, d) do
        %{
          :resource => resource(g(r, :resource), service, d),
          scope_key => [
            %{:scope => g(s, :scope), items_key => Enum.map(items, &item(&1, signal, known))}
          ]
        }
      end

    %{res_key => resources}
  end

  defp keys(:traces), do: {:resource_spans, :scope_spans, :spans}
  defp keys(:logs), do: {:resource_logs, :scope_logs, :log_records}

  defp facts(item, res) do
    attrs = strings(g(item, :attributes))
    get = fn k -> attrs[k] || res[k] end

    %{
      item: item,
      service: get.("service.name"),
      script: get.("cloudflare.script_name") || get.("faas.name"),
      invocation: get.("faas.invocation_id"),
      ray: get.("cloudflare.ray_id"),
      own_ray?: is_map_key(attrs, "cloudflare.ray_id"),
      outcome: get.("cloudflare.outcome")
    }
  end

  # the script and the ray id each invocation of the request names somewhere
  defp invocations(groups) do
    for {_r, _s, items} <- groups,
        %{invocation: id} = f when is_binary(id) <- items,
        reduce: %{} do
      acc ->
        Map.update(acc, id, Map.take(f, [:script, :ray]), fn k ->
          %{script: k.script || f.script, ray: k.ray || f.ray}
        end)
    end
  end

  # in the order the services appear
  defp by_service(items, known, d) do
    grouped = Enum.group_by(items, &service(&1, known, d))
    items |> Enum.map(&service(&1, known, d)) |> Enum.uniq() |> Enum.map(&{&1, grouped[&1]})
  end

  defp service(f, known, d) do
    script = f.script || (known[f.invocation] || %{})[:script]
    (script && d.service_map[script]) || f.service || script || @fallback_service
  end

  defp resource(r, service, d) do
    attrs = list(g(r, :attributes))
    has_account? = Enum.any?(attrs, &(g(&1, :key) == "cloud.account.id"))

    added =
      [{"service.name", service}, {"ket.cf.destination", d.id}] ++
        if(d.account_id && not has_account?, do: [{"cloud.account.id", d.account_id}], else: [])

    # first, so the env's attribute limit never cuts them
    %{
      attributes:
        Enum.map(added, &attr/1) ++ Enum.reject(attrs, &(g(&1, :key) == "service.name")),
      dropped_attributes_count: g(r, :dropped_attributes_count)
    }
  end

  defp item(f, signal, known) do
    ray = f.ray || (known[f.invocation] || %{})[:ray]

    item =
      if ray && not f.own_ray?,
        do:
          Map.put(f.item, :attributes, [
            attr({"cloudflare.ray_id", ray}) | list(g(f.item, :attributes))
          ]),
        else: f.item

    if signal == :traces and f.outcome in @error_outcomes, do: failed(item, f.outcome), else: item
  end

  # Cloudflare leaves the status unset on some failed invocations
  defp failed(span, outcome) do
    status = g(span, :status)

    if Decode.enum(:status, g(status, :code)) == 0 do
      message = g(status, :message)
      message = if message in [nil, ""], do: outcome, else: message
      Map.put(span, :status, %{code: @status_error, message: message})
    else
      span
    end
  end

  # both message shapes read an atom-keyed pair (`Ket.Otel.Normalize`)
  defp attr({key, value}), do: %{key: key, value: %{value: {:string_value, value}}}

  defp strings(attrs) do
    for a <- list(attrs), k = g(a, :key), v = string(g(a, :value)), into: %{}, do: {k, v}
  end

  defp string(%{value: {:string_value, s}}), do: present(s)
  defp string(%{"stringValue" => s}), do: present(s)
  defp string(%{"string_value" => s}), do: present(s)
  defp string(_), do: nil

  defp present(s) when is_binary(s) and s != "", do: s
  defp present(_), do: nil

  defp list(l) when is_list(l), do: l
  defp list(_), do: []
end
