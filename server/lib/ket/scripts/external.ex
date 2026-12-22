defmodule Ket.Scripts.External do
  @moduledoc """
  External script sources (12 §5, roadmap #233): a script with runtime `external` has no code. Its one source file,
  `ket.external.json`, names the hooks it handles and where they go: an integration install that provides
  `script_source` (n8n, Node-RED, Activepieces, Windmill, any HTTPS workflow).

      {
        "hooks": [
          {"id": "events.trigger.background:order_paid", "durable": true},
          {"id": "schedules.cron:nightly", "cron": "0 3 * * *", "timezone": "Europe/Rome"},
          {"id": "journeys.node:score", "node": {"name": "Score", "outputs": ["high", "low"]}}
        ],
        "external": {"integration": "n8n", "path": "ket/orders", "mode": "async", "timeout_ms": 10000, "pii": "masked"}
      }

  - `check/1` (`script_versions.create`, a git push) refuses unknown settings and every hook an external tool may not
    handle (`Ket.Scripts.HookCatalog.external/2`, reason `hook_not_external`); a version is `ready` at once.
    `check_deploy/2` checks the same again plus the install in the environment.
  - `invoke/2` is one attempt: `POST` signed with the install's secret (Standard Webhooks), PII masked unless the
    deployment holds `pii: "full"`, the ctx cut to `KET_EXTERNAL_HOOK_MAX_BYTES` with a single-use `ctx_url`. It
    answers in the shape `Ket.Scripts.Dispatch` reads from the JS runtime (`result`, `error`, one log line, one span)
    plus `:external` (`status`, `retry_after`) and `external_ref`.
  - Answers: async takes any 2xx and ignores the body (a job or execution id in it becomes `external_ref`); reply
    needs the hook's JSON result. A redirect is a failure, 429 is `rejected`, 429 and 503 honour `Retry-After` in
    durable retries, 410 pauses the deployments of the version in that environment and marks the integration
    `failing`. An install's own circuit breaker (all its scripts, per node) works next to the one per deployment
    and hook.
  - `test/2` (`scripts.test`): the same request with `ket-test: 1`, nothing recorded; the answer is shown whole.
  """

  alias Ket.{Error, Integrations}
  alias Ket.Integrations.ScriptSource
  alias Ket.Otel.Export
  alias Ket.Scripts.{Capabilities, Deployments, HookCatalog, Manifest, Script, Version}
  alias Ket.Scripts.Dispatch.{Breaker, Result}
  alias Ket.Scripts.External.{CtxLink, Payload}
  alias Ket.Scripts.Observe.{Redact, Writer}

  @file_name "ket.external.json"
  @fields ~w(name description hooks external)
  @external ~w(integration path url target mode timeout_ms pii)
  @hook ~w(id durable cron timezone catch_up node sample priority)
  @default_timeout_ms 10_000
  @excerpt 1_024
  # what a test shows of the answer; a reply result must fit in it too
  @max_response 65_536
  # a Retry-After past the durable backoff's own ceiling (03 §10.2) waits that long instead
  @max_retry_after_s 3_600

  @doc "The one source file of an external script."
  def file_name, do: @file_name

  @doc "Whether `version` runs outside Ket."
  @spec version?(Version.t()) :: boolean()
  def version?(%Version{manifest: %{"external" => %{}}}), do: true
  def version?(_version), do: false

  @doc "The handler target fields of external `version` (`Ket.Scripts.Deployments`)."
  @spec target(Version.t()) :: map()
  def target(%Version{manifest: %{"external" => ext}, number: n}),
    do: %{runtime: :external, external: ext, number: n}

  # --- the manifest --------------------------------------------------------------------------------------------------

  @doc """
  Checks a source (`%{"ket.external.json" => text}`): `{:ok, manifest, hook_rows, warnings}` like
  `Ket.Scripts.Manifest.check/1`, or `invalid_input` with `reason` and `diagnostics`.
  """
  @spec check(map() | nil) :: {:ok, map(), [map()], [map()]} | {:error, Error.t()}
  def check(files) do
    with {:ok, text} <- only_file(files),
         {:ok, raw} <- decode(text),
         :ok <- known(raw, @fields, ""),
         {:ok, ext} <- external(raw["external"]),
         {:ok, hooks} <- hooks(raw["hooks"], ext) do
      caps = if ext["pii"] == "full", do: %{"pii" => true}, else: %{}

      schedules =
        for %{"id" => id, "cron" => cron} = h <- raw["hooks"],
            "schedules.cron" <> _ = id <- [id],
            do: %{"name" => key(id), "cron" => cron, "tz" => h["timezone"]}

      case Manifest.check(%{"hooks" => hooks, "capabilities" => caps, "schedules" => schedules}) do
        {:ok, m, rows, warnings} -> {:ok, Map.put(m, "external", ext), rows, warnings}
        {:error, [d | _] = diags} -> invalid(located(d), "invalid_manifest", diags)
      end
    end
  end

  defp key(id), do: id |> String.split(":", parts: 2) |> List.last()

  defp located(%{"hook" => id, "message" => m}), do: "#{id}: #{m}"
  defp located(%{"message" => m}), do: m

  defp only_file(%{@file_name => text} = files) when is_binary(text) do
    # script.json is the directory's name and runtime for git (03 §21.3)
    case Map.keys(files) -- [@file_name, "script.json"] do
      [] -> {:ok, text}
      [f | _] -> invalid("an external script has only #{@file_name}; remove #{f}")
    end
  end

  defp only_file(_), do: invalid("an external script needs the file #{@file_name}")

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> invalid("#{@file_name} is not a JSON object")
    end
  end

  defp known(map, fields, at) do
    case Map.keys(map) -- fields do
      [] -> :ok
      [k | _] -> invalid("unknown setting #{at}#{k}; use #{Enum.join(fields, ", ")}")
    end
  end

  defp external(%{} = e) do
    e = Map.reject(e, fn {_, v} -> v in [nil, ""] end)
    mode = e["mode"] || "async"
    max = max_timeout_ms()
    timeout = e["timeout_ms"] || min(@default_timeout_ms, max)

    # each rule with what to say when it is broken
    rules = [
      {is_binary(e["integration"]),
       "external.integration is required: the name of the integration to call"},
      {mode in ["async", "reply"], "external.mode must be async or reply"},
      {is_integer(timeout) and timeout in 100..max, "external.timeout_ms must be 100..#{max}"},
      {Map.get(e, "pii", "masked") in ["masked", "full"], "external.pii must be masked or full"},
      {Map.get(e, "target", "script") in ScriptSource.targets(),
       "external.target must be one of #{Enum.join(ScriptSource.targets(), ", ")}"},
      {address?(e["path"]) and address?(e["url"]),
       "external.path and external.url are strings of at most 2048 bytes"},
      {is_nil(e["path"]) or is_nil(e["url"]), "give external.path or external.url, not both"}
    ]

    with :ok <- known(e, @external, "external.") do
      case List.keyfind(rules, false, 0) do
        {false, message} ->
          invalid(message)

        nil ->
          e = Map.put_new(e, "pii", "masked")
          {:ok, Map.merge(e, %{"mode" => mode, "timeout_ms" => timeout})}
      end
    end
  end

  defp external(_),
    do: invalid("external is required: {integration, path, mode, timeout_ms, pii}")

  defp address?(v), do: is_nil(v) or (is_binary(v) and byte_size(v) <= 2048)

  defp hooks([_ | _] = list, ext) do
    Enum.reduce_while(list, {:ok, []}, fn h, {:ok, acc} ->
      case hook(h, ext) do
        {:ok, raw} -> {:cont, {:ok, acc ++ [raw]}}
        error -> {:halt, error}
      end
    end)
  end

  defp hooks(_, _ext), do: invalid("hooks needs at least one {id}")

  defp hook(%{"id" => id} = h, ext) when is_binary(id) do
    with :ok <- known(h, @hook, "hooks[#{id}]."),
         :ok <- eligible(id, ext["mode"]),
         :ok <- cron(id, h),
         :ok <- execution(id, h["node"]) do
      node = if is_map(h["node"]), do: Map.put(h["node"], "timeoutMs", ext["timeout_ms"])

      options =
        %{
          "timeoutMs" => ext["timeout_ms"],
          "durable" => h["durable"],
          "catchUp" => h["catch_up"],
          "node" => node,
          "sample" => h["sample"],
          "priority" => h["priority"]
        }
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      {:ok, %{"id" => id, "options" => options}}
    end
  end

  defp hook(_h, _ext), do: invalid("a hook needs a string id")

  defp cron("schedules.cron" <> _ = id, h) do
    if is_binary(h["cron"]), do: :ok, else: invalid("#{id} needs a cron expression")
  end

  defp cron(id, %{"cron" => c}) when not is_nil(c),
    do: invalid("#{id}: cron is only for schedules.cron:<name>")

  defp cron(_id, _h), do: :ok

  # a sync node holds the journey step's transaction; a network call belongs in a durable one (05 §11.1.1)
  defp execution(id, %{"execution" => "sync"}),
    do: refused(id, "#{id}: an external node runs with execution durable")

  defp execution(_id, _node), do: :ok

  @doc "`:ok` when an external tool may handle `hook_id` in `mode`, else `invalid_input` (`hook_not_external`)."
  @spec eligible(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def eligible(hook_id, mode) do
    with {:ok, %{family: fam, variant: variant}} <- HookCatalog.parse_id(hook_id),
         {:ok, family} <- HookCatalog.family(fam) do
      case {HookCatalog.external(family, variant), mode} do
        {:async, "async"} ->
          :ok

        {:reply, "reply"} ->
          :ok

        {:async, _} ->
          refused(hook_id, "#{hook_id} has no result: use mode async")

        {:reply, _} ->
          refused(hook_id, "#{hook_id} needs the workflow's answer: use mode reply")

        {nil, _} ->
          refused(hook_id, "#{hook_id} cannot run outside Ket: #{why(family, variant)}")
      end
    end
  end

  defp why(%{no_background: false} = f, :sync),
    do:
      "a request or an insert waits for it. Use #{f.id}.background#{if f.keyed?, do: ":<key>"} instead"

  defp why(_family, _variant), do: "its result changes data. Handle it in a JS script"

  defp refused(hook, message), do: invalid(message, "hook_not_external", [], %{hook: hook})

  defp invalid(message, reason \\ "invalid_external", diagnostics \\ [], extra \\ %{}) do
    diagnostics =
      if diagnostics == [],
        do: [%{"source" => "manifest", "severity" => "error", "message" => message}],
        else: diagnostics

    {:error,
     Error.new(
       :invalid_input,
       message,
       Map.merge(%{reason: reason, diagnostics: diagnostics}, extra)
     )}
  end

  @doc """
  The deploy check of external `version` in environment `t` (`org_id`, `project_id`, `env_id`): its hooks are still
  eligible and its integration is enabled there, provides `script_source` and has a valid address for the version.
  """
  @spec check_deploy(map(), Version.t()) :: :ok | {:error, Error.t()}
  def check_deploy(t, %Version{manifest: %{"external" => ext} = m}) do
    with :ok <- all_eligible(m["hooks"], ext["mode"]),
         {:ok, inst} <- install(t, ext),
         {:ok, _} <- endpoint(inst, ext, []),
         do: :ok
  end

  def check_deploy(_t, _version), do: :ok

  defp all_eligible(hooks, mode),
    do: Enum.find_value(hooks || [], :ok, &with(:ok <- eligible(&1["id"], mode), do: nil))

  defp install(t, %{"integration" => name}) do
    case Integrations.resolve(Map.take(t, [:org_id, :project_id, :env_id]), name) do
      {:ok, %{provides: provides} = inst} ->
        if "script_source" in provides and inst.kind in ScriptSource.kinds(),
          do: {:ok, inst},
          else:
            {:error,
             Error.new(
               :invalid_input,
               "integration #{name} (#{inst.kind}) cannot run scripts: turn on its script source capability",
               %{reason: "not_script_source"}
             )}

      {:error, %Error{code: :not_found}} ->
        {:error,
         Error.new(
           :invalid_input,
           "there is no integration named #{name} in this environment: add it under Integrations",
           %{reason: "integration_not_found"}
         )}

      error ->
        error
    end
  end

  defp endpoint(inst, ext, opts) do
    case ScriptSource.endpoint(inst, ext, [mode: ext["mode"]] ++ opts) do
      {:ok, _} = ok -> ok
      {:error, m} -> {:error, Error.new(:invalid_input, m, %{reason: "invalid_external"})}
    end
  end

  @doc "The `webhook-id` of the delivery with idempotency key `key`: the same `inv_` id for each of its attempts."
  @spec delivery_id(String.t()) :: String.t()
  def delivery_id(key) do
    <<id::binary-16, _::binary>> = :crypto.hash(:sha256, key)
    Ket.ID.encode("inv", id)
  end

  # --- one attempt --------------------------------------------------------------------------------------------------

  @doc """
  Sends one invocation to `t`'s tool. `call`: `org_id`, `project_id`, `env_id`, `hook`, `family`, `variant`,
  `result_schema`, `script`, `script_id`, `trigger`, `inv`, `delivery` (the `webhook-id`, stable across retries),
  `deadline_ms`. The answer is described in the moduledoc.
  """
  @spec invoke(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def invoke(%{external: ext} = t, call) do
    with {:ok, ctx} <- json(call.ctx),
         {:ok, inst} <- install(call, ext),
         {:ok, to} <- endpoint(inst, ext, []) do
      if Breaker.allow?({:integration, inst.id}),
        do: {:ok, deliver(to, inst, t, Map.merge(call, %{ctx: ctx, test: false}))},
        else:
          {:ok, %{:external => %{status: :circuit_open, retry_after: nil}, "error" => open(inst)}}
    end
  end

  defp deliver(to, inst, t, call) do
    sent = send_hook(to, inst, t, call)
    # a wrong route or answer says nothing about the tool itself
    Breaker.record({:integration, inst.id}, if(reached?(sent), do: :ok, else: sent.status))
    reported(sent, inst, t, call)
    response(sent)
  end

  # the tool answered something other than "try later" or "I am broken"
  defp reached?(%{http_status: s}), do: s in 200..499 and s != 429

  defp open(inst),
    do: %{
      "name" => "circuit_open",
      "message" => "#{inst.name} failed several times in a row; calls are paused for 30 s"
    }

  # the hook's ctx as JSON would carry it: string keys, no structs
  defp json(ctx) do
    case Jason.encode(ctx) do
      {:ok, text} -> {:ok, Jason.decode!(text)}
      {:error, _} -> {:error, Error.new(:invalid_input, "the hook ctx is not JSON")}
    end
  end

  defp send_hook(to, inst, t, call) do
    ext = t.external
    uri = URI.parse(to.url)
    ts = System.os_time(:second)
    body = body(t, call, ts)

    span =
      Ket.Trace.start_span(
        "ket.external_hook",
        %{
          "http.request.method" => "POST",
          "server.address" => uri.host,
          "ket.integration" => inst.name
        },
        :client
      )

    headers =
      [
        {"content-type", "application/json"},
        {"accept", "application/json"},
        {"user-agent", "Ket-Hooks/1"},
        {"webhook-id", call.delivery},
        {"webhook-timestamp", to_string(ts)},
        {"webhook-signature",
         ScriptSource.signature(inst.credentials, call.delivery, to_string(ts), body)},
        {"traceparent", traceparent(call.inv)},
        {"ket-hook", call.hook},
        {"ket-env", call.env_id}
      ] ++ if(call.test, do: [{"ket-test", "1"}], else: []) ++ to.headers

    t0 = System.monotonic_time(:microsecond)

    answer =
      ScriptSource.post(to.url, headers, body,
        timeout: min(call.deadline_ms, ext["timeout_ms"]),
        max_body: @max_response
      )

    us = System.monotonic_time(:microsecond) - t0
    out = answer |> classify(ext["mode"], call) |> advise(inst)

    Ket.Trace.end_span(
      span,
      Map.merge(
        %{"http.response.status_code" => out.http_status},
        if(out.status == :ok, do: %{}, else: %{error: out.name})
      )
    )

    Map.merge(out, %{
      wall_us: us,
      # no query: it may carry a token of the workflow
      url: URI.to_string(%{uri | query: nil}),
      host: uri.host,
      at: System.os_time(:millisecond),
      excerpt: excerpt(out.body, inst.credentials),
      request_bytes: byte_size(body)
    })
  end

  # the caller's trace, else the one the invocation is exported under (12 §6.3)
  defp traceparent(inv) do
    Ket.Trace.traceparent() ||
      with {trace, span} <- Export.span_ref("script_invocation", inv, nil) do
        "00-" <>
          Base.encode16(trace, case: :lower) <> "-" <> Base.encode16(span, case: :lower) <> "-01"
      end
  end

  defp body(t, call, ts) do
    ctx =
      if full_pii?(t),
        do: call.ctx,
        else: Payload.mask(call.ctx, Writer.pii_keys(call.project_id))

    data = %{
      invocation_id: call.inv,
      attempt: get_in(call.ctx, ["invocation", "attempt"]) || 1,
      hook: call.hook,
      org: call.org_id,
      project: call.project_id,
      env: call.env_id,
      script: %{slug: call.script, version: t[:number]},
      trigger_id: to_string(call.trigger || ""),
      test: call.test,
      ctx: ctx,
      ctx_truncated: false,
      ctx_url: nil
    }

    envelope = %{
      type: "ket.hook.invoke",
      timestamp: DateTime.to_iso8601(DateTime.from_unix!(ts)),
      data: data
    }

    text = Jason.encode!(envelope)
    max = boot(:external_hook_max_bytes, 262_144)

    if byte_size(text) <= max do
      text
    else
      full = Jason.encode!(ctx)
      url = CtxLink.create(call, full)
      # the envelope without the ctx, and room for the URL
      room = max - (byte_size(text) - byte_size(full)) - byte_size(url || "") - 16
      data = %{data | ctx: Payload.fit(ctx, room), ctx_truncated: true, ctx_url: url}
      Jason.encode!(%{envelope | data: data})
    end
  end

  # `pii: "full"` counts only once the deployment was granted it (`pii: true`, a scripts:grant escalation)
  defp full_pii?(%{external: %{"pii" => "full"}, capabilities: caps}),
    do: "pii:read" in (caps || [])

  defp full_pii?(_t), do: false

  @doc "The whole ctx behind a delivery's `ctx_url`, once (`KetWeb.ScriptCtx`)."
  @spec take_ctx(String.t()) :: {:ok, binary()} | :error
  defdelegate take_ctx(token), to: CtxLink, as: :take

  @doc "Deletes expired `ctx_url` links (hourly, `Ket.Scripts.Jobs.PruneCtxLinks`)."
  defdelegate prune_ctx_links, to: CtxLink, as: :prune

  # --- the answer ---------------------------------------------------------------------------------------------------

  defp classify({:ok, %{status: s, body: b, headers: hs}}, mode, call) do
    # a header may hold any bytes, and these end up in JSON
    hs = Enum.map(hs, fn {k, v} -> {k, String.replace_invalid(v)} end)

    base = %{
      http_status: s,
      headers: hs,
      body: b,
      result: nil,
      ref: nil,
      retry_after: nil,
      gone: false,
      name: "status_#{s}"
    }

    if s in 200..299 and mode == "reply",
      do: reply(base, call.result_schema),
      else: Map.merge(base, answered(s, hs, b))
  end

  defp classify({:error, reason}, _mode, _call) do
    {status, name, message} = transport(reason)

    %{
      http_status: nil,
      headers: [],
      body: "",
      result: nil,
      ref: nil,
      retry_after: nil,
      gone: false,
      status: status,
      name: name,
      message: message
    }
  end

  defp answered(s, headers, body) when s in 200..299,
    do: %{status: :ok, ref: ref(headers, body)}

  defp answered(s, _headers, _body) when s in 300..399,
    do: %{status: :error, message: "the address redirects; use its final URL"}

  # Activepieces' answer when a synchronous flow is not done in time (older versions: an empty 204)
  defp answered(408, _headers, _body), do: no_answer()
  defp answered(410, _headers, _body), do: %{status: :error, gone: true}
  defp answered(429, headers, _body), do: %{status: :rejected, retry_after: retry_after(headers)}
  defp answered(503, headers, _body), do: %{status: :error, retry_after: retry_after(headers)}
  defp answered(_status, _headers, _body), do: %{status: :error}

  # what to do about the usual refusals; the tool's own words follow it
  defp advise(%{http_status: 404} = out, %{kind: "n8n"}),
    do:
      Map.put(
        out,
        :message,
        "no workflow listens at this address; activate it and check its path (the test URL works only while the " <>
          "n8n editor listens)"
      )

  defp advise(%{http_status: 404} = out, _inst),
    do:
      Map.put(
        out,
        :message,
        "no workflow at this address; turn it on and check its path or URL in the script"
      )

  defp advise(%{http_status: s} = out, inst) when s in [401, 403],
    do:
      Map.put(
        out,
        :message,
        "the tool refused the credentials; check those of the #{inst.name} integration under Settings → Integrations"
      )

  defp advise(out, _inst), do: out

  defp no_answer, do: %{status: :timeout, message: "the workflow sent no answer"}

  defp reply(%{http_status: 204} = base, _schema), do: Map.merge(base, no_answer())

  defp reply(base, schema) do
    case Jason.decode(base.body) do
      {:ok, result} when result != nil ->
        if Result.valid?(schema, result),
          do: Map.merge(base, %{status: :ok, result: result, ref: ref(base.headers, nil)}),
          else: invalid_result(base)

      _ ->
        invalid_result(base)
    end
  end

  defp invalid_result(base),
    do: Map.merge(base, %{status: :invalid_result, name: "invalid_result"})

  defp transport(:timeout), do: {:timeout, "timeout", "no answer in time"}
  defp transport(%{reason: :timeout}), do: {:timeout, "timeout", "no answer in time"}
  defp transport({:blocked, r}), do: {:error, "connect", "blocked target (#{r})"}
  defp transport(:nxdomain), do: {:error, "connect", "the host name does not resolve"}
  defp transport(%{reason: {:tls_alert, _}}), do: {:error, "tls", "the TLS handshake failed"}
  defp transport(%{reason: r}) when is_atom(r), do: {:error, "connect", to_string(r)}
  defp transport(r) when is_atom(r), do: {:error, "connect", to_string(r)}
  defp transport(_), do: {:error, "connect", "the request failed"}

  # the tool's own id of the run it started: a header, a known key of a JSON answer, or a bare id (Windmill)
  @ref_headers ~w(x-n8n-execution-id x-execution-id x-run-id)
  @ref_keys ~w(executionId execution_id runId run_id jobId job_id id)

  defp ref(headers, body) do
    header(headers, @ref_headers) ||
      with text when is_binary(text) <- body do
        case Jason.decode(text) do
          {:ok, %{} = m} -> Enum.find_value(@ref_keys, &ref_value(m[&1]))
          {:ok, v} -> ref_value(v)
          _ -> ref_value(String.trim(text))
        end
      end
  end

  defp ref_value(v) when is_integer(v), do: Integer.to_string(v)

  defp ref_value(v) when is_binary(v),
    do: if(v =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._:\-]{5,127}\z/, do: v)

  defp ref_value(_), do: nil

  defp header(headers, names) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) in names, do: v end)
  end

  defp retry_after(headers) do
    v = header(headers, ["retry-after"])

    s =
      case Integer.parse(v || "") do
        {n, ""} -> n
        _ -> v && http_date(v)
      end

    if s, do: s |> max(0) |> min(@max_retry_after_s)
  end

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # RFC 9110 IMF-fixdate: `Sun, 06 Nov 1994 08:49:37 GMT`, as the seconds from now
  defp http_date(v) do
    with [_, d, mon, y, time] <-
           Regex.run(~r/\A\w{3}, (\d\d) (\w{3}) (\d{4}) (\d\d:\d\d:\d\d) GMT\z/, v),
         i when is_integer(i) <- Enum.find_index(@months, &(&1 == mon)),
         month = i |> Kernel.+(1) |> to_string() |> String.pad_leading(2, "0"),
         {:ok, at, _} <- DateTime.from_iso8601("#{y}-#{month}-#{d}T#{time}Z") do
      DateTime.diff(at, DateTime.utc_now())
    else
      _ -> nil
    end
  end

  # the first KiB of the answer, without what it may echo of the credentials
  defp excerpt(body, credentials) do
    if String.valid?(body) or String.valid?(binary_part(body, 0, min(byte_size(body), 4))),
      do:
        body
        # a Latin-1 error page of a proxy, or a text cut at the size limit
        |> String.replace_invalid()
        |> String.slice(0, @excerpt)
        |> String.replace(<<0>>, "")
        |> Integrations.mask_credentials(credentials)
        |> Redact.scrub(),
      else: "(#{byte_size(body)} bytes, not text)"
  end

  # the map `Ket.Scripts.Dispatch` and `Ket.Scripts.Observe` read, as from the JS runtime
  defp response(sent) do
    base = %{
      :external => %{status: sent.status, retry_after: sent.retry_after},
      "external_ref" => sent.ref,
      "effects" => [],
      "logs" => [log(sent)],
      "spans" => [span(sent)]
    }

    if sent.status == :ok,
      do: Map.put(base, "result", sent.result),
      else: Map.put(base, "error", error(sent))
  end

  defp error(sent) do
    message = Enum.join(Enum.reject([sent[:message], sent.excerpt], &(&1 in [nil, ""])), ": ")
    %{"name" => sent.name, "message" => message}
  end

  defp log(sent) do
    ms = div(sent.wall_us, 1_000)

    %{
      "ts" => sent.at,
      "lvl" => if(sent.status == :ok, do: "info", else: "error"),
      "msg" => "POST #{sent.url} #{sent.http_status || sent.name} #{ms} ms",
      "attrs" => %{
        method: "POST",
        url: sent.url,
        status: sent.http_status,
        duration_ms: ms,
        response: sent.excerpt
      }
    }
  end

  # exported as the invocation's client span (`Ket.Otel.Export.Build`); not a bridge call
  defp span(sent) do
    %{
      "kind" => "external",
      "name" => "ket.external_hook",
      "start_offset_us" => 0,
      "dur_us" => sent.wall_us,
      "status" => if(sent.status == :ok, do: "ok", else: sent.name),
      "attributes" => %{
        "http.request.method" => "POST",
        "server.address" => sent.host,
        "http.response.status_code" => sent.http_status
      }
    }
  end

  # the install's own status, and a route the tool says is gone for good
  defp reported(%{status: status} = sent, inst, t, call) do
    cond do
      sent.gone ->
        why = "410 Gone: #{sent.url} no longer exists"
        Integrations.report(inst.id, {:error, why}, fatal: true)
        Deployments.pause_version(call.env_id, t.scv_id, why)

      status == :ok ->
        Integrations.report(inst.id, :ok)

      # refused credentials, a server error or no answer; a missing route or a busy tool is not the install's fault
      sent.http_status in [401, 403] or (not reached?(sent) and status != :rejected) ->
        Integrations.report(inst.id, {:error, "#{sent.name}: #{error(sent)["message"]}"})

      true ->
        :ok
    end
  end

  # --- tests --------------------------------------------------------------------------------------------------------

  @doc """
  One test run of external `version` (`scripts.test`): the request of `invoke/2` with `ket-test: 1`; with
  `test_url: true` n8n's test webhook. Nothing is recorded and no breaker or status changes. `job`: `target`
  (`org_id`, `project_id`, `env_id`), `script`, `hook`, `ctx`, `tgt` (`Ket.Scripts.Replay`), `mask` (the caller has
  no `pii:read`).
  """
  @spec test(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def test(%{tgt: %{external: ext} = t} = job, opts \\ %{}) do
    inv = Ket.ID.generate("inv")

    # a version nobody granted `pii: "full"` in this environment still shows the author what it would send, when the
    # author may read PII himself
    caps = if job.mask, do: [], else: ["pii:read" | t[:capabilities] || []]
    t = Map.put(t, :capabilities, caps)

    with :ok <- eligible(job.hook, ext["mode"]),
         {:ok, inst} <- install(job.target, ext),
         {:ok, to} <- endpoint(inst, ext, test_url: opts[:test_url] == true) do
      sent =
        send_hook(
          to,
          inst,
          t,
          Map.merge(job.target, %{
            hook: job.hook,
            result_schema: job.variant.result_schema,
            script: t[:script],
            trigger: "test:" <> inv,
            ctx: job.ctx,
            inv: inv,
            delivery: inv,
            deadline_ms: ext["timeout_ms"],
            test: true
          })
        )

      {:ok,
       %{
         inv_id: inv,
         hook: job.hook,
         version_key: t.version_key,
         script: t[:script],
         mode: ext["mode"],
         status: to_string(sent.status),
         result: sent.result,
         effects: [],
         would_do: [],
         logs: [log(sent)],
         spans: [],
         error:
           if(sent.status != :ok,
             do: %{name: sent.name, message: error(sent)["message"]}
           ),
         wall_us: sent.wall_us,
         response: %{
           url: sent.url,
           status: sent.http_status,
           headers: headers(sent.headers, inst.credentials),
           body: shown(sent.body, inst.credentials),
           external_ref: sent.ref,
           request_bytes: sent.request_bytes
         }
       }}
    end
  end

  # the names a tool may set a session or its own token with are not shown
  defp headers(list, credentials) do
    for {k, v} <- list,
        k = String.downcase(k),
        k not in ["set-cookie", "authorization"],
        into: %{},
        do: {k, v |> Integrations.mask_credentials(credentials) |> Redact.scrub()}
  end

  defp shown(body, credentials) do
    if String.valid?(body),
      do: body |> Integrations.mask_credentials(credentials) |> Redact.scrub(),
      else: "(#{byte_size(body)} bytes, not text)"
  end

  @doc "Loads the external version `scv` of project `project_id` for a test before its deploy, or nil."
  @spec undeployed(String.t(), String.t()) :: map() | nil
  def undeployed(project_id, scv) do
    import Ecto.Query, only: [from: 2]

    with {:ok, _} <- Ket.ID.decode(scv, "scv"),
         {%Version{} = v, slug} <-
           Ket.Repo.one(
             from(v in Version,
               join: s in Script,
               on: s.id == v.script_id,
               where: v.id == ^scv and v.project_id == ^project_id and v.status == :ready,
               select: {v, s.slug}
             )
           ),
         true <- version?(v) do
      Map.merge(target(v), %{
        version_key: v.id,
        scv_id: v.id,
        script: slug,
        script_id: v.script_id,
        capabilities: Capabilities.grants(v.manifest["capabilities"]),
        hooks: Enum.map(v.manifest["hooks"], & &1["id"]),
        undeployed: true
      })
    else
      _ -> nil
    end
  end

  # --- settings -----------------------------------------------------------------------------------------------------

  @doc "The longest `timeout_ms` a version may ask for (`KET_EXTERNAL_HOOK_MAX_TIMEOUT_MS`, 30 s)."
  def max_timeout_ms, do: boot(:external_hook_max_timeout_ms, 30_000)

  defp boot(key, default), do: Application.get_env(:ket, :boot, [])[key] || default
end
