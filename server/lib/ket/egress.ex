defmodule Ket.Egress do
  @moduledoc """
  Outbound HTTP with the SSRF guard (01 §13): resolve the host, refuse blocked addresses, then connect to the
  resolved IP (the URL host still drives `Host`, SNI and certificate checks), so there is no DNS-rebinding window.

  Always blocked: loopback, unspecified, link-local (incl. the 169.254.169.254 metadata IP, Azure 168.63.129.16),
  fd00:ec2::254, multicast/reserved and the IANA special-purpose ranges. IPv6 forms embedding an IPv4 address
  (mapped, compatible, NAT64 64:ff9b::/96, 6to4 2002::/16) are judged as that IPv4 address. Private ranges (RFC 1918, CGNAT, ULA, site-local fec0::/10) are blocked unless `allow_private: true`. A host listed
  in `allow_hosts` (exact URL host string) skips the guard. Every address the name resolves to must pass.

  shortcut: one Mint connection per request (no pool); move to a Finch pool family when delivery volume needs it.
  """
  use Boundary, deps: [], exports: []

  import Bitwise

  @type response :: %{status: pos_integer(), headers: [{String.t(), String.t()}], body: binary()}

  @doc """
  Sends one request. Opts: `timeout:` total ms (default 10_000), `max_body:` bytes of the response body kept
  (default 64 KiB; the rest is not read), `allow_private:`, `allow_hosts:`, `transport_opts:` (extra TLS options,
  e.g. a private CA).
  Errors: `{:error, {:blocked, reason}}`, `{:error, :invalid_url}`, `{:error, :nxdomain}`, `{:error, :timeout}`,
  `{:error, term}` from the transport. Errors never carry headers or bodies.
  """
  @spec request(String.t(), String.t(), [{String.t(), String.t()}], iodata(), keyword()) ::
          {:ok, response()} | {:error, term()}
  def request(method, url, headers, body, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 10_000)

    with {:ok, uri} <- parse(url),
         {:ok, ip} <- resolve(uri, opts) do
      send_request(uri, ip, method, headers, body, deadline, opts)
    end
  end

  @doc "Parses `url`: http(s) with a host, else `{:error, :invalid_url}`."
  @spec parse(String.t()) :: {:ok, URI.t()} | {:error, :invalid_url}
  def parse(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h} = uri}
      when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, uri}

      _ ->
        {:error, :invalid_url}
    end
  end

  def parse(_url), do: {:error, :invalid_url}

  @doc "The address to connect to, after the guard."
  @spec resolve(URI.t(), keyword()) :: {:ok, :inet.ip_address()} | {:error, term()}
  def resolve(%URI{host: host}, opts) do
    allow_private = Keyword.get(opts, :allow_private, false)

    with {:ok, [ip | _] = ips} <- addresses(host),
         nil <-
           if(host in Keyword.get(opts, :allow_hosts, []),
             do: nil,
             else: Enum.find_value(ips, &blocked(&1, allow_private))
           ) do
      {:ok, ip}
    else
      reason when is_atom(reason) -> {:error, {:blocked, reason}}
      error -> error
    end
  end

  defp addresses(host) do
    name = String.to_charlist(host)

    case :inet.parse_address(name) do
      {:ok, ip} ->
        {:ok, [ip]}

      {:error, _} ->
        ips =
          for family <- [:inet, :inet6],
              {:ok, list} <- [:inet.getaddrs(name, family)],
              ip <- list,
              do: ip

        if ips == [], do: {:error, :nxdomain}, else: {:ok, ips}
    end
  end

  @doc false
  # the block reason of an address, or nil
  def blocked({a, _, _, _}, _) when a in [0, 127], do: :loopback
  def blocked({169, 254, _, _}, _), do: :link_local
  # Azure wireserver / metadata
  def blocked({168, 63, 129, 16}, _), do: :link_local
  def blocked({a, _, _, _}, _) when a >= 224, do: :reserved
  # IANA special-purpose: IETF protocol, documentation, 6to4 relay, benchmarking
  def blocked({192, 0, b, _}, _) when b in [0, 2], do: :reserved
  def blocked({192, 88, 99, _}, _), do: :reserved
  def blocked({198, b, _, _}, _) when b in [18, 19], do: :reserved
  def blocked({198, 51, 100, _}, _), do: :reserved
  def blocked({203, 0, 113, _}, _), do: :reserved
  def blocked({_, _, _, _}, true), do: nil
  def blocked({10, _, _, _}, _), do: :private
  def blocked({172, b, _, _}, _) when b in 16..31, do: :private
  def blocked({192, 168, _, _}, _), do: :private
  def blocked({100, b, _, _}, _) when b in 64..127, do: :private
  def blocked({_, _, _, _}, _), do: nil

  # IPv6 forms that carry an IPv4 address are judged as that address: mapped ::ffff:0:0/96, compatible ::/96
  # (incl. :: and ::1), NAT64 64:ff9b::/96, 6to4 2002::/16
  def blocked({0, 0, 0, 0, 0, m, x, y}, allow_private) when m in [0, 0xFFFF],
    do: blocked(v4(x, y), allow_private)

  def blocked({0x64, 0xFF9B, 0, 0, 0, 0, x, y}, allow_private),
    do: blocked(v4(x, y), allow_private)

  def blocked({0x2002, x, y, _, _, _, _, _}, allow_private), do: blocked(v4(x, y), allow_private)

  def blocked({0xFD00, 0xEC2, 0, 0, 0, 0, 0, 0x254}, _), do: :link_local

  # local-use NAT64 64:ff9b:1::/48, Teredo 2001::/32, documentation 2001:db8::/32, discard 100::/64
  def blocked({0x64, 0xFF9B, _, _, _, _, _, _}, _), do: :reserved
  def blocked({0x2001, b, _, _, _, _, _, _}, _) when b in [0, 0xDB8], do: :reserved
  def blocked({0x100, _, _, _, _, _, _, _}, _), do: :reserved

  def blocked({a, _, _, _, _, _, _, _}, allow_private) do
    cond do
      (a &&& 0xFFC0) == 0xFE80 -> :link_local
      a >= 0xFF00 -> :reserved
      not allow_private and (a &&& 0xFFC0) == 0xFEC0 -> :private
      not allow_private and (a &&& 0xFE00) == 0xFC00 -> :private
      true -> nil
    end
  end

  defp v4(x, y), do: {x >>> 8, x &&& 255, y >>> 8, y &&& 255}

  defp send_request(uri, ip, method, headers, body, deadline, opts) do
    max_body = Keyword.get(opts, :max_body, 65_536)
    transport = [timeout: remaining(deadline)] ++ Keyword.get(opts, :transport_opts, [])
    scheme = String.to_existing_atom(uri.scheme)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    connect = [hostname: uri.host, mode: :passive, transport_opts: transport]

    with {:ok, conn} <- Mint.HTTP.connect(scheme, ip, uri.port, connect),
         {:ok, conn, ref} <- Mint.HTTP.request(conn, method, path, headers, body),
         {:ok, %{status: status, headers: hs, body: acc}} <-
           recv(conn, ref, deadline, max_body, %{status: nil, headers: [], body: []}) do
      {:ok, %{status: status, headers: hs, body: IO.iodata_to_binary(acc)}}
    else
      {:error, _conn, reason} -> {:error, error(reason)}
      {:error, reason} -> {:error, error(reason)}
    end
  end

  defp recv(conn, ref, deadline, max_body, acc) do
    with ms when ms > 0 <- remaining(deadline),
         {:ok, conn, responses} <- Mint.HTTP.recv(conn, 0, ms),
         {:more, acc} <- collect(responses, ref, max_body, acc) do
      recv(conn, ref, deadline, max_body, acc)
    else
      0 -> close(conn, {:error, :timeout})
      {:done, acc} -> close(conn, {:ok, acc})
      {:error, reason} -> close(conn, {:error, reason})
      {:error, conn, reason, _responses} -> close(conn, {:error, reason})
    end
  end

  defp close(conn, result) do
    Mint.HTTP.close(conn)
    result
  end

  defp collect([], _ref, _max, acc), do: {:more, acc}

  defp collect([{:status, ref, status} | rest], ref, max, acc),
    do: collect(rest, ref, max, %{acc | status: status})

  defp collect([{:headers, ref, hs} | rest], ref, max, acc),
    do: collect(rest, ref, max, %{acc | headers: acc.headers ++ hs})

  defp collect([{:data, ref, data} | rest], ref, max, acc) do
    body = [acc.body | data]
    # enough read: stop instead of buffering an unbounded body
    if IO.iodata_length(body) >= max,
      do: {:done, %{acc | body: binary_part(IO.iodata_to_binary(body), 0, max)}},
      else: collect(rest, ref, max, %{acc | body: body})
  end

  defp collect([{:done, ref} | _], ref, _max, acc), do: {:done, acc}
  defp collect([{:error, ref, reason} | _], ref, _max, _acc), do: {:error, reason}
  defp collect([_ | rest], ref, max, acc), do: collect(rest, ref, max, acc)

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp error(%{reason: reason}), do: reason
  defp error(reason), do: reason
end
