defmodule Ket.AgentEval.FixtureEnv do
  @moduledoc """
  Loads the "Shoply" fixture environment (07 §6, `bench/fixtures/agent_env/`) for one eval case: a fresh org,
  project `shoply`, environments `staging` (the case's) and `prod`, an admin member, the seed's flags created
  through the Ops a member would call, and the agent's models.

  Replay (`provider: {:replay, base_url, case_id}`): the Smart / Fast aliases go to an OpenAI-type provider on
  bench/mock-provider with `x-mock-cassette: <case>`, `ket.agent.small` (the rubric judge) to a second one with
  `x-mock-cassette-part: judge` too. Live (`{:live, api_type, base_url, key, model}`): every mode goes to that one
  provider (`model` nil keeps the OD-66 defaults).
  """
  alias Ket.{Actor, Ops, Repo, Tenancy}
  alias Ket.AI.Providers
  alias Ket.Tenancy.{Member, Membership}

  @seed Path.expand("../../../bench/fixtures/agent_env/flags.json", __DIR__)
  @external_resource @seed

  @doc "Builds the environment; returns `%{org, project, env, prod, admin, provider_key}`."
  def load(provider) do
    n = System.unique_integer([:positive])
    {:ok, org} = Tenancy.create_org(%{slug: "shoply-#{n}", name: "Shoply"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shoply", name: "Shoply"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "staging",
        name: "Staging",
        kind: :staging
      })

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "Production",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "owner#{n}@shoply.example"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "eval-#{n}"}

    seed_flags(admin, prj, env)
    key = models(provider, admin, org, prj, env)
    %{org: org, project: prj, env: env, prod: prod, admin: admin, provider_key: key}
  end

  defp seed_flags(admin, prj, env) do
    %{"flags" => flags} = @seed |> File.read!() |> Jason.decode!()

    for f <- flags do
      {state, attrs} = Map.pop(f, "state")
      {:ok, _} = Ops.run("flags.create", admin, Map.put(attrs, "project_id", prj.id))

      if state,
        do:
          {:ok, _} =
            Ops.run(
              "flags.update",
              admin,
              Map.merge(state, %{"env_id" => env.id, "key" => f["key"]})
            )
    end
  end

  defp models({:replay, base_url, case_id}, admin, org, prj, env) do
    key = "up-eval-secret-#{System.unique_integer([:positive])}"
    agent = provider(org, prj, "eval", :openai, base_url, key, %{"x-mock-cassette" => case_id})

    judge =
      provider(org, prj, "judge", :openai, base_url, key, %{
        "x-mock-cassette" => case_id,
        "x-mock-cassette-part" => "judge"
      })

    set_models(admin, env, %{
      "smart" => {agent, "gpt-mock"},
      "fast" => {agent, "gpt-mock"},
      "small" => {judge, "gpt-mock"}
    })

    key
  end

  defp models({:live, api_type, base_url, key, model}, admin, org, prj, env) do
    id = provider(org, prj, "live", api_type, base_url, key, %{})

    if model,
      do: set_models(admin, env, Map.new(~w(smart fast small), &{&1, {id, model}}))

    key
  end

  defp provider(org, prj, slug, type, base_url, key, headers) do
    {:ok, %{row: row}} =
      Providers.create(
        %{org_id: org.id, project_id: prj.id},
        %{slug: slug, api_type: type, base_url: base_url, api_key: key, headers: headers},
        "eval"
      )

    row.id
  end

  defp set_models(admin, env, models) do
    input =
      Map.new(models, fn {mode, {id, model}} ->
        {mode, %{"provider_id" => id, "upstream_model" => model}}
      end)

    {:ok, _} = Ops.run("agent.settings_update", admin, Map.put(input, "env_id", env.id))
  end
end
