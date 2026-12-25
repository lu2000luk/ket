defmodule Ket.CLI.Railway do
  @moduledoc """
  `ket railway node-name [--client]` (27 §12.3): the Erlang node name, distribution flags and cookie of this Railway
  replica, printed as `export NAME='value'` lines that `bin/ket-entry` evaluates before it starts the release (when
  Railway is detected and `RELEASE_NODE` is unset).

  - **Address.** Of the container's addresses, the one `RAILWAY_PRIVATE_DOMAIN` resolves to (retrying for up to
    30 s while DNS catches up), an A match before an AAAA one; else the first private address (IPv4 10/8,
    172.16/12, 192.168/16, 100.64/10, then IPv6 fc00::/7).
  - **Family.** IPv4 when the address is IPv4; else IPv6 with `-proto_dist inet6_tcp` (`inet6_tls` when
    `ELIXIR_ERL_OPTIONS` already asks for `inet_tls`).
  - **Port.** `-kernel inet_dist_listen_min/max` = `KET_DIST_PORT` (default 9100); `--client` (remote shells and
    `rpc`) leaves the port out, the server holds it.
  - **Cookie.** `RELEASE_COOKIE` = `Ket.Cluster.Railway.cookie/2` (`KET_ERLANG_COOKIE`, else derived from
    `KET_SECRET_KEY_BASE`).
  """
  alias Ket.CLI.Prompt
  alias Ket.Cluster.Railway

  @port 9100
  @wait_ms 30_000

  @doc "Runs `railway <args>`; the exit code."
  @spec run([String.t()], keyword()) :: non_neg_integer()
  def run(["node-name" | flags], opts) when flags in [[], ["--client"]] do
    env = opts[:env]

    with true <- Railway.detected?(env) || :not_railway,
         client? = flags == ["--client"],
         # a client (remote shell, rpc, a CLI command) runs next to a started server: no DNS wait
         opts =
           opts
           |> Keyword.put(:client, client?)
           |> Keyword.put_new(:wait_ms, if(client?, do: 0, else: @wait_ms)),
         {:ok, lines} <- node_name(env, opts) do
      IO.puts(Enum.join(lines, "\n"))
      0
    else
      :not_railway ->
        Prompt.status(
          :error,
          "not on Railway: RAILWAY_ENVIRONMENT_ID and RAILWAY_SERVICE_ID are unset, or KET_RAILWAY=off",
          Keyword.put(
            opts,
            :fix,
            "run it inside a Railway service of this install, with KET_RAILWAY=auto"
          )
        )

        1

      {:error, message} ->
        Prompt.status(
          :error,
          message,
          Keyword.put(
            opts,
            :fix,
            "check that private networking is on for the service, then redeploy it"
          )
        )

        1
    end
  end

  def run(_args, opts) do
    Prompt.status(:error, "usage: ket railway node-name [--client]", opts)
    2
  end

  @doc """
  The export lines for `env`. Options (tests): `:addrs` (this container's addresses), `:resolve` (`(domain, :a |
  :aaaa) -> addresses`), `:wait_ms`, `:sleep`, `:client`, `:boot` (its `secret_key_base`).
  """
  @spec node_name(map(), keyword()) :: {:ok, [String.t()]} | {:error, String.t()}
  def node_name(env, opts \\ []) do
    local = Keyword.get_lazy(opts, :addrs, &local_addrs/0)
    resolve = Keyword.get(opts, :resolve, &resolve/2)
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    deadline = now() + Keyword.get(opts, :wait_ms, @wait_ms)

    case pick(local, val(env["RAILWAY_PRIVATE_DOMAIN"]), resolve, deadline, sleep) do
      nil ->
        {:error,
         "no private address: none of #{inspect(Enum.map(local, &ntoa/1))} is in RAILWAY_PRIVATE_DOMAIN or a private range"}

      ip ->
        {:ok, exports(env, ip, opts)}
    end
  end

  @doc "The address this node is named after (see the moduledoc), or nil."
  @spec pick([:inet.ip_address()], String.t() | nil, function(), integer(), function()) ::
          :inet.ip_address() | nil
  def pick(local, domain, resolve, deadline, sleep) do
    a = records(resolve, domain, :a)
    v6 = Enum.find(local, &(&1 in records(resolve, domain, :aaaa)))

    cond do
      ip = Enum.find(local, &(&1 in a)) ->
        ip

      # a dual-stack domain may publish this replica's AAAA before its A: wait for the A while the deadline lasts
      v6 != nil and (a == [] or now() >= deadline) ->
        v6

      domain != nil and now() < deadline ->
        sleep.(1_000)
        pick(local, domain, resolve, deadline, sleep)

      true ->
        Enum.find(local, &private_v4?/1) || Enum.find(local, &ula?/1)
    end
  end

  defp records(_resolve, nil, _type), do: []
  defp records(resolve, domain, type), do: resolve.(domain, type)

  defp exports(env, ip, opts) do
    cookie = Railway.cookie(env, secret(env, opts))

    [
      {"RELEASE_DISTRIBUTION", "name"},
      {"RELEASE_NODE", "ket@" <> ntoa(ip)},
      {"ELIXIR_ERL_OPTIONS", erl_options(env, ip, opts[:client])}
    ]
    |> Kernel.++(if cookie, do: [{"RELEASE_COOKIE", cookie}], else: [])
    |> Enum.map(fn {k, v} -> "export #{k}=#{quote_sh(v)}" end)
  end

  defp erl_options(env, ip, client?) do
    given = val(env["ELIXIR_ERL_OPTIONS"]) || ""

    proto =
      cond do
        tuple_size(ip) == 4 ->
          given

        given =~ ~r/-proto_dist\s+inet_tls\b/ ->
          String.replace(given, ~r/inet_tls\b/, "inet6_tls")

        given =~ ~r/-proto_dist\s/ ->
          given

        true ->
          String.trim(given <> " -proto_dist inet6_tcp")
      end

    port = dist_port(env)

    if client?,
      do: proto,
      else:
        String.trim(proto <> " -kernel inet_dist_listen_min #{port} inet_dist_listen_max #{port}")
  end

  defp dist_port(env) do
    case Integer.parse(val(env["KET_DIST_PORT"]) || "") do
      {p, ""} when p in 1..65_535 -> p
      _ -> @port
    end
  end

  defp secret(env, opts) do
    (opts[:boot] || [])[:secret_key_base] ||
      case Ket.Config.with_secrets_dir(env) do
        {:ok, e} -> val(e["KET_SECRET_KEY_BASE"])
        {:error, _} -> nil
      end
  end

  defp local_addrs do
    {:ok, ifs} = :inet.getifaddrs()
    for {_name, flags} <- ifs, {:addr, ip} <- flags, not local_only?(ip), do: ip
  end

  defp resolve(domain, type), do: :inet_res.lookup(String.to_charlist(domain), :in, type)

  defp local_only?({127, _, _, _}), do: true
  defp local_only?({169, 254, _, _}), do: true
  defp local_only?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp local_only?({a, _, _, _, _, _, _, _}), do: Bitwise.band(a, 0xFFC0) == 0xFE80
  defp local_only?(_ip), do: false

  defp private_v4?({10, _, _, _}), do: true
  defp private_v4?({172, b, _, _}) when b in 16..31, do: true
  defp private_v4?({192, 168, _, _}), do: true
  defp private_v4?({100, b, _, _}) when b in 64..127, do: true
  defp private_v4?(_ip), do: false

  defp ula?({a, _, _, _, _, _, _, _}), do: Bitwise.band(a, 0xFE00) == 0xFC00
  defp ula?(_ip), do: false

  defp ntoa(ip), do: ip |> :inet.ntoa() |> to_string()
  defp now, do: System.monotonic_time(:millisecond)

  # single quotes for `eval` in bin/ket-entry: a quote inside becomes '\''
  defp quote_sh(v), do: "'" <> String.replace(v, "'", ~S('\'')) <> "'"

  defp val(nil), do: nil
  defp val(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
end
