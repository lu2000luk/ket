defmodule Ket.Ops.AdminTelemetryTest do
  # 08 §8 (#125): admin.telemetry, Ket's own metrics and trace export settings for instance admins
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    %{org: org}
  end

  defp member(c, role) do
    m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-1"}
  end

  test "instance admins see the metric families and the redacted export settings", c do
    prev = Application.get_env(:ket, :boot)
    on_exit(fn -> Application.put_env(:ket, :boot, prev) end)

    Application.put_env(:ket, :boot,
      telemetry_otlp_endpoint: "https://ket:s3cret@otel.example.com",
      telemetry_sample_ratio: 0.2
    )

    :telemetry.execute([:ket, :op, :stop], %{duration: 1_000}, %{op: "telemetry.test", ok: true})

    assert {:error, %{code: :forbidden}} =
             Ops.run("admin.telemetry", member(c, "member"), %{"org_id" => c.org.id})

    assert {:ok, out} =
             Ops.run("admin.telemetry", member(c, "owner"), %{
               "org_id" => c.org.id,
               "prefix" => "ket_op_"
             })

    assert out.otlp == %{
             enabled: true,
             endpoint: "https://ket:[REDACTED]@otel.example.com",
             sample_ratio: 0.2,
             ai_sample_ratio: 0.001
           }

    assert out.node == to_string(node())
    assert Enum.all?(out.metrics, &String.starts_with?(&1.name, "ket_op_"))

    assert %{type: "counter", value: v} =
             Enum.find(out.metrics, &(&1.name == "ket_op_calls_total"))

    assert v >= 1
    refute inspect(out) =~ "s3cret"

    assert {:error, %{code: :invalid_input}} =
             Ops.run("admin.telemetry", member(c, "owner"), %{
               "org_id" => c.org.id,
               "prefix" => "Ket-"
             })
  end
end
