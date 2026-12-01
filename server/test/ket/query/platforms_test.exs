defmodule Ket.Query.PlatformsTest do
  # The OS name / type rules of a user's platforms (owner item 3j); the SQL twin is checked against ClickHouse in
  # Ket.UsersReadTest ("users.list: $os_name / $os_type filters").
  use ExUnit.Case, async: true

  alias Ket.Query.Platforms

  test "names: known OSes normalized, others lower-cased, no OS by SDK kind" do
    for {os, lib, name} <- [
          {"Windows", "web", "win32"},
          {"Windows Phone", nil, "windows_phone"},
          {"Mac", "web", "macos"},
          {"macOS", nil, "macos"},
          {"Mac OS X", nil, "macos"},
          {"iOS", "ket-swift", "ios"},
          {"iPadOS", nil, "ios"},
          {"Android", "android", "android"},
          {"GNU/Linux", nil, "linux"},
          {"Ubuntu", nil, "linux"},
          {"Chrome OS", nil, "chromeos"},
          {"HarmonyOS", nil, "harmonyos"},
          {" Tizen  OS ", nil, "tizen_os"},
          {"", "ket-node", "server"},
          {nil, "ket-go", "server"},
          {"", "posthog-dotnet", "server"},
          {nil, "posthog-rs", "server"},
          {"", "web", "unknown"}
        ],
        do: assert(Platforms.name(os, lib) == name, "#{inspect(os)} #{inspect(lib)}")
  end

  test "types: device type, then server SDK, then the OS" do
    assert Platforms.type("android", "tablet", "android") == "mobile"
    assert Platforms.type("win32", "desktop", "web") == "desktop"
    assert Platforms.type("linux", nil, "ket-node") == "server"
    assert Platforms.type("server", nil, "ket-node") == "server"
    assert Platforms.type("ios", nil, nil) == "mobile"
    assert Platforms.type("macos", nil, "web") == "desktop"
    assert Platforms.type("tizen_os", "tv", nil) == "other"
  end

  defp row(os, lib, ls, extra) do
    Map.merge(
      %{
        os: os,
        lib: lib,
        first_seen: DateTime.add(ls, -86_400),
        last_seen: ls,
        event_count: 2,
        os_version: nil,
        device_type: nil,
        device_model: nil,
        browser: nil,
        browser_version: nil,
        lib_version: nil,
        app_version: nil
      },
      Map.new(extra)
    )
  end

  test "entries: one per name, latest use first, the latest row gives version, type and client" do
    t1 = ~U[2026-03-01 10:00:00.000Z]
    t2 = ~U[2026-03-02 10:00:00.000Z]
    t3 = ~U[2026-03-03 10:00:00.000Z]

    rows = [
      row("Mac", "web", t1, browser: "Safari", browser_version: "18.0", os_version: "10.15"),
      row("macOS", "ket-swift", t3,
        lib_version: "1.2.0",
        app_version: "2.1.0",
        os_version: "15.2"
      ),
      row("Android", "android", t2, device_type: "mobile", device_model: "Pixel 9"),
      row("", "ket-node", t1, lib_version: "3.0.0")
    ]

    assert [mac, android, server] = Platforms.entries(rows)

    assert %{name: "macos", type: "desktop", last_use: ^t3, event_count: 4, os_version: "15.2"} =
             mac

    assert mac.first_use == DateTime.add(t1, -86_400)
    assert mac.associated_client.kind == "app"
    assert mac.associated_client.app_version == "2.1.0"

    assert %{name: "android", type: "mobile"} = android
    assert android.associated_client.device_model == "Pixel 9"

    assert %{
             name: "server",
             type: "server",
             associated_client: %{kind: "server", lib: "ket-node"}
           } =
             server

    [web] = Platforms.entries([row("Windows", "web", t1, browser: "Chrome")])
    assert web.associated_client.kind == "browser"
    assert Platforms.entries([]) == []
  end
end
