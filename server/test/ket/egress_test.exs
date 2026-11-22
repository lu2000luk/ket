defmodule Ket.EgressTest do
  # The address guard and target rules (01 §13, 03 §5.5, OD-29) on IP literals (no DNS), and the body cap against a
  # local server.
  use ExUnit.Case, async: true

  alias Ket.Egress

  defp resolve(url, opts \\ []) do
    {:ok, uri} = Egress.parse(url)
    Egress.resolve(uri, opts)
  end

  defp rules(list) do
    {:ok, r} = Egress.parse_rules(list)
    r
  end

  test "parse_rules: hosts, wildcards, IPs and CIDRs; the first bad entry is named" do
    assert {:ok,
            [{:host, "api.example.com"}, {:suffix, ".example.org"}, {:cidr, {10, 0, 0, 0}, 8}]} =
             Egress.parse_rules(["API.example.com", "*.example.org", "10.0.0.0/8"])

    assert {:ok, [{:cidr, {10, 1, 2, 3}, 32}, {:cidr, {0xFD00, 0, 0, 0, 0, 0, 0, 0}, 8}]} =
             Egress.parse_rules(["10.1.2.3", "fd00::/8"])

    for bad <- ["10.0.0.0/33", "a b", "*.", "http://x.com", "1.2.3.4/x", "", "-x.com", 5] do
      assert Egress.parse_rules(["ok.com", bad]) == {:error, bad}
    end
  end

  test "private ranges: blocked unless allowed; loopback, link-local and metadata always" do
    for url <- [
          "http://10.1.2.3/",
          "http://192.168.0.9/",
          "http://100.64.0.1/",
          "http://[fd00::5]/"
        ] do
      assert {:error, {:blocked, :private}} = resolve(url)
      assert {:ok, _} = resolve(url, allow_private: true)
    end

    for url <- [
          "http://127.0.0.1/",
          "http://169.254.169.254/",
          "http://[fd00:ec2::254]/",
          "http://[::1]/"
        ] do
      assert {:error, {:blocked, _}} = resolve(url, allow_private: true)
      # an allowlist entry does not open them either
      assert {:error, {:blocked, _}} = resolve(url, allow: rules(["0.0.0.0/0", "::/0"]))
    end

    assert {:ok, {93, 184, 216, 34}} = resolve("https://93.184.216.34/")
  end

  test "deny rules win; an allowlist admits only matching targets, and those may be private" do
    deny = rules(["10.20.0.0/16", "93.184.216.0/24"])
    assert {:error, {:blocked, :denied}} = resolve("https://93.184.216.34/", deny: deny)

    assert {:error, {:blocked, :denied}} =
             resolve("http://10.20.1.1/", deny: deny, allow_private: true)

    assert {:ok, _} = resolve("http://10.21.1.1/", deny: deny, allow_private: true)

    # deny beats allow
    assert {:error, {:blocked, :denied}} =
             resolve("http://10.20.1.1/", deny: deny, allow: rules(["10.0.0.0/8"]))

    allow = rules(["10.9.0.0/16"])
    assert {:error, {:blocked, :not_allowed}} = resolve("https://93.184.216.34/", allow: allow)
    # the per-target override: allowed although private ranges are blocked
    assert {:ok, {10, 9, 1, 1}} = resolve("http://10.9.1.1/", allow: allow, allow_private: false)
    # an IPv4-mapped IPv6 literal matches IPv4 rules
    assert {:error, {:blocked, :denied}} = resolve("http://[::ffff:10.20.0.1]/", deny: deny)

    # so do NAT64, IPv4-compatible and 6to4 forms (the ones blocked/2 judges as IPv4); IPv6 rules still match them
    for url <- ["http://[64:ff9b::a14:5]/", "http://[::a14:5]/", "http://[2002:a14:5::1]/"] do
      assert {:error, {:blocked, :denied}} = resolve(url, deny: deny, allow_private: true)
    end

    assert {:error, {:blocked, :denied}} =
             resolve("http://[64:ff9b::a14:5]/",
               deny: rules(["64:ff9b::/96"]),
               allow_private: true
             )
  end

  test "a trailing root dot does not slip past host rules" do
    assert {:error, {:blocked, :denied}} =
             resolve("http://localhost./", deny: rules(["localhost"]), allow_private: true)

    assert {:error, {:blocked, :denied}} =
             resolve("http://localhost../", deny: rules(["localhost"]), allow_private: true)
  end

  test "the test-only allow_hosts skips the address guard but not the target rules" do
    assert {:ok, {127, 0, 0, 1}} = resolve("http://127.0.0.1/", allow_hosts: ["127.0.0.1"])

    assert {:error, {:blocked, :denied}} =
             resolve("http://127.0.0.1/", allow_hosts: ["127.0.0.1"], deny: rules(["127.0.0.1"]))

    assert {:error, {:blocked, :not_allowed}} =
             resolve("http://127.0.0.1/", allow_hosts: ["127.0.0.1"], allow: rules(["x.example"]))
  end

  defmodule Big do
    @moduledoc false
    @behaviour Plug
    def init(o), do: o
    def call(conn, _), do: Plug.Conn.send_resp(conn, 200, :binary.copy("x", 5_000))
  end

  test "the body cap: truncate by default, :too_large with overflow: :error" do
    bandit = start_supervised!({Bandit, plug: Big, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    url = "http://127.0.0.1:#{port}/"
    opts = [allow_hosts: ["127.0.0.1"], max_body: 1_000]

    assert {:ok, %{status: 200, body: body}} = Egress.request("GET", url, [], "", opts)
    assert byte_size(body) == 1_000

    assert {:error, :too_large} =
             Egress.request("GET", url, [], "", [{:overflow, :error} | opts])

    assert {:ok, %{body: whole}} =
             Egress.request("GET", url, [], "",
               overflow: :error,
               max_body: 5_000,
               allow_hosts: ["127.0.0.1"]
             )

    assert byte_size(whole) == 5_000
  end
end
