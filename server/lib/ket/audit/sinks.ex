defmodule Ket.Audit.Sinks do
  @moduledoc """
  Audit log streaming (06 §5.9, `audit_sinks`): every entry of the org, in `(inserted_at, id)` order from a
  per-sink cursor, as each entry's canonical JSON (`Ket.Audit.Checkpoint.canonical/1`, so a receiver can recompute
  the checkpoint roots). Kinds:

    * `webhook`: `POST <url>` of `{"type": "audit.entries", "org_id", "entries": [...]}` (up to 500 per request),
      signed Standard Webhooks style: `webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64
      HMAC-SHA256(secret, "<id>.<timestamp>.<body>")>`.
    * `syslog`: one RFC 5424 message per entry (`<PRI>1 <time> <host> ket - audit - <json>`, facility from the
      config, severity notice) over `tls` (the default, verified against the OS CA store), `tcp` (RFC 6587 octet
      counting, clear text) or `udp` (clear text).
    * `s3`: S3-compatible (AWS, MinIO, R2…), SigV4 PUT of JSONL objects
      `<prefix>/<org_id>/<yyyy>/<mm>/<dd>/<HH>-<first entry id>.jsonl`, one completed UTC hour per object (up to
      10,000 entries each).

  Delivery is the `Ket.Audit.Jobs.Deliver` job (queue `webhooks`, every minute). Entries are sent once they are a
  minute old (a transaction committing late never lands behind the cursor); a failure stops that sink until the
  next run and is kept in `last_error`/`failures`. Sinks with `publish_checkpoints` also get each daily checkpoint
  (`audit.checkpoint` webhook, a `checkpoint` syslog message, `<prefix>/<org_id>/checkpoints/<day>.json`), sent by
  the same job from a per-sink `checkpoint_day` marker so a failed publish is retried (`publish_checkpoints/1`). Sink
  hosts are an admin setting: private and loopback addresses are allowed (like connectors).
  """
  import Ecto.Query

  alias Ket.Audit.{Checkpoint, Entry, Sink}
  alias Ket.{Error, Repo}
  alias Ket.Repo.Page
  alias Ket.Vault.KMS

  require Logger

  @batch 500
  @s3_batch 10_000
  @max_batches 20
  @lag_s 60
  @timeout 10_000
  @max_days 400

  # --- CRUD ----------------------------------------------------------------------------------------------------

  @doc "The live sinks of `org_id`, oldest first, `limit`/`after` paged."
  @spec list(String.t(), pos_integer() | nil, String.t() | nil) ::
          {:ok, {[Sink.t()], String.t() | nil}} | {:error, Error.t()}
  def list(org_id, limit, cursor),
    do: Page.query(live(org_id), [asc: :inserted_at, asc: :id], limit, cursor)

  defp live(org_id), do: from(s in Sink, where: s.org_id == ^org_id and is_nil(s.deleted_at))

  @spec get(String.t(), String.t()) :: {:ok, Sink.t()} | {:error, Error.t()}
  def get(org_id, id) do
    case Ket.ID.decode(id, "asi") != :error &&
           Repo.one(from s in live(org_id), where: s.id == ^id) do
      %Sink{} = s -> {:ok, s}
      _ -> {:error, Error.new(:not_found, "no such audit sink")}
    end
  end

  @doc """
  Creates a sink. Attrs: `name`, `kind`, `config`, `secret` (webhook HMAC key or S3 secret access key, required
  for those kinds), `enabled`, `publish_checkpoints`, `backfill` (true: stream the org's whole log, else only
  entries from now on).
  """
  @spec create(String.t(), map()) :: {:ok, Sink.t()} | {:error, Error.t()}
  def create(org_id, attrs) do
    id = Ket.ID.generate("asi")
    kind = to_string(attrs[:kind])

    with {:ok, config} <- config(kind, attrs[:config] || %{}),
         :ok <- need_secret(kind, attrs[:secret]),
         {:ok, secret, kid} <- seal(id, attrs[:secret]) do
      now = DateTime.utc_now()

      %Sink{
        id: id,
        org_id: org_id,
        name: attrs[:name],
        kind: String.to_existing_atom(kind),
        config: config,
        secret: secret,
        secret_kid: kid,
        enabled: Map.get(attrs, :enabled, true) != false,
        publish_checkpoints: attrs[:publish_checkpoints] == true,
        cursor_at: if(attrs[:backfill] == true, do: nil, else: now)
      }
      |> insert()
    end
  end

  defp insert(sink) do
    case Repo.insert(sink) do
      {:ok, s} -> {:ok, s}
      {:error, cs} -> {:error, Error.from_changeset(cs)}
    end
  end

  defp need_secret(kind, secret) when kind in ["webhook", "s3"] and not is_binary(secret),
    do: {:error, Error.new(:invalid_input, "a #{kind} sink needs a secret")}

  defp need_secret(_kind, _secret), do: :ok

  defp seal(_id, nil), do: {:ok, nil, nil}

  defp seal(id, secret) when is_binary(secret) and byte_size(secret) in 16..512 do
    case Ket.Vault.encrypt(secret, aad(id)) do
      {:ok, ct, kid} ->
        {:ok, ct, kid}

      {:error, _} ->
        {:error, Error.new(:unavailable, "no encryption key configured (KET_ENCRYPTION_KEYS)")}
    end
  end

  defp seal(_id, _secret),
    do: {:error, Error.new(:invalid_input, "secret must be 16 to 512 characters")}

  defp aad(id), do: "ket-audit-sink:" <> id

  @doc """
  Updates `name`, `config` (replaced whole, checked for the sink's kind), `secret` (rotated), `enabled` (enabling a
  sink clears its failures) or `publish_checkpoints`. Returns `{old, new}`.
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, {Sink.t(), Sink.t()}} | {:error, Error.t()}
  def update(org_id, id, attrs) do
    with {:ok, s} <- get(org_id, id),
         {:ok, config} <-
           if(attrs[:config],
             do: config(to_string(s.kind), attrs[:config]),
             else: {:ok, s.config}
           ),
         {:ok, secret, kid} <-
           if(attrs[:secret], do: seal(id, attrs[:secret]), else: {:ok, s.secret, s.secret_kid}) do
      changes =
        attrs
        |> Map.take([:name, :enabled, :publish_checkpoints])
        |> Map.reject(fn {_, v} -> is_nil(v) end)
        |> Map.merge(%{config: config, secret: secret, secret_kid: kid})
        |> Map.merge(if attrs[:enabled] == true, do: %{failures: 0, last_error: nil}, else: %{})

      case s |> Ecto.Changeset.change(changes) |> Repo.update() do
        {:ok, new} -> {:ok, {s, new}}
        {:error, cs} -> {:error, Error.from_changeset(cs)}
      end
    end
  end

  @doc "Soft-deletes a sink: nothing more is sent to it."
  @spec delete(String.t(), String.t()) :: {:ok, Sink.t()} | {:error, Error.t()}
  def delete(org_id, id) do
    with {:ok, s} <- get(org_id, id) do
      s |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(), enabled: false) |> Repo.update()
    end
  end

  # --- config --------------------------------------------------------------------------------------------------

  @doc false
  def config("webhook", c),
    do: with({:ok, url} <- url(opt(c, :url, nil)), do: {:ok, %{"url" => url}})

  def config("syslog", c) do
    v = %{
      "host" => opt(c, :host, nil),
      "port" => opt(c, :port, 514),
      "protocol" => opt(c, :protocol, "tls"),
      "facility" => opt(c, :facility, 13)
    }

    check(v, [
      {matches?(v["host"], ~r/\A[A-Za-z0-9.:\[\]-]{1,253}\z/),
       "syslog host must be a host name or address"},
      {int_in?(v["port"], 1..65_535), "syslog port must be 1..65535"},
      {v["protocol"] in ["tcp", "tls", "udp"], "syslog protocol must be tcp, tls or udp"},
      {int_in?(v["facility"], 0..23), "syslog facility must be 0..23"}
    ])
  end

  def config("s3", c) do
    with {:ok, url} <- url(opt(c, :url, nil)) do
      v = %{
        "url" => String.trim_trailing(url, "/"),
        "prefix" => opt(c, :prefix, "ket-audit"),
        "region" => opt(c, :region, "us-east-1"),
        "access_key_id" => opt(c, :access_key_id, nil)
      }

      check(v, [
        {matches?(v["prefix"], ~r{\A[A-Za-z0-9_.=-]+(/[A-Za-z0-9_.=-]+)*\z}),
         "s3 prefix must be path segments of [A-Za-z0-9_.=-]"},
        {matches?(v["region"], ~r/\A[a-z0-9-]{1,32}\z/), "s3 region is not valid"},
        {matches?(v["access_key_id"], ~r/\A\S{1,128}\z/), "s3 access_key_id is required"}
      ])
    end
  end

  def config(_kind, _c), do: invalid("kind must be webhook, syslog or s3")

  # config maps arrive with string keys (REST) or atom keys (Elixir callers)
  defp opt(c, key, default), do: Map.get(c, Atom.to_string(key)) || Map.get(c, key) || default

  defp matches?(v, re), do: is_binary(v) and v =~ re
  defp int_in?(v, range), do: is_integer(v) and v in range

  defp check(v, checks) do
    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, v}
      {_, msg} -> invalid(msg)
    end
  end

  defp url(u) when is_binary(u) do
    case URI.parse(u) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, u}

      _ ->
        invalid("url must be an http(s) URL")
    end
  end

  defp url(_), do: invalid("url is required")

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}

  # --- delivery ------------------------------------------------------------------------------------------------

  @doc "Delivers pending entries to every enabled sink. Opts: `now` (tests). Returns `%{sink_id => result}`."
  @spec deliver_all(keyword()) :: map()
  def deliver_all(opts \\ []) do
    for s <- Repo.all(from s in Sink, where: s.enabled and is_nil(s.deleted_at)), into: %{} do
      {s.id, deliver(s, opts)}
    end
  end

  @doc "Delivers one sink's pending entries (up to #{@max_batches} batches): `{:ok, sent}` or `{:error, reason}`."
  @spec deliver(Sink.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, String.t()}
  def deliver(%Sink{} = s, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    cutoff = cutoff(s, DateTime.add(now, -@lag_s, :second))

    with {:ok, sent} <- batches(s, cutoff, 0, @max_batches),
         :ok <-
           if(s.publish_checkpoints, do: publish_checkpoints(Repo.get!(Sink, s.id)), else: :ok),
         do: {:ok, sent}
  end

  # S3 objects hold whole hours: only hours that are over
  defp cutoff(%{kind: :s3}, t), do: %{t | minute: 0, second: 0, microsecond: {0, 6}}
  defp cutoff(_s, t), do: t

  defp batches(_s, _cutoff, sent, 0), do: {:ok, sent}

  defp batches(s, cutoff, sent, left) do
    size = if s.kind == :s3, do: @s3_batch, else: @batch

    case s |> pending(cutoff, size) |> same_hour(s.kind) do
      [] ->
        {:ok, sent}

      entries ->
        case send_entries(s, entries) do
          :ok ->
            s |> advance(entries) |> batches(cutoff, sent + length(entries), left - 1)

          {:error, reason} ->
            failed(s, reason)
            {:error, reason}
        end
    end
  end

  defp pending(s, cutoff, size) do
    q =
      from e in Entry,
        where: e.org_id == ^s.org_id and e.inserted_at < ^cutoff,
        order_by: [asc: e.inserted_at, asc: e.id],
        limit: ^size

    q =
      case {s.cursor_at, s.cursor_id} do
        {nil, _} -> q
        {at, nil} -> where(q, [e], e.inserted_at > ^at)
        {at, id} -> where(q, [e], e.inserted_at > ^at or (e.inserted_at == ^at and e.id > ^id))
      end

    Repo.all(q)
  end

  defp same_hour(entries, :s3) do
    case entries do
      [first | _] -> Enum.take_while(entries, &(hour(&1.inserted_at) == hour(first.inserted_at)))
      [] -> []
    end
  end

  defp same_hour(entries, _kind), do: entries

  defp hour(t), do: {t.year, t.month, t.day, t.hour}

  defp advance(s, entries) do
    last = List.last(entries)

    {:ok, s} =
      s
      |> Ecto.Changeset.change(
        cursor_at: last.inserted_at,
        cursor_id: last.id,
        delivered_count: s.delivered_count + length(entries),
        last_delivered_at: DateTime.utc_now(),
        failures: 0,
        last_error: nil
      )
      |> Repo.update()

    s
  end

  defp failed(s, reason) do
    Logger.warning("audit sink #{s.id} (#{s.kind}) failed: #{reason}")

    s
    |> Ecto.Changeset.change(failures: s.failures + 1, last_error: String.slice(reason, 0, 500))
    |> Repo.update()
  end

  defp send_entries(%{kind: :webhook} = s, entries) do
    webhook(s, "#{s.id}.#{hd(entries).id}", %{
      type: "audit.entries",
      org_id: s.org_id,
      entries: Enum.map(entries, &Jason.Fragment.new(Checkpoint.canonical(&1)))
    })
  end

  defp send_entries(%{kind: :syslog} = s, entries),
    do:
      syslog(
        s,
        Enum.map(entries, &syslog_line(s, "audit", &1.inserted_at, Checkpoint.canonical(&1)))
      )

  defp send_entries(%{kind: :s3} = s, [first | _] = entries) do
    t = first.inserted_at
    path = Enum.map_join([t.year, pad(t.month), pad(t.day)], "/", &to_string/1)
    body = Enum.map_join(entries, "", &(Checkpoint.canonical(&1) <> "\n"))

    s3_put(
      s,
      "#{s.org_id}/#{path}/#{pad(t.hour)}-#{first.id}.jsonl",
      body,
      "application/x-ndjson"
    )
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc """
  Publishes the org's checkpoints newer than the sink's `checkpoint_day` (every one when nil), oldest first, up to
  #{@max_days} per run, advancing `checkpoint_day` after each; a failure is kept in `last_error`/`failures` and
  retried on the next delivery run, so no daily root is left unanchored.
  """
  @spec publish_checkpoints(Sink.t()) :: :ok | {:error, String.t()}
  def publish_checkpoints(%Sink{} = s) do
    q =
      from c in Checkpoint, where: c.org_id == ^s.org_id, order_by: [asc: c.day], limit: @max_days

    q = if s.checkpoint_day, do: where(q, [c], c.day > ^s.checkpoint_day), else: q

    q
    |> Repo.all()
    |> Enum.reduce_while({:ok, s}, fn cp, {:ok, s} ->
      case publish_checkpoint(s, cp) do
        :ok ->
          {:cont, {:ok, s |> Ecto.Changeset.change(checkpoint_day: cp.day) |> Repo.update!()}}

        {:error, reason} ->
          reason = "checkpoint #{cp.day}: #{reason}"
          failed(s, reason)
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp publish_checkpoint(s, cp) do
    doc = %{
      org_id: cp.org_id,
      day: Date.to_iso8601(cp.day),
      entry_count: cp.entry_count,
      root_hash: cp.root_hash,
      prev_root_hash: cp.prev_root_hash
    }

    case s.kind do
      :webhook ->
        webhook(s, "#{s.id}.checkpoint.#{doc.day}", %{type: "audit.checkpoint", checkpoint: doc})

      :syslog ->
        syslog(s, [syslog_line(s, "checkpoint", DateTime.utc_now(), Jason.encode!(doc))])

      :s3 ->
        s3_put(
          s,
          "#{cp.org_id}/checkpoints/#{doc.day}.json",
          Jason.encode!(doc),
          "application/json"
        )
    end
  end

  @doc "Sends a probe (webhook `audit.test`, a syslog test message, an S3 `_ket_probe/<random>.json` object)."
  @spec test(Sink.t()) :: %{ok: boolean(), error: String.t() | nil, latency_ms: non_neg_integer()}
  def test(%Sink{} = s) do
    t0 = System.monotonic_time(:millisecond)
    probe = %{type: "audit.test", org_id: s.org_id, sink_id: s.id, at: DateTime.utc_now()}

    result =
      case s.kind do
        :webhook ->
          webhook(s, "#{s.id}.test.#{System.os_time(:millisecond)}", probe)

        :syslog ->
          syslog(s, [syslog_line(s, "test", DateTime.utc_now(), Jason.encode!(probe))])

        :s3 ->
          rand = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

          s3_put(
            s,
            "#{s.org_id}/_ket_probe/#{rand}.json",
            Jason.encode!(probe),
            "application/json"
          )
      end

    latency = System.monotonic_time(:millisecond) - t0

    case result do
      :ok -> %{ok: true, error: nil, latency_ms: latency}
      {:error, reason} -> %{ok: false, error: reason, latency_ms: latency}
    end
  end

  # --- transports ----------------------------------------------------------------------------------------------

  defp secret(s) do
    case s.secret && Ket.Vault.decrypt(s.secret, aad(s.id)) do
      {:ok, secret} -> {:ok, secret}
      _ -> {:error, "the sink secret cannot be decrypted"}
    end
  end

  defp webhook(s, id, doc) do
    body = Jason.encode!(doc)
    ts = Integer.to_string(System.os_time(:second))
    url = s.config["url"]

    with {:ok, key} <- secret(s) do
      mac = :crypto.mac(:hmac, :sha256, key, "#{id}.#{ts}.#{body}") |> Base.encode64()

      headers = [
        {"content-type", "application/json"},
        {"webhook-id", id},
        {"webhook-timestamp", ts},
        {"webhook-signature", "v1," <> mac}
      ]

      http("POST", url, headers, body)
    end
  end

  defp http(method, url, headers, body) do
    case Ket.Egress.request(method, url, headers, body,
           timeout: @timeout,
           allow_hosts: [URI.parse(url).host]
         ) do
      {:ok, %{status: st}} when st in 200..299 -> :ok
      {:ok, %{status: st}} -> {:error, "HTTP #{st}"}
      {:error, reason} -> {:error, "request failed: #{inspect(reason)}"}
    end
  end

  defp s3_put(s, key, body, type) do
    c = s.config
    url = "#{c["url"]}/#{c["prefix"]}/#{key}"
    sha = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

    with {:ok, secret} <- secret(s) do
      creds = %{
        access_key: c["access_key_id"],
        secret_key: secret,
        token: nil,
        region: c["region"],
        service: "s3"
      }

      headers =
        KMS.sigv4(
          "PUT",
          url,
          [{"content-type", type}, {"x-amz-content-sha256", sha}],
          body,
          creds,
          DateTime.utc_now()
        )

      http("PUT", url, headers, body)
    end
  end

  # RFC 5424: <PRI>VERSION TIMESTAMP HOSTNAME APP-NAME PROCID MSGID STRUCTURED-DATA MSG; severity 5 (notice)
  defp syslog_line(s, msgid, at, json) do
    pri = s.config["facility"] * 8 + 5
    "<#{pri}>1 #{DateTime.to_iso8601(at)} #{hostname()} ket - #{msgid} - #{json}"
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, h} -> to_string(h)
      _ -> "-"
    end
  end

  defp syslog(%{config: %{"protocol" => "udp"} = c}, lines) do
    {:ok, sock} = :gen_udp.open(0, [:binary])

    try do
      Enum.reduce_while(lines, :ok, fn line, :ok ->
        case :gen_udp.send(sock, String.to_charlist(c["host"]), c["port"], line) do
          :ok -> {:cont, :ok}
          {:error, r} -> {:halt, {:error, "syslog udp: #{inspect(r)}"}}
        end
      end)
    after
      :gen_udp.close(sock)
    end
  end

  defp syslog(%{config: c}, lines) do
    frames = Enum.map(lines, &[Integer.to_string(byte_size(&1)), " ", &1])
    host = String.to_charlist(c["host"])

    case connect(c["protocol"], host, c["port"]) do
      {:ok, mod, sock} ->
        result = mod.send(sock, frames)
        mod.close(sock)
        if result == :ok, do: :ok, else: {:error, "syslog #{c["protocol"]}: #{inspect(result)}"}

      {:error, r} ->
        {:error, "syslog #{c["protocol"]} connect: #{inspect(r)}"}
    end
  end

  defp connect("tcp", host, port) do
    with {:ok, sock} <- :gen_tcp.connect(host, port, [:binary, active: false], @timeout),
         do: {:ok, :gen_tcp, sock}
  end

  defp connect("tls", host, port) do
    opts = [
      :binary,
      active: false,
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: host,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    with {:ok, sock} <- :ssl.connect(host, port, opts, @timeout), do: {:ok, :ssl, sock}
  end
end
