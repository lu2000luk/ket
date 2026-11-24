defmodule Ket.Crashes.SymbolizerTest do
  # The ket-symbolizer sidecar end to end (06 §2.5, #86): the supervised binary over its unix socket, each fixture
  # format uploaded through the artifacts Ops, processed by the job and used by crashes.symbolicate, a malformed
  # upload, and the restart after a kill. Needs the release binary (`cargo build --release` in native/symbolizer;
  # scripts/dmix mounts its target dir); without it the module is skipped. Storage root, Oban and the named
  # symbolizer are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Test

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Crashes.{DebugArtifactUpload, Symbolizer}
  alias Ket.Crashes.Jobs.ProcessArtifact
  alias Ket.Tenancy.{Member, Membership}

  @bin Path.expand("../../../../native/symbolizer/target/release/ket-symbolizer", __DIR__)
  @fixtures Path.expand("../../../../native/symbolizer/tests/fixtures", __DIR__)

  @moduletag :tmp_dir
  if not File.regular?(@bin),
    do: @moduletag(skip: "no #{@bin}: cargo build --release in native/symbolizer")

  setup %{tmp_dir: dir} do
    old = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    on_exit(fn -> Application.put_env(:ket, Ket.Storage, old || []) end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    start_supervised!(
      {Symbolizer.Supervisor,
       bin: @bin, mode: :nocgroup, dir: Path.join(dir, "sym"), threads: 2, cache_bytes: 67_108_864}
    )

    eventually(fn -> match?({:ok, _}, Symbolizer.socket()) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    owner = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    %{
      org: org,
      p: p,
      actor: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp eventually(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  # create_upload → PUT → finalize → the job; returns the upload and its artifacts
  defp upload(c, type, data, extra \\ %{}) do
    {:ok, r} =
      Ops.run(
        "artifacts.create_upload",
        c.actor,
        Map.merge(%{"project_id" => c.p.id, "type" => type}, extra)
      )

    [_, token] = String.split(r.upload_url, "/api/v1/uploads/")
    assert KetWeb.Uploads.call(conn(:put, "/", data), token).status == 200

    {:ok, _} =
      Ops.run("artifacts.finalize", c.actor, %{"project_id" => c.p.id, "upload_id" => r.upload.id})

    assert :ok =
             ProcessArtifact.perform(%Oban.Job{
               args: %{"upload_id" => r.upload.id},
               attempt: 1,
               max_attempts: 5
             })

    u = Repo.get!(DebugArtifactUpload, r.upload.id)

    {:ok, %{artifacts: arts}} =
      Ops.run("artifacts.list", c.actor, %{"project_id" => c.p.id, "upload_id" => u.id})

    {u, arts}
  end

  defp symbolicate(c, event) do
    {:ok, %{status: s, event: e}} =
      Ops.run("crashes.symbolicate", c.actor, %{"project_id" => c.p.id, "event" => event})

    {s, e}
  end

  defp frames(event), do: get_in(event, ["exception", Access.at(0), "stacktrace", "frames"])
  defp fixture(name), do: File.read!(Path.join(@fixtures, name))
  defp hex(n), do: "0x" <> Integer.to_string(n, 16)

  test "the sidecar answers /health with this lifetime's boot nonce", c do
    assert %{running: true, ready: true, version: "0.1.0", restarts: 0, cgroup: false} =
             Symbolizer.status()

    {:ok, sock} = Symbolizer.socket()
    assert {:ok, boot, %{"cache_format" => 1}} = Symbolizer.health(sock, 1_000)
    assert boot == Symbolizer.status().boot

    assert {:ok, %{nodes: [%{ready: true}]}} =
             Ops.run("crashes.symbolizer_status", c.actor, %{"org_id" => c.org.id})
  end

  test "source map bundle: lookup by release + path and by debug id, with source context", c do
    {:ok, {_, zip}} =
      :zip.create(
        ~c"b.zip",
        [
          {~c"manifest.json",
           Jason.encode!(%{
             files: %{
               "assets/coupon.min.js" => %{
                 type: "minified_source",
                 url: "~/assets/coupon.min.js",
                 headers: %{sourcemap: "coupon.min.js.map"}
               },
               "assets/coupon.min.js.map" => %{
                 type: "source_map",
                 url: "~/assets/coupon.min.js.map",
                 headers: %{"debug-id" => "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b"}
               }
             }
           })},
          {~c"assets/coupon.min.js", fixture("coupon.min.js")},
          {~c"assets/coupon.min.js.map", fixture("coupon.min.js.map")}
        ],
        [:memory]
      )

    assert {%{status: "done", artifact_count: 1}, [art]} =
             upload(c, "bundle", zip, %{"release" => "web@1.4.2"})

    assert %{
             kind: "sourcemap",
             path: "~/assets/coupon.min.js",
             release: "web@1.4.2",
             debug_id: "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b",
             features: ["sourcemap", "sources"]
           } = art

    event = %{
      "platform" => "javascript",
      "release" => "web@1.4.2",
      "exception" => [
        %{
          "type" => "TypeError",
          "value" => "empty coupon",
          "stacktrace" => %{
            "frames" => [
              %{
                "abs_path" => "https://app.example.com/assets/coupon.min.js",
                "lineno" => 1,
                "colno" => 139
              },
              %{
                "abs_path" => "https://app.example.com/assets/coupon.min.js",
                "lineno" => 1,
                "colno" => 56,
                "in_app" => true
              }
            ]
          }
        }
      ]
    }

    assert {"ok", e} = symbolicate(c, event)
    assert [%{"function" => "checkout", "lineno" => 10}, top] = frames(e)

    assert %{
             "function" => "applyCoupon",
             "filename" => "src/coupon.ts",
             "lineno" => 4,
             "colno" => 11,
             "symbolicated" => true,
             "in_app" => true,
             "context_line" => ~s{    throw new TypeError("empty coupon");},
             "raw" => %{
               "abs_path" => "https://app.example.com/assets/coupon.min.js",
               "colno" => 56
             }
           } = top

    assert length(top["pre_context"]) == 3

    # by debug id: another release and URL
    by_id =
      event
      |> Map.put("release", "other")
      |> put_in(["exception", Access.at(0), "stacktrace", "frames"], [
        %{
          "abs_path" => "https://cdn.example.com/x.js",
          "lineno" => 1,
          "colno" => 56,
          "debug_id" => "C941D872-B1A3-4E5F-9A1B-2C3D4E5F6A7B"
        }
      ])

    assert {"ok", e} = symbolicate(c, by_id)
    assert [%{"function" => "applyCoupon"}] = frames(e)

    # a minified frame without an artifact
    assert {"missing", _} = symbolicate(c, Map.put(event, "release", "web@9"))
  end

  test "dSYM (Mach-O arm64) and ELF: frames inside their images", c do
    for {type, file, platform, base} <- [
          {"dsym", "crash.dsym", "cocoa", 0x1_0000_0000},
          {"elf", "crash.elf", "native", 0x5555_0000_0000}
        ] do
      assert {%{status: "done"}, [art]} = upload(c, type, fixture(file), %{"name" => file})
      assert "debug" in art.features

      # the entry pcs of the fixture functions, from the golden test (native/symbolizer/tests/golden.rs)
      {checkout, apply_coupon} = if type == "dsym", do: {0x340, 0x368}, else: {0x1146, 0x1129}

      event = %{
        "platform" => platform,
        "debug_meta" => %{
          "images" => [
            %{
              "type" => if(type == "dsym", do: "macho", else: "elf"),
              "debug_id" => art.debug_id,
              "image_addr" => hex(base),
              "image_size" => 1_048_576,
              "code_file" => "/app/crash"
            }
          ]
        },
        "exception" => [
          %{
            "type" => "SIGFPE",
            "stacktrace" => %{
              "frames" => [
                # oldest call first; the last frame is the crashing one, the others are return addresses
                %{"instruction_addr" => hex(0x10)},
                %{"instruction_addr" => hex(base + checkout + 4)},
                %{"instruction_addr" => hex(base + apply_coupon)}
              ]
            }
          }
        ]
      }

      assert {"partial", e} = symbolicate(c, event)
      [outside, caller, crashing] = frames(e)
      assert caller["function"] =~ "checkout"
      assert %{"lineno" => 2, "filename" => "crash.c", "symbolicated" => true} = crashing
      assert crashing["function"] =~ "apply_coupon"
      refute outside["symbolicated"]
    end
  end

  test "Breakpad symbols", c do
    assert {%{status: "done"}, [art]} = upload(c, "breakpad", fixture("crash.sym"))
    assert art.debug_id == "d1e3c1a1-b2c3-4d5e-8f90-a1b2c3d4e5f6"

    event = %{
      "platform" => "native",
      "debug_meta" => %{
        "images" => [
          %{
            "type" => "elf",
            "debug_id" => "D1E3C1A1B2C34D5E8F90A1B2C3D4E5F60",
            "image_addr" => "0x400000",
            "image_size" => 65_536
          }
        ]
      },
      "exception" => [
        %{
          "stacktrace" => %{
            "frames" => [
              %{"instruction_addr" => "0x401185"},
              %{"instruction_addr" => "0x40113a"}
            ]
          }
        }
      ]
    }

    assert {"ok", e} = symbolicate(c, event)

    assert [
             %{"function" => "main", "lineno" => 12},
             %{"function" => "apply_coupon", "lineno" => 4, "abs_path" => "/src/crash.c"}
           ] = frames(e)
  end

  test "ProGuard: classes, methods, lines and an inlined frame", c do
    assert {%{status: "done"}, [art]} = upload(c, "proguard", fixture("mapping.txt"))
    assert art.features == ["mapping", "line_info"]

    event = %{
      "platform" => "java",
      "debug_meta" => %{"images" => [%{"type" => "proguard", "uuid" => art.debug_id}]},
      "exception" => [
        %{
          "type" => "a.d",
          "stacktrace" => %{
            "frames" => [
              %{"module" => "a.c", "function" => "b", "lineno" => 2},
              %{"module" => "a.b", "function" => "a", "lineno" => 5}
            ]
          }
        }
      ]
    }

    assert {"ok", e} = symbolicate(c, event)

    assert [
             %{
               "module" => "com.example.shop.Checkout",
               "function" => "submit",
               "lineno" => 21,
               "filename" => "Checkout.kt"
             },
             %{
               "module" => "com.example.shop.CouponService",
               "function" => "applyCoupon",
               "lineno" => 34
             },
             %{
               "module" => "com.example.shop.CouponService",
               "function" => "validate",
               "lineno" => 40,
               "inlined" => true,
               "raw" => %{"module" => "a.b", "function" => "a"}
             }
           ] = frames(e)
  end

  test "a malformed upload fails with the sidecar's error", c do
    assert {%{status: "failed", error: error}, []} = upload(c, "dsym", "not a debug file")
    assert error =~ "debug file"

    assert {%{status: "failed", error: "the bundle is not a zip file"}, []} =
             upload(c, "bundle", "nope")
  end

  test "a killed sidecar is restarted with a new boot nonce" do
    %{boot: boot} = Symbolizer.status()
    :ok = Symbolizer.kill()
    eventually(fn -> match?(%{ready: true, restarts: 1}, Symbolizer.status()) end)
    assert Symbolizer.status().boot != boot
  end
end
