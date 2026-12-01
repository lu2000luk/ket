defmodule Ket.Scripts.HookUserTest do
  # ctx.user.os (owner item 3j): the profile's platforms in the script shape `UserOs` (03 §7).
  use ExUnit.Case, async: true

  alias Ket.Query.Platforms
  alias Ket.Scripts.HookUser

  test "script_os: camelCase keys and epoch ms, order kept" do
    t1 = ~U[2026-03-01 10:00:00.000Z]
    t2 = ~U[2026-03-02 10:00:00.000Z]

    row = fn os, lib, ls, extra ->
      Map.merge(
        %{
          os: os,
          lib: lib,
          first_seen: t1,
          last_seen: ls,
          event_count: 1,
          os_version: nil,
          device_type: nil,
          device_model: nil,
          browser: nil,
          browser_version: nil,
          lib_version: nil,
          app_version: nil
        },
        extra
      )
    end

    entries =
      Platforms.entries([
        row.("Mac", "web", t1, %{browser: "Safari", browser_version: "18.2"}),
        row.("iOS", "ket-swift", t2, %{
          lib_version: "1.2.0",
          app_version: "2.1.0",
          device_model: "iPhone17,1"
        })
      ])

    assert [ios, mac] = HookUser.script_os(entries)

    assert ios == %{
             name: "ios",
             type: "mobile",
             lastUse: DateTime.to_unix(t2, :millisecond),
             firstUse: DateTime.to_unix(t1, :millisecond),
             eventCount: 1,
             osVersion: nil,
             associatedClient: %{
               kind: "app",
               lib: "ket-swift",
               libVersion: "1.2.0",
               browser: nil,
               browserVersion: nil,
               appVersion: "2.1.0",
               deviceModel: "iPhone17,1"
             }
           }

    assert %{name: "macos", associatedClient: %{kind: "browser", browserVersion: "18.2"}} = mac
    assert HookUser.script_os([]) == []
  end
end
