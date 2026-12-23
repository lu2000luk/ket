defmodule Ket.GitSource.Suite do
  @moduledoc """
  The test cases a script directory carries, for `Ket.GitSource.Checks` (14 §7.5): `scripts/<slug>/ket.tests.json`,

      {"cases": [{"name", "hook", "ctx", "mocks", "deadline_ms",
                  "expect": {"status", "result", "effects", "would_do"}}]}

  Each case is one dry run of the built version (`Ket.Scripts.Replay`, bridge `mock`: no write, no read, no secret; of
  the environment it sees the config vars), like Op `scripts.test`. `expect.status` is `ok` when left out; `result`
  must hold what is given (objects may have more keys), `effects` and `would_do` an entry like every one given.

  Cases of one commit share `test_timeout_s`; one that did not get its turn fails. An external script (12 §5) has no dry
  run, and an Elixir script would run inside Ket before anybody reviewed it, so their cases are skipped.
  """
  alias Ket.{Error, GitSource, Tenancy}
  alias Ket.Scripts.{Capabilities, External, GitDeploy, Replay, Version}

  @file_name "ket.tests.json"

  @doc "The name of the file."
  def file_name, do: @file_name

  @doc """
  The cases of the script directories `dirs` (`Ket.Scripts.GitDeploy.versions/3`) of `project`: `[{dir, cases}]`, cases
  `{:ok, list}` or `{:error, why}`; directories without the file are left out.
  """
  @spec cases(String.t(), [map()]) :: [{map(), {:ok, [map()]} | {:error, String.t()}}]
  def cases(project_id, dirs) do
    for d <- dirs,
        text = GitDeploy.dir_file(project_id, d.tree, @file_name),
        do: {d, parse(text)}
  end

  @doc false
  def parse(text) do
    max = Application.get_env(:ket, :boot, [])[:git_test_max_cases] || 200

    with {:ok, %{"cases" => list}} when is_list(list) <- Jason.decode(text),
         :ok <- count(length(list), max),
         nil <- Enum.find(list, &(not valid?(&1))) do
      {:ok, list}
    else
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, %Jason.DecodeError{} = e} -> {:error, "it is not JSON: #{Exception.message(e)}"}
      {:ok, _} -> {:error, ~s(it must be {"cases": [...]})}
      bad -> {:error, "a case needs a hook (string) and a ctx (object): #{short(bad)}"}
    end
  end

  defp count(n, max) when n <= max, do: :ok

  defp count(n, max),
    do:
      {:error,
       "#{n} cases, at most #{max} are allowed: remove some, or raise KET_GIT_TEST_MAX_CASES"}

  defp valid?(%{"hook" => h, "ctx" => %{}} = c) when is_binary(h),
    do: maps?([c["expect"], c["mocks"]]) and time?(c["deadline_ms"]) and expect?(c["expect"])

  defp valid?(_), do: false

  defp maps?(list), do: Enum.all?(list, &(&1 == nil or is_map(&1)))
  defp time?(ms), do: ms == nil or (is_integer(ms) and ms > 0)
  defp expect?(e), do: Enum.all?([e["effects"], e["would_do"]], &(&1 == nil or is_list(&1)))

  @doc """
  Runs `suites` (`cases/2`) against `env` (nil: the project's first that is not production) within `budget_ms`:
  `%{passed, failed: [%{slug, name, why}], skipped: [slug]}`.
  """
  @spec run(map(), map() | nil, [{map(), term()}], pos_integer()) :: map()
  def run(_project, _env, [], _budget_ms), do: %{passed: 0, failed: [], skipped: []}

  def run(project, env, suites, budget_ms) do
    env = env || test_env(project.id)
    target = %{org_id: project.org_id, project_id: project.id, env_id: env.id}
    stop = System.monotonic_time(:millisecond) + budget_ms

    results =
      for {dir, cases} <- suites, r <- suite(target, dir, cases, stop), do: r

    %{
      passed: Enum.count(results, &(&1 == :ok)),
      failed: for(%{} = f <- results, do: f),
      skipped: for({:skipped, slug} <- results, do: slug)
    }
  end

  defp test_env(project_id) do
    envs = Tenancy.list_environments(project_id)
    Enum.find(envs, hd(envs), &(&1.kind != :production))
  end

  defp suite(_target, dir, {:error, why}, _stop),
    do: [%{slug: dir.slug, name: @file_name, why: why}]

  # its build is the failure to show
  defp suite(_target, %{version: v}, _cases, _stop) when v == nil or v.status != :ready, do: []

  defp suite(target, dir, {:ok, cases}, stop) do
    if dir.version.elixir_module != nil or External.version?(dir.version),
      do: [{:skipped, dir.slug}],
      else: for({c, i} <- Enum.with_index(cases, 1), do: one(target, dir, c, i, stop))
  end

  defp one(target, dir, c, i, stop) do
    left = stop - System.monotonic_time(:millisecond)

    why =
      if left > 0,
        do: check(run_case(target, dir, c, left), c["expect"] || %{}),
        else: "it did not run: the commit's cases took longer than test_timeout_s"

    if why, do: %{slug: dir.slug, name: name(c, i), why: why}, else: :ok
  end

  defp name(%{"name" => n}, _i) when is_binary(n), do: String.slice(n, 0, 200)
  defp name(c, i), do: "case #{i} (#{c["hook"]})"

  defp run_case(target, dir, c, left) do
    input = %{
      version_key: Version.version_key(dir.version, target.env_id),
      capabilities: Capabilities.grants((dir.version.manifest || %{})["capabilities"]),
      script: dir.slug,
      hook: c["hook"],
      fixture: c["ctx"],
      mocks: c["mocks"] || %{},
      bridge: "mock"
    }

    # without one the hook's own deadline applies
    input = if ms = c["deadline_ms"], do: Map.put(input, :deadline_ms, min(ms, left)), else: input
    runner().run(target, input)
  end

  defp runner, do: Application.get_env(:ket, GitSource, [])[:runner] || Replay

  @doc false
  # why `out` is not what `expect` says, or nil
  def check({:error, %Error{message: why}}, _expect), do: why

  def check({:ok, out}, expect) do
    out = out |> Map.take([:status, :result, :effects, :would_do, :error]) |> plain()
    status = expect["status"] || "ok"

    cond do
      out["status"] != status ->
        "status #{out["status"]}, expected #{status}" <> error(out["error"])

      Map.has_key?(expect, "result") and not like?(out["result"], expect["result"]) ->
        "result #{short(out["result"])}, expected #{short(expect["result"])}"

      e = missing(out["effects"], expect["effects"]) ->
        "no effect like #{short(e)}"

      e = missing(out["would_do"], expect["would_do"]) ->
        "no write like #{short(e)}"

      true ->
        nil
    end
  end

  defp plain(x), do: x |> Jason.encode!() |> Jason.decode!()

  defp error(%{"message" => m}) when is_binary(m), do: ": " <> String.slice(m, 0, 300)
  defp error(_), do: ""

  defp missing(got, expected),
    do: Enum.find(expected || [], fn e -> not Enum.any?(got || [], &like?(&1, e)) end)

  defp like?(got, %{} = want) when is_map(got),
    do: Enum.all?(want, fn {k, v} -> Map.has_key?(got, k) and like?(got[k], v) end)

  defp like?(got, want) when is_list(got) and is_list(want),
    do: length(got) == length(want) and Enum.zip_with(got, want, &like?/2) |> Enum.all?()

  defp like?(got, want), do: got == want

  defp short(x), do: x |> Jason.encode!() |> String.slice(0, 300)
end
