defmodule Ket.Test.BackupFixtures do
  @moduledoc """
  The deterministic content of the `.ketbak` fixtures in `test/fixtures/backup/v<N>/` and helpers to read a
  payload back and to edit a file's bytes in tests (#250, 13 §5.3).
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.Backups.Format

  @passphrase "correct horse battery staple"

  @doc "The passphrase of every fixture with a passphrase recipient."
  def passphrase, do: @passphrase

  @doc """
  A staging directory for backup runs, removed when the test ends. Outside the checkout: the run checks free space
  with disksup's `df`, which can stall on a bind-mounted checkout (the run gives up after 2 s and goes on).
  """
  def staging do
    dir = Path.join(System.tmp_dir!(), "ket_bkp_#{System.unique_integer([:positive])}")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  @doc "The fixture directory of format version `v`."
  def dir(v \\ 1), do: Path.expand("../fixtures/backup/v#{v}", __DIR__)

  @doc "Every compression × encryption combination, as `{file name, write options}`."
  def combos do
    for comp <- ["none", "zstd", "gzip"],
        enc <- ["none", "keyring", "passphrase", "keyring+passphrase"] do
      {"#{comp}-#{enc}.ketbak", [compression: compression(comp), recipients: recipients(enc)]}
    end ++
      [
        {"zstd-none-noauth.ketbak",
         [compression: {:zstd, 3}, recipients: [], keyring_auth: false]}
      ]
  end

  defp compression("none"), do: :none
  defp compression("zstd"), do: {:zstd, 3}
  defp compression("gzip"), do: {:gzip, 6}

  defp recipients("none"), do: []
  defp recipients("keyring"), do: [:keyring]
  defp recipients("passphrase"), do: [{:passphrase, @passphrase}]
  defp recipients("keyring+passphrase"), do: [:keyring, {:passphrase, @passphrase}]

  @doc "The entries every fixture holds: two tables, two objects (one empty) and the config dump."
  def entries do
    [
      %{
        begin: %{
          path: "app_db/projects",
          source: "app_db",
          table: "projects",
          columns: [%{name: "id", type: "uuid"}, %{name: "name", type: "text"}],
          scope: "org",
          schemaVersion: "20261130120000"
        },
        data: [
          {:rows, [[<<1::128>>, "Shop"], [<<2::128>>, "Blog"]]},
          {:rows, [[<<3::128>>, "Ünïcode ✓"]]}
        ]
      },
      %{
        begin: %{
          path: "analytics/events",
          source: "analytics",
          table: "events",
          columns: [
            %{name: "seq", type: "u64"},
            %{name: "event", type: "string"},
            %{name: "ts", type: "datetime64_us"},
            %{name: "user_id", type: "nullable_string"},
            %{name: "props", type: "json"}
          ],
          scope: "env",
          schemaVersion: 34
        },
        data: [
          {:rows,
           for(
             i <- 1..500,
             do: [i, "evt_#{rem(i, 7)}", 1_764_460_800_000_000 + i, nil, ~s({"k":#{i}})]
           )}
        ],
        end_meta: %{sample: "sha256:" <> String.duplicate("0", 64)}
      },
      %{
        begin: %{path: "objects/org_x/prj_x/env_x/attachments/a.bin", source: "objects"},
        data: [:binary.copy(<<0, 1, 2, 3>>, 5000), "tail"]
      },
      %{begin: %{path: "objects/empty", source: "objects"}, data: []},
      %{
        begin: %{path: "config/instance.json", source: "config"},
        data: [~s({"KET_HTTP_PORT":"8080"})]
      }
    ]
  end

  @doc "Extra header fields of the fixtures."
  def header do
    %{
      scope: %{kind: "instance"},
      schema: %{
        appDbKind: "sqlite",
        appDb: "20261130120000",
        analyticsKind: "duckdb",
        analytics: 34
      },
      contents: %{
        appDb: %{tables: 1, rows: 3},
        analytics: %{mode: "logical", tables: 1, rows: 500}
      },
      consistency: "strict"
    }
  end

  @doc "Writes one fixture combination to `path`."
  def write(path, opts, extra \\ []) do
    Format.write(
      path,
      entries(),
      opts ++ [header: header(), manifest: %{envs: ["env_x"], warnings: []}] ++ extra
    )
  end

  @doc "What `entries` holds, per path: `{:rows, rows}` or `{:raw, bytes}`."
  def content(entries) do
    Map.new(entries, fn %{begin: b, data: data} ->
      case data do
        [{:rows, _} | _] -> {b.path, {:rows, Enum.flat_map(data, &elem(&1, 1))}}
        _ -> {b.path, {:raw, IO.iodata_to_binary(data)}}
      end
    end)
  end

  @doc "A `Format.reduce/4` callback that rebuilds `content/1` from a file."
  def collect({:begin, %{"path" => p, "codec" => "etf"}}, acc), do: Map.put(acc, p, {:rows, []})
  def collect({:begin, %{"path" => p}}, acc), do: Map.put(acc, p, {:raw, ""})

  def collect({:rows, %{"path" => p}, rows}, acc),
    do: Map.update!(acc, p, fn {:rows, r} -> {:rows, r ++ rows} end)

  def collect({:data, %{"path" => p}, bin}, acc),
    do: Map.update!(acc, p, fn {:raw, b} -> {:raw, b <> bin} end)

  def collect(_event, acc), do: acc

  @doc "`bin` with its header JSON replaced by `fun.(header)` (header_len and padding follow; the MAC does not)."
  def rewrite_header(bin, fun) do
    region = Format.region_size()
    <<pre::binary-16, n::32, mac::binary-32, rest::binary>> = bin
    pad = region - 52 - n
    <<json::binary-size(^n), _::binary-size(^pad), body::binary>> = rest
    new = json |> Jason.decode!() |> fun.() |> Jason.encode!()
    m = byte_size(new)
    <<pre::binary, m::32, mac::binary, new::binary, 0::size((region - 52 - m) * 8), body::binary>>
  end

  @doc "`bin` with bit `rem(pos, 8)` of byte `pos` flipped."
  def flip(bin, pos) do
    <<a::binary-size(^pos), byte, b::binary>> = bin
    <<a::binary, Bitwise.bxor(byte, Bitwise.bsl(1, rem(pos, 8))), b::binary>>
  end
end
