defmodule Ket.Forges.WebhooksTest do
  # Forge webhooks on an install's inbound endpoint (14 §4.3, #265): GitHub's x-hub-signature-256, GitLab's secret
  # token and 19.1 signing token (Standard Webhooks headers), Bitbucket's x-hub-signature and Gitea's signature;
  # valid, wrong-secret and replayed deliveries, oversized payloads kept as a sync trigger, and the GitHub App
  # manifest flow. Oban and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Forges, Integrations, Webhooks}
  alias Ket.Forges.GitHubApp
  alias Ket.Integrations.Integration
  alias Ket.Test.{ConnectorsFixture, FakeForge}

  setup do
    fake = FakeForge.start()

    Application.put_env(:ket, Ket.Forges,
      allow_http: true,
      allow_hosts: ["127.0.0.1"],
      max_wait_ms: 0
    )

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    on_exit(fn ->
      FakeForge.stop(fake)
      Application.delete_env(:ket, Ket.Forges)
    end)

    c = ConnectorsFixture.tenancy()
    Map.merge(c, %{fake: fake, t: %{org_id: c.org, project_id: c.project}})
  end

  defp all_enqueued(opts), do: Oban.Testing.all_enqueued([repo: Repo.impl()] ++ opts)

  defp enqueued?(worker, args),
    do:
      Enum.any?(all_enqueued(worker: worker), fn j ->
        Enum.all?(args, fn {k, v} -> j.args[k] == v end)
      end)

  defp install(c, kind, config, creds \\ %{"token" => "t"}) do
    {:ok, i, secret} =
      Integrations.create(
        c.t,
        %{
          kind: kind,
          name: kind,
          config: Map.put(config, "base_url", c.fake.url),
          credentials: creds
        },
        "test"
      )

    {i, secret}
  end

  defp deliver(i, headers, body),
    do:
      Webhooks.receive_incoming(
        Integrations.inbound(i),
        headers,
        body,
        Integrations.inbound_opts(i)
      )

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data) |> Base.encode16(case: :lower)

  test "GitHub: x-hub-signature-256 valid, wrong secret, replayed delivery dropped", c do
    {i, secret} = install(c, "github", %{"auth" => "token"})
    body = Jason.encode!(FakeForge.fixture("github/webhook_release"))

    good = [
      {"x-github-event", "release"},
      {"x-hub-signature-256", "sha256=" <> hmac(secret, body)}
    ]

    assert {:ok, args, period} = deliver(i, good, body)
    assert args.verified == "github"
    assert {:ok, %Oban.Job{conflict?: false}} = Integrations.enqueue_receive(i, args, period)

    # GitHub redelivers with the same signature: the same dedupe key, acknowledged and dropped
    assert {:ok, again, ^period} = deliver(i, good, body)
    assert again.dedupe == args.dedupe
    assert {:ok, %Oban.Job{conflict?: true}} = Integrations.enqueue_receive(i, again, period)

    bad = [
      {"x-github-event", "release"},
      {"x-hub-signature-256", "sha256=" <> hmac("not-the-secret", body)}
    ]

    assert {:error, %Ket.Error{}} = deliver(i, bad, body)
    assert {:error, %Ket.Error{}} = deliver(i, [{"x-github-event", "release"}], body)
  end

  test "GitLab: the secret token, and the signing token's Standard Webhooks headers with replay protection",
       c do
    {i, secret} = install(c, "gitlab", %{})
    body = ~s({"object_kind":"tag_push","project":{"path_with_namespace":"acme/mobile"}})

    plain = [
      {"x-gitlab-event", "Tag Push Hook"},
      {"x-gitlab-token", secret},
      {"idempotency-key", "k-1"}
    ]

    assert {:ok, %{dedupe: d1}, _} = deliver(i, plain, body)
    assert {:ok, %{dedupe: ^d1}, _} = deliver(i, plain, body)

    assert {:error, _} =
             deliver(
               i,
               List.keyreplace(plain, "x-gitlab-token", 0, {"x-gitlab-token", "wrong"}),
               body
             )

    ts = Integer.to_string(System.os_time(:second))
    key = signing_key(secret)
    sig = Base.encode64(:crypto.mac(:hmac, :sha256, key, "msg_1.#{ts}.#{body}"))

    signed = [
      {"x-gitlab-event", "Tag Push Hook"},
      {"webhook-id", "msg_1"},
      {"webhook-timestamp", ts},
      {"webhook-signature", "v1," <> sig}
    ]

    assert {:ok, %{dedupe: d2}, _} = deliver(i, signed, body)
    assert {:ok, %{dedupe: ^d2}, _} = deliver(i, signed, body)
    refute d2 == d1

    stale = List.keyreplace(signed, "webhook-timestamp", 0, {"webhook-timestamp", "1000"})
    assert {:error, _} = deliver(i, stale, body)

    forged =
      List.keyreplace(
        signed,
        "webhook-signature",
        0,
        {"webhook-signature", "v1," <> Base.encode64("x")}
      )

    assert {:error, _} = deliver(i, forged, body)
  end

  defp signing_key("whsec_" <> b64 = s) do
    case Base.decode64(b64) do
      {:ok, k} -> k
      :error -> s
    end
  end

  defp signing_key(s), do: s

  test "Bitbucket x-hub-signature and Gitea x-gitea-signature", c do
    {bb, bb_secret} = install(c, "bitbucket", %{})
    body = ~s({"push":{"changes":[]},"repository":{"full_name":"acme/api"}})

    assert {:ok, _, _} =
             deliver(
               bb,
               [
                 {"x-event-key", "repo:push"},
                 {"x-hub-signature", "sha256=" <> hmac(bb_secret, body)}
               ],
               body
             )

    assert {:error, _} =
             deliver(
               bb,
               [{"x-event-key", "repo:push"}, {"x-hub-signature", "sha256=" <> hmac("x", body)}],
               body
             )

    {gt, gt_secret} = install(c, "gitea", %{})

    assert {:ok, _, _} =
             deliver(
               gt,
               [{"x-gitea-event", "release"}, {"x-gitea-signature", hmac(gt_secret, body)}],
               body
             )

    assert {:error, _} =
             deliver(
               gt,
               [{"x-gitea-event", "release"}, {"x-gitea-signature", hmac("x", body)}],
               body
             )
  end

  test "an oversized forge payload is accepted as a trigger: kept without its body, the sources sync",
       c do
    {i, secret} = install(c, "github", %{"auth" => "token"})

    {:ok, s, _} =
      Forges.put_source(c.t, :release, %{integration: "github", repository: "acme/web"}, "test")

    big =
      Jason.encode!(%{
        "ref" => "refs/tags/v9",
        "repository" => %{"full_name" => "acme/web"},
        "pad" => String.duplicate("x", 60_000)
      })

    headers = [
      {"x-github-event", "push"},
      {"x-hub-signature-256", "sha256=" <> hmac(secret, big)}
    ]

    assert {:ok, args, period} = deliver(i, headers, big)
    assert args.body_b64 == ""
    {:ok, _} = Integrations.enqueue_receive(i, args, period)

    # the job: the payload is gone, so the event is a plain sync of every source of the install
    job_args = args |> Map.put(:int, i.id) |> Jason.encode!() |> Jason.decode!()
    assert :ok = Integrations.perform_receive(job_args)
    assert enqueued?(Ket.Forges.Jobs.Sync, %{"source_id" => s.id})
  end

  test "the GitHub App manifest flow stores the App's keys and its webhook secret", c do
    {i, _} = install(c, "github", %{"auth" => "token"})
    redirect = "https://ket.example.com/settings/integrations/github"

    assert {:ok, %{url: url, manifest: m, state: state, integration_id: id}} =
             GitHubApp.manifest(c.t, "github", %{redirect_url: redirect, owner: "acme"})

    assert id == i.id
    # the fake is the "API"; its web host is the same server
    assert url =~ "/organizations/acme/settings/apps/new?state="
    assert m["redirect_url"] == redirect
    # after the install GitHub leads back to Ket as well
    assert m["setup_url"] == redirect
    assert m["hook_attributes"]["url"] =~ "/hooks/"
    assert m["default_permissions"]["contents"] == "write"
    assert "workflow_run" in m["default_events"]

    FakeForge.route(c.fake, "POST", "/app-manifests/code-1/conversions", fn req ->
      refute Map.has_key?(req.headers, "authorization")

      {201,
       %{
         "id" => 99,
         "slug" => "ket-test",
         "client_id" => "Iv1.99",
         "client_secret" => "cs-99",
         "webhook_secret" => "5f2c0e7a9b1d4c3e8a6f0b2d4e6a8c0e1f3a5b7d",
         "pem" => "-----BEGIN RSA PRIVATE KEY-----\nMIIB\n-----END RSA PRIVATE KEY-----\n",
         "html_url" => "https://github.com/apps/ket-test"
       }}
    end)

    assert {:error, %Ket.Error{code: :invalid_input}} =
             GitHubApp.complete(c.t, state <> "x", "code-1")

    assert {:ok,
            %{
              app_id: "99",
              app_slug: "ket-test",
              install_url: "https://github.com/apps/ket-test/installations/new"
            }} =
             GitHubApp.complete(c.t, state, "code-1")

    i = Repo.get!(Integration, i.id)

    assert %{"auth" => "app", "app_id" => "99", "client_id" => "Iv1.99", "app_slug" => "ket-test"} =
             i.config

    assert Integrations.credential_keys(i) == ["client_secret", "private_key", "token"]

    # the App's webhook secret now verifies deliveries
    body = ~s({"zen":"hi"})
    sig = "sha256=" <> hmac("5f2c0e7a9b1d4c3e8a6f0b2d4e6a8c0e1f3a5b7d", body)

    assert {:ok, _, _} =
             deliver(i, [{"x-github-event", "ping"}, {"x-hub-signature-256", sig}], body)
  end

  test "the installation webhook records the installation id on the install", c do
    {i, _} = install(c, "github", %{"auth" => "token"})
    {:ok, inst, mod} = Forges.install(c.t, i.id)
    body = Jason.encode!(%{"action" => "created", "installation" => %{"id" => 4242}})

    assert {:ok, %{events: 1}} =
             Forges.receive(mod, inst, %{
               headers: %{"x-github-event" => "installation"},
               body: body
             })

    assert Repo.get!(Integration, i.id).cursor["installation_id"] == "4242"
  end
end
