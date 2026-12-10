defmodule Ket.Railway.TokenCheck do
  @moduledoc """
  `railway.token_check` (27 §5.2 step 3): which kind a Railway token is, what it reaches and what it can read.

  1. As a project token (`Project-Access-Token`, `projectToken`): the token names its project and environment; one
     of another project or environment than the expected one (this node's `RAILWAY_*`, or the caller's) is refused.
  2. Else as a bearer token: `me` answers for an account token; a token `me` refuses but `projects` accepts is a
     workspace token; a token refused by both is revoked or mistyped (`invalid_input`, reason `token_rejected`). A
     bearer token that cannot see the expected project (or its environment) is refused.
  3. One probe per capability (`can`: metrics, http_logs, traces, deployments, scale, usage): a "Not Authorized"
     answer or any other failure is `false`.

  The token is never part of the result or of an error.
  """
  alias Ket.Error
  alias Ket.Railway.{Budget, Client, Env}

  @guidance %{
    "project" =>
      "Reaches one environment of one project: Ket's own service and the other services of that environment, " <>
        "with scaling. The least privilege Ket needs.",
    "workspace" =>
      "Reaches every project of one workspace: other environments and projects can be tracked too. A project " <>
        "token is enough for Ket's own environment.",
    "account" =>
      "Reaches every workspace and project of the account. A project token is enough for Ket's own environment."
  }

  @doc """
  Checks `token`. `opts`: `project_id`, `environment_id` (the expected scope; default this node's Railway
  variables), `service_id` (the service the scale probe reads; default this node's), `class`.
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(token, opts \\ []) do
    rw = Env.current() || %{}

    want = %{
      project_id: Keyword.get(opts, :project_id) || rw[:project_id],
      environment_id: Keyword.get(opts, :environment_id) || rw[:environment_id],
      service_id: Keyword.get(opts, :service_id) || rw[:service_id]
    }

    copts = Keyword.take(opts, [:class])

    if not is_binary(token) or String.trim(token) == "" do
      {:error,
       Error.new(:invalid_input, "a Railway token is required", %{reason: "token_required"})}
    else
      token = String.trim(token)

      with {:ok, found} <- identify(token, want, copts),
           :ok <- in_scope(found, want) do
        conn = %{token: token, kind: found.kind}
        scope = %{found | project_id: found.project_id || want.project_id}
        scope = %{scope | environment_id: scope.environment_id || want.environment_id}
        can = probes(conn, scope, want.service_id, copts)
        rate = Budget.state(Budget.key(token))

        {:ok,
         %{
           kind: found.kind,
           project_id: scope.project_id,
           environment_id: scope.environment_id,
           project_name: found[:project_name],
           workspaces: found.workspaces,
           projects_visible: found.projects_visible,
           can: can,
           guidance: @guidance[found.kind],
           rate_limit: %{
             limit: rate.limit,
             remaining: rate.remaining,
             reset_at: iso(rate.reset_at)
           }
         }}
      end
    end
  end

  # --- identify -----------------------------------------------------------------------------------------------------

  defp identify(token, want, copts) do
    case Client.run(%{token: token, kind: "project"}, :project_token, %{}, copts) do
      {:ok, %{"projectToken" => pt}, _} ->
        {:ok,
         %{
           kind: "project",
           project_id: pt["projectId"],
           environment_id: pt["environmentId"],
           project_name: get_in(pt, ["project", "name"]),
           workspaces: workspace(get_in(pt, ["project", "workspaceId"])),
           projects_visible: 1,
           environments: nil
         }}

      {:error, %Error{details: %{reason: "not_authorized"}}} ->
        bearer(token, want, copts)

      {:error, _} = e ->
        e
    end
  end

  defp bearer(token, want, copts) do
    conn = %{token: token, kind: "account"}

    with {:ok, kind, workspaces} <- bearer_kind(conn, copts),
         {:ok, projects} <- projects(conn, copts),
         {:ok, project} <- project(conn, want.project_id, copts) do
      workspaces =
        if workspaces == [],
          do:
            projects
            |> Enum.map(& &1["workspaceId"])
            |> Enum.uniq()
            |> Enum.flat_map(&workspace/1),
          else: workspaces

      {:ok,
       %{
         kind: kind,
         project_id: project && project["id"],
         environment_id: nil,
         project_name: project && project["name"],
         workspaces: workspaces,
         projects_visible: length(projects),
         environments: project && nodes(project["environments"])
       }}
    end
  end

  defp bearer_kind(conn, copts) do
    case Client.run(conn, :me, %{}, copts) do
      {:ok, %{"me" => me}, _} ->
        {:ok, "account", Enum.map(me["workspaces"] || [], &%{id: &1["id"], name: &1["name"]})}

      {:error, %Error{details: %{reason: "not_authorized"}}} ->
        case Client.run(%{conn | kind: "workspace"}, :projects, %{}, copts) do
          {:ok, _, _} -> {:ok, "workspace", []}
          {:error, %Error{details: %{reason: "not_authorized"}}} -> rejected()
          {:error, _} = e -> e
        end

      {:error, _} = e ->
        e
    end
  end

  defp projects(conn, copts) do
    case Client.run(conn, :projects, %{}, copts) do
      {:ok, %{"projects" => p}, _} -> {:ok, nodes(p)}
      {:error, _} = e -> e
    end
  end

  defp project(_conn, nil, _copts), do: {:ok, nil}

  defp project(conn, id, copts) do
    case Client.run(conn, :project, %{"id" => id}, copts) do
      {:ok, %{"project" => p}, _} when is_map(p) ->
        {:ok, p}

      {:error, %Error{code: code}} when code in [:forbidden, :upstream_error] ->
        refuse("project_not_visible", "This token cannot see the Railway project Ket runs in")

      {:error, _} = e ->
        e
    end
  end

  defp rejected,
    do:
      {:error,
       Error.new(
         :invalid_input,
         "Railway did not accept this token (revoked, expired or mistyped)",
         %{
           reason: "token_rejected"
         }
       )}

  # --- scope --------------------------------------------------------------------------------------------------------

  defp in_scope(%{kind: "project"} = f, want) do
    cond do
      want.project_id && f.project_id != want.project_id ->
        refuse("other_project", "This project token belongs to another Railway project")

      want.environment_id && f.environment_id != want.environment_id ->
        refuse(
          "other_environment",
          "This project token belongs to another environment of the project"
        )

      true ->
        :ok
    end
  end

  defp in_scope(%{environments: envs}, want)
       when is_list(envs) and is_binary(want.environment_id) do
    if Enum.any?(envs, &(&1["id"] == want.environment_id)),
      do: :ok,
      else:
        refuse("project_not_visible", "This token cannot see the Railway environment Ket runs in")
  end

  defp in_scope(_found, _want), do: :ok

  defp refuse(reason, message),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}

  # --- probes -------------------------------------------------------------------------------------------------------

  defp probes(conn, %{project_id: p, environment_id: e}, service_id, copts)
       when is_binary(p) and is_binary(e) do
    start = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
    pe = %{"projectId" => p, "environmentId" => e}

    {deployments, deployment_id} =
      case Client.run(conn, :probe_deployments, pe, copts) do
        {:ok, %{"deployments" => d}, _} ->
          {true, d |> nodes() |> List.first() |> then(&(&1 && &1["id"]))}

        _ ->
          {false, nil}
      end

    %{
      metrics: ok?(conn, :probe_metrics, Map.put(pe, "startDate", start), copts),
      deployments: deployments,
      http_logs:
        deployment_id != nil and
          ok?(conn, :probe_http_logs, %{"deploymentId" => deployment_id}, copts),
      traces: ok?(conn, :probe_traces, %{"environmentId" => e}, copts),
      scale:
        service_id != nil and
          ok?(conn, :probe_scale, %{"environmentId" => e, "serviceId" => service_id}, copts),
      usage: ok?(conn, :probe_usage, %{"projectId" => p}, copts)
    }
  end

  defp probes(_conn, _scope, _service, _copts),
    do: %{
      metrics: false,
      deployments: false,
      http_logs: false,
      traces: false,
      scale: false,
      usage: false
    }

  defp ok?(conn, name, vars, copts), do: match?({:ok, _, _}, Client.run(conn, name, vars, copts))

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp nodes(%{"edges" => edges}) when is_list(edges), do: for(%{"node" => n} <- edges, do: n)
  defp nodes(_), do: []

  defp workspace(nil), do: []
  defp workspace(id), do: [%{id: id, name: nil}]

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
