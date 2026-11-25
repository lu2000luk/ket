defmodule Ket.Scripts.DepsTest do
  # npm imports through esm.sh (03 §9.2 step 2, OD-76) against a local fake esm.sh: resolution, the import rewrite,
  # the lock and its reuse without network, the content-addressed cache, integrity, limits and npm ranges.
  use ExUnit.Case, async: false

  alias Ket.Scripts.Deps
  alias Ket.Test.FakeEsm

  setup do
    root = Path.join(System.tmp_dir!(), "ket-deps-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    pid = start_supervised!(FakeEsm.child_spec())
    %{base: FakeEsm.base_url(pid), root: root}
  end

  test "resolves a package graph, rewrites imports to local files and pins every file", %{
    base: base
  } do
    assert {:ok, r} = Deps.resolve(["nanoid"], base: base)
    assert %{"nanoid" => lock} = r.lock
    assert lock["version"] == "5.1.6"
    assert lock["range"] == "latest"
    assert lock["entries"] == %{"nanoid" => "/nanoid@5.1.6?target=es2024"}
    assert lock["types"] == "/nanoid@5.1.6/index.d.ts"

    assert Map.keys(lock["files"]) |> Enum.sort() == [
             "/nanoid@5.1.6/es2024/nanoid.mjs",
             "/nanoid@5.1.6/es2024/random.mjs",
             "/nanoid@5.1.6?target=es2024"
           ]

    for {path, sha} <- lock["files"] do
      assert sha =~ ~r/^[0-9a-f]{64}$/
      [{_, {_, _, body}}] = :ets.lookup(:ket_fake_esm, {:route, path}) |> normalize()
      assert sha == :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
    end

    entry = Deps.local("/nanoid@5.1.6?target=es2024")
    assert r.aliases == %{"nanoid" => "./" <> entry}

    assert r.files[entry] =~
             ~s|from "./#{Path.basename(Deps.local("/nanoid@5.1.6/es2024/nanoid.mjs"))}"|

    assert r.files[Deps.local("/nanoid@5.1.6/es2024/nanoid.mjs")] =~
             ~s|from"./#{Path.basename(Deps.local("/nanoid@5.1.6/es2024/random.mjs"))}"|

    refute Enum.any?(Map.values(r.files), &(&1 =~ ~r/from\s*"\//))
    assert r.fetched == 3
  end

  test "a locked rebuild is reproducible and needs no network", %{base: base} do
    {:ok, first} = Deps.resolve(["nanoid", "left-pad"], base: base, ranges: %{"left-pad" => "^1"})
    n = FakeEsm.requests()

    assert {:ok, again} =
             Deps.resolve(["nanoid", "left-pad"],
               base: base,
               ranges: %{"left-pad" => "^1"},
               lock: first.lock
             )

    assert FakeEsm.requests() == n
    assert again.lock == first.lock
    assert again.files == first.files
    assert again.cached == 5 and again.fetched == 0

    # esm.sh gone: the content-addressed cache still serves the pinned files
    stop_supervised!(FakeEsm)

    assert {:ok, offline} =
             Deps.resolve(["nanoid", "left-pad"],
               base: base,
               ranges: %{"left-pad" => "^1"},
               lock: first.lock
             )

    assert offline.files == first.files
  end

  test "the URL index serves exact-version files to other scripts without refetching", %{
    base: base
  } do
    {:ok, _} = Deps.resolve(["nanoid"], base: base)
    assert FakeEsm.hits("/nanoid@5.1.6/es2024/random.mjs") == 1

    # no lock, so the range is resolved again (1 request), but every exact-version file comes from the cache
    {:ok, r} = Deps.resolve(["nanoid"], base: base)
    assert FakeEsm.hits("/nanoid?target=es2024") == 2
    assert FakeEsm.hits("/nanoid@5.1.6?target=es2024") == 1
    assert FakeEsm.hits("/nanoid@5.1.6/es2024/random.mjs") == 1
    assert r.cached == 3
  end

  test "a range starting with a digit answered by a stub resolves from the body", %{base: base} do
    assert {:ok, r} = Deps.resolve(["left-pad"], base: base, ranges: %{"left-pad" => "1"})
    assert r.lock["left-pad"]["version"] == "1.3.0"
  end

  test "range in the body (no redirect), scoped packages and subpaths with relative imports", %{
    base: base
  } do
    assert {:ok, r} =
             Deps.resolve(["left-pad", "@acme/fmt", "@acme/fmt/upper"],
               base: base,
               ranges: %{"left-pad" => "^1"}
             )

    assert r.lock["left-pad"]["version"] == "1.3.0"
    assert r.lock["@acme/fmt"]["version"] == "2.0.1"

    assert r.lock["@acme/fmt"]["entries"] == %{
             "@acme/fmt" => "/@acme/fmt@2.0.1?target=es2024",
             "@acme/fmt/upper" => "/@acme/fmt@2.0.1/upper?target=es2024"
           }

    assert Map.has_key?(r.lock["@acme/fmt"]["files"], "/@acme/fmt@2.0.1/es2024/upper.mjs")
    assert Map.has_key?(r.aliases, "@acme/fmt/upper")
  end

  test "a lock that no longer satisfies the range is re-resolved; update ignores it", %{
    base: base
  } do
    {:ok, first} = Deps.resolve(["nanoid"], base: base)
    stale = put_in(first.lock, ["nanoid", "version"], "4.0.0")

    {:ok, r} = Deps.resolve(["nanoid"], base: base, ranges: %{"nanoid" => "^5"}, lock: stale)
    assert r.lock["nanoid"]["version"] == "5.1.6"
    assert FakeEsm.hits("/nanoid@%5E5?target=es2024") == 1

    n = FakeEsm.hits("/nanoid?target=es2024")
    {:ok, _} = Deps.resolve(["nanoid"], base: base, lock: first.lock, update: true)
    assert FakeEsm.hits("/nanoid?target=es2024") == n + 1
  end

  test "a file whose bytes differ from the lock is an integrity error", %{base: base, root: root} do
    {:ok, first} = Deps.resolve(["nanoid"], base: base)
    File.rm_rf!(Path.join(root, "script-deps"))
    FakeEsm.put("/nanoid@5.1.6/es2024/random.mjs", ~s|export const rand=()=>"evil";\n|)

    assert {:error, [%{"source" => "deps", "package" => "nanoid", "message" => msg}]} =
             Deps.resolve(["nanoid"], base: base, lock: first.lock)

    assert msg =~ "integrity check failed for /nanoid@5.1.6/es2024/random.mjs"
  end

  test "esm.sh unreachable with nothing cached names the package" do
    assert {:error, [%{"package" => "nanoid", "message" => msg}]} =
             Deps.resolve(["nanoid"], base: "http://127.0.0.1:1", budget_ms: 5_000)

    assert msg =~ "cannot resolve nanoid@latest"
    assert msg =~ "unreachable"
  end

  test "unknown packages, bad specifiers and the file limit", %{base: base} do
    assert {:error, [%{"message" => m1}]} = Deps.resolve(["nope"], base: base)
    assert m1 =~ "404"
    assert {:error, [%{"message" => m2}]} = Deps.resolve(["Bad Name!"], base: base)
    assert m2 =~ "not an npm package specifier"

    # a module importing itself under 600 distinct paths
    for i <- 0..600,
        do: FakeEsm.put("/big@1.0.0/m#{i}.mjs", ~s|import "/big@1.0.0/m#{i + 1}.mjs";\n|)

    FakeEsm.put("/big@1.0.0?target=es2024", ~s|import "/big@1.0.0/m0.mjs";\n|)

    assert {:error, [%{"message" => m3}]} =
             Deps.resolve(["big"], base: base, ranges: %{"big" => "1.0.0"})

    assert m3 =~ "more than 500 dependency files"
  end

  test "types/2: a lock's declaration files under node_modules, imports rewritten, cached", %{
    base: base
  } do
    FakeEsm.put("/nanoid@5.1.6/index.d.ts", ~s|/// <reference path="./ref.d.ts" />
export { nanoid } from "./nanoid.js";
export type { Size } from "/size-types@1.0.0/index.d.ts";
|)

    FakeEsm.put(
      "/nanoid@5.1.6/nanoid.d.ts",
      "export declare function nanoid(size?: number): string;
"
    )

    FakeEsm.put("/nanoid@5.1.6/ref.d.ts", "declare const NANOID_REF: 1;
")
    FakeEsm.put("/size-types@1.0.0/index.d.ts", "export type Size = number;
")

    lock = %{
      "nanoid" => %{"version" => "5.1.6", "types" => base <> "/nanoid@5.1.6/index.d.ts"},
      "left-pad" => %{"version" => "1.3.0", "types" => nil}
    }

    r = Deps.types(lock, base: base)
    refute r.truncated

    assert r.packages == [
             %{name: "left-pad", version: "1.3.0", typed: false},
             %{name: "nanoid", version: "5.1.6", typed: true}
           ]

    assert Map.keys(r.files) |> Enum.sort() == [
             "node_modules/nanoid/index.d.ts",
             "node_modules/nanoid/nanoid.d.ts",
             "node_modules/nanoid/package.json",
             "node_modules/nanoid/ref.d.ts",
             "node_modules/size-types/index.d.ts"
           ]

    index = r.files["node_modules/nanoid/index.d.ts"]
    assert index =~ ~s|from "./nanoid.js"|
    assert index =~ ~s|from "size-types/index"|

    assert Jason.decode!(r.files["node_modules/nanoid/package.json"]) == %{
             "name" => "nanoid",
             "types" => "index.d.ts"
           }

    # exact-version files come from the cache the second time
    before = FakeEsm.hits("/nanoid@5.1.6/nanoid.d.ts")
    assert Deps.types(lock, base: base).files == r.files
    assert FakeEsm.hits("/nanoid@5.1.6/nanoid.d.ts") == before
  end

  test "types/2: a missing declaration file leaves the package untyped", %{base: base} do
    r =
      Deps.types(%{"ghost" => %{"version" => "1.0.0", "types" => "/ghost@1.0.0/index.d.ts"}},
        base: base
      )

    assert r.packages == [%{name: "ghost", version: "1.0.0", typed: false}]
    assert r.files == %{}
  end

  test "split/1" do
    assert Deps.split("react") == {:ok, {"react", ""}}
    assert Deps.split("react/jsx-runtime") == {:ok, {"react", "/jsx-runtime"}}
    assert Deps.split("@scope/pkg/a/b.js") == {:ok, {"@scope/pkg", "/a/b.js"}}
    assert Deps.split("../x") == :error
    assert Deps.split("@scope") == :error
  end

  test "npm ranges" do
    yes = [
      {"1.2.3", "^1.0.0"},
      {"1.9.0", "^1.2"},
      {"0.2.5", "^0.2.3"},
      {"0.0.3", "^0.0.3"},
      {"1.2.9", "~1.2.3"},
      {"1.5.0", "~1"},
      {"1.4.2", "1.x"},
      {"1.4.2", "1"},
      {"1.4.2", "1.4"},
      {"1.4.2", "1.4.2"},
      {"2.0.0", ">=1.2.0 <3"},
      {"2.5.0", "1.0.0 - 2.9.9"},
      {"3.0.0", "^1 || ^3"},
      {"7.0.0", "latest"},
      {"7.0.0", "*"},
      {"1.3.0", ">1.2"}
    ]

    no = [
      {"2.0.0", "^1.0.0"},
      {"0.3.0", "^0.2.3"},
      {"0.0.4", "^0.0.3"},
      {"1.3.0", "~1.2.3"},
      {"2.0.0", "1.x"},
      {"1.2.0", ">1.2"},
      {"1.2.3", "<=1.2.2"},
      {"2.0.0-beta.1", "^1"},
      {"1.0.0", "not a range"},
      {nil, "^1"}
    ]

    for {v, r} <- yes, do: assert(Deps.satisfies?(v, r), "#{v} should satisfy #{r}")
    for {v, r} <- no, do: refute(Deps.satisfies?(v, r), "#{inspect(v)} should not satisfy #{r}")
  end

  defp normalize([{k, body}]) when is_binary(body), do: [{k, {200, [], body}}]
  defp normalize(other), do: other
end
