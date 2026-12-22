defmodule Ket.Legal.RepoSource do
  @moduledoc """
  Legal templates in the project's git repository (22 §12): the files of `legal/` (`Ket.Legal.Source`). Each environment
  uses what its deployed commit (`refs/ket/deployed/<env>`) holds, like repo message templates (05 §11.5.1): the
  deploy is the review and the pin, and a document records the template version and its commit.

  A `Ket.Scripts.GitDeploy` plugin: `check_tree/3` refuses a push to an env branch whose `legal/` files are not valid,
  `deployed/2` gives each file its `legal_templates` row and version once the commit is live. The row is shared by all
  environments and shows the file of the default one (`Ket.Legal.Facts.env/2`) while that one has it.
  """
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Git.{Object, Store}
  alias Ket.Legal.{Builtin, Facts, Render, Source, Template, Templates}
  alias Ket.Scripts.GitDeploy

  import Ecto.Query, only: [from: 2]

  @dir "legal"

  @doc "The version of repo template `t` that `env` has deployed."
  @spec version(Template.t(), struct()) ::
          {:ok, Ket.Legal.TemplateVersion.t()} | {:error, Error.t()}
  def version(t, env) do
    with sha when sha != nil <- deployed_sha(env),
         {:ok, items} <- load(env.project_id, sha),
         %{} = item <- Enum.find(items, &(&1.key == t.key)) do
      lead? = lead?(env, t.key)

      Repo.transact_write(fn ->
        {_t, v} = Templates.put_item(t.project_id, "repo", item, Object.hex(sha), lead?: lead?)
        {:ok, v}
      end)
    else
      {:error, {file, message}} ->
        {:error, Error.new(:invalid_input, "#{@dir}/#{file} #{message}")}

      _ ->
        {:error,
         Error.new(
           :not_found,
           "#{@dir}/#{t.key}.md is not deployed to #{env.slug}: deploy a commit that has it, or pick an environment " <>
             "that does"
         )}
    end
  end

  @doc "The slugs of the environments whose deployed commit has template `t`."
  @spec envs(Template.t()) :: [String.t()]
  def envs(t) do
    for env <- Tenancy.list_environments(t.project_id),
        sha = deployed_sha(env),
        Map.has_key?(entries(t.project_id, sha), t.key <> ".md"),
        do: env.slug
  end

  # whether `env` decides what the shared row of `key` shows
  defp lead?(env, key) do
    {:ok, default} = Facts.env(env.project_id, nil)

    default.id == env.id or
      case deployed_sha(default) do
        nil -> true
        sha -> not Map.has_key?(entries(env.project_id, sha), key <> ".md")
      end
  end

  defp deployed_sha(env) do
    with %{} = repo <- Store.get_repo(env.project_id),
         %{sha: sha} <- Store.ref(repo, GitDeploy.deployed_ref(env.slug)) do
      sha
    else
      _ -> nil
    end
  end

  # the templates of `legal/` at a commit
  defp load(pid, commit) do
    max = Templates.max_kb() * 1024

    files =
      for {name, sha} <- entries(pid, commit), into: %{} do
        case Store.body(pid, sha) do
          {:ok, :blob, bin} when byte_size(bin) <= max -> {name, bin}
          {:ok, :blob, _} -> {name, :too_large}
          _ -> {name, ""}
        end
      end

    case Enum.find(files, &match?({_, :too_large}, &1)) do
      nil ->
        Source.parse(files)

      {name, _} ->
        {:error, {name, "is over #{Templates.max_kb()} KiB (KET_LEGAL_TEMPLATE_MAX_KB)"}}
    end
  end

  # %{file name => blob id} of `legal/` at `commit`
  defp entries(pid, commit) do
    with {:ok, :commit, body} <- Store.body(pid, commit),
         {:ok, c} <- Object.parse_commit(body),
         {:ok, root} <- tree(pid, c.tree),
         {"40000", _, sha} <- Enum.find(root, &(elem(&1, 1) == @dir)),
         {:ok, files} <- tree(pid, sha) do
      for {mode, name, sha} <- files, mode in ["100644", "100755"], into: %{}, do: {name, sha}
    else
      _ -> %{}
    end
  end

  defp tree(pid, sha) do
    with {:ok, :tree, body} <- Store.body(pid, sha), do: Object.parse_tree(body)
  end

  # --- Ket.Scripts.GitDeploy plugin -----------------------------------------------------------------------------------

  @doc "`:ok`, or `{:ng, message}` naming the first `legal/` file of `commit` that is not a valid template."
  @spec check_tree(String.t(), map() | nil, binary()) :: :ok | {:ng, String.t()}
  # free branches (env nil) are not checked: templates are used from env deploys only
  def check_tree(_pid, nil, _commit), do: :ok

  def check_tree(pid, _env, commit) do
    case load(pid, commit) do
      {:ok, items} -> Enum.find_value(items, :ok, &item_error(pid, &1))
      {:error, {file, message}} -> {:ng, "legal template invalid: #{@dir}/#{file} #{message}"}
    end
  end

  defp item_error(pid, item) do
    file = "#{@dir}/#{item.key}.md"

    cond do
      String.starts_with?(item.key, Builtin.prefix()) ->
        {:ng,
         "legal template invalid: #{file}: names starting with #{Builtin.prefix()} are Ket's own"}

      taken?(pid, item.key) ->
        {:ng,
         "legal template invalid: #{file}: #{item.key} is a template stored in Ket, rename one of them"}

      true ->
        case Render.check(item.content, item.type, item.audience) do
          :ok -> nil
          {:error, e} -> {:ng, "legal template invalid: #{file}: #{first(e)}"}
        end
    end
  end

  defp taken?(pid, key) do
    Repo.exists?(
      from(t in Template,
        where:
          t.project_id == ^pid and t.key == ^key and t.source != "repo" and is_nil(t.deleted_at)
      )
    )
  end

  defp first(%Error{details: %{errors: [%{locale: loc, message: m} | _]}}) when is_binary(loc),
    do: "#{loc}: #{m}"

  defp first(%Error{details: %{errors: [%{message: m} | _]}}), do: m
  defp first(e), do: e.message

  @doc "Registers the templates of the commit `env` now runs."
  @spec deployed(map(), binary()) :: :ok
  def deployed(env, commit) do
    with {:ok, items} <- load(env.project_id, commit) do
      for item <- items, not taken?(env.project_id, item.key) do
        Templates.put_item(env.project_id, "repo", item, Object.hex(commit),
          lead?: lead?(env, item.key)
        )
      end
    end

    :ok
  end
end
