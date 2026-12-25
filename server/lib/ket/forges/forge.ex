defmodule Ket.Forges.Forge do
  @moduledoc """
  One forge client (14 §4): the REST calls Ket makes to GitHub, GitLab, Bitbucket Cloud and Data Center, Gitea and
  Forgejo, normalized. `use Ket.Forges.Forge, kind: "github"` also makes the module a `Ket.Integrations.Kind`
  (meta, config schema, test, health, inbound webhook handling through `Ket.Forges.receive/3`).

  Normalized shapes (atom keys): repo `%{full_name, default_branch, private, url}`; branch `%{name, sha,
  protected}`; release `%{id, tag, name, notes, sha, commitish, url, released_at, prerelease, draft, assets}` with
  asset `%{id, name, size, url, digest}`; tag `%{name, sha, message, date}`; CI artifact `%{id, name, size, url,
  run_id, workflow, job, branch, sha, expired, digest}`; commit `%{sha, parent_sha, author_name, author_email,
  committer_email, author, committer, authored_at, message, url}` (`author` and `committer` the accounts the forge knows
  behind them, `t:user/0` or nil). Webhook events (`events/2`): `{:release, release}`, `{:release_deleted, tag}`,
  `{:tags, [tag]}`, `{:deployment, %{environment, sha, url, at}}`, `{:ci_success, %{branch, sha, run_id, at}}`,
  `{:installation, id}`, `{:push, %{branch, sha, user}}` (a branch moved, was created or deleted; user `%{id, login}` or
  nil), `{:pull_request, number}` (it or its reviews changed), `{:recheck, sha}` (someone asked GitHub to run Ket's
  check again), `:sync` (something changed: poll now).

  The write half (14 §7.3, `Ket.GitSource`): `remote/2` (clone URL, page, default branch), `git_auth/1` (the user and
  password of git over HTTPS), `protection/3` (`review`: the forge takes changes of the branch, also from these
  credentials, only through a pull/merge request, false where its API does not say who is exempt; `signed`: it wants signed commits; false when the credentials cannot read the rules),
  `commit_files/3` (one commit through the forge's commit API) and `create_pr/3`. A `t:commit/0` carries the head it
  was made on, which every forge that can checks.

  The life of a pull or merge request (14 §7.5): `pulls/3` (the open ones), `pull/4`, `reviews/3` (the newest verdict of
  each reviewer; `sha` the head it was given on, nil when the forge does not say), `merge_base/3`, `user/2` (an account
  with the email the forge shows of it), `approve/3`, `merge/4`, `close_pull/3`, `post_status/4` (a commit status) and
  `check_run/3` (GitHub Apps only). `opts[:known]` of the first two lists full shas a forge may abbreviate
  (Bitbucket Cloud).

  Moving a project's scripts to an empty repository (14 §7.6): `set_default_branch/3`, `ensure_webhook/3` (a repository
  webhook for `url` signed with `secret`, unless one is there; `:app` when a GitHub App already has its own) and
  `protect_branch/4` (no force pushes or deletion, with `review` changes only through an approved request; a branch
  that has rules keeps them).
  """

  @type inst :: Ket.Integrations.Kind.install()
  @type result(t) :: {:ok, t} | {:error, String.t()}
  @typedoc "`old` is the file's blob id on `parent` (nil for a new file); `content` nil deletes it."
  @type file :: %{
          path: String.t(),
          mode: String.t(),
          content: binary() | nil,
          old: String.t() | nil
        }
  @typedoc "`create`: `branch` does not exist yet and starts at `parent`."
  @type commit :: %{
          branch: String.t(),
          parent: String.t(),
          create: boolean(),
          message: String.t(),
          author: %{name: String.t(), email: String.t()},
          files: [file()]
        }

  @typedoc "`id` is stable, `login` can change; `email` nil when the forge does not show it."
  @type user :: %{id: String.t(), login: String.t(), email: String.t() | nil}
  @typedoc "`sha` is the head; `fork`: it comes from another repository; `version` is Data Center's lock."
  @type pull :: %{
          number: pos_integer(),
          url: String.t() | nil,
          title: String.t() | nil,
          state: :open | :merged | :closed,
          draft: boolean(),
          fork: boolean(),
          source: String.t(),
          target: String.t(),
          sha: String.t(),
          author: user() | nil,
          merge_sha: String.t() | nil,
          merged_by: user() | nil,
          merge_base: String.t() | nil,
          version: integer() | nil
        }
  @type review :: %{
          user: user(),
          state: :approved | :changes_requested,
          sha: String.t() | nil,
          at: DateTime.t() | nil
        }

  @callback auth(inst()) :: result([{String.t(), String.t()}])
  @callback base(inst()) :: String.t()
  @callback repos(inst(), keyword()) :: result([map()])
  @callback branches(inst(), String.t(), keyword()) :: result([map()])
  @callback tags(inst(), String.t(), keyword()) :: result([map()])
  @callback releases(inst(), String.t(), keyword()) ::
              {:ok, [map()], String.t() | nil} | {:ok, :not_modified} | {:error, String.t()}
  @callback tag_sha(inst(), String.t(), String.t()) :: result(String.t() | nil)
  @callback ci_artifacts(inst(), String.t(), keyword()) :: result([map()])
  @callback downloads(inst(), String.t(), keyword()) :: result([map()])
  @callback compare(inst(), String.t(), String.t() | nil, String.t()) ::
              {:ok, [map()], boolean()} | {:error, String.t()}
  @callback commit_paths(inst(), String.t(), String.t()) :: result([String.t()])
  @callback events(%{String.t() => String.t()}, map() | nil) :: [term()]
  @callback repo_of(map()) :: String.t() | nil
  @callback poll_seconds() :: pos_integer()
  @callback check(inst()) :: map()
  @callback remote(inst(), String.t()) ::
              result(%{
                clone_url: String.t(),
                web_url: String.t() | nil,
                default_branch: String.t() | nil
              })
  @callback git_auth(inst()) :: result({String.t(), String.t()})
  @callback protection(inst(), String.t(), String.t()) ::
              result(%{review: boolean(), signed: boolean()})
  @callback commit_files(inst(), String.t(), commit()) :: result(String.t())
  @callback create_pr(inst(), String.t(), %{
              title: String.t(),
              body: String.t(),
              source: String.t(),
              target: String.t()
            }) :: result(%{number: pos_integer(), url: String.t() | nil})
  @callback pulls(inst(), String.t(), keyword()) :: result([pull()])
  @callback pull(inst(), String.t(), pos_integer(), keyword()) :: result(pull())
  @callback reviews(inst(), String.t(), pull()) :: result([review()])
  @callback merge_base(inst(), String.t(), pull()) :: result(String.t())
  @callback user(inst(), %{id: String.t() | nil, login: String.t() | nil}) :: result(user())
  @callback approve(inst(), String.t(), pull()) :: result(term())
  @callback merge(inst(), String.t(), pull(), String.t() | nil) :: result(String.t() | nil)
  @callback close_pull(inst(), String.t(), pull()) :: result(term())
  @callback post_status(inst(), String.t(), String.t(), %{
              context: String.t(),
              state: :pending | :success | :failure | :error,
              description: String.t(),
              url: String.t()
            }) :: result(term())
  @callback check_run(inst(), String.t(), map()) :: :unsupported | result(term())
  @callback set_default_branch(inst(), String.t(), String.t()) :: result(term())
  @callback ensure_webhook(inst(), String.t(), %{url: String.t(), secret: String.t()}) ::
              result(:created | :exists | :app)
  @callback protect_branch(inst(), String.t(), String.t(), boolean()) :: result(term())

  @doc "The items of a paged rule list; one the credentials cannot read counts as empty."
  @spec rules(result([map()]) | {:ok, [map()], map()}) :: [map()]
  def rules({:ok, list, _meta}), do: list
  def rules({:ok, list}) when is_list(list), do: list
  def rules(_unreadable), do: []

  @doc """
  The newest verdict of each reviewer from `reviews` (oldest first, state `:approved`, `:changes_requested` or
  `:dismissed`, which takes the earlier one back).
  """
  @spec verdicts([map()]) :: [review()]
  def verdicts(reviews) do
    reviews
    |> Enum.reduce(%{}, fn r, acc ->
      if r.state == :dismissed, do: Map.delete(acc, r.user.id), else: Map.put(acc, r.user.id, r)
    end)
    |> Map.values()
  end

  @doc "`text` cut to the `max` characters a forge takes."
  @spec cut(String.t(), pos_integer()) :: String.t()
  def cut(text, max),
    do: if(String.length(text) > max, do: String.slice(text, 0, max - 3) <> "...", else: text)

  @doc "`message` with the member as co-author, for a commit the forge itself authors and signs."
  @spec co_authored(commit()) :: String.t()
  def co_authored(c),
    do:
      String.trim_trailing(c.message) <>
        "\n\nCo-authored-by: #{c.author.name} <#{c.author.email}>\n"

  @doc "`:exists` when one of `hooks` (a page of the forge's list) goes to `url`, else `:created` once `create` did it."
  @spec hook(result([map()]) | {:ok, [map()], map()}, String.t(), (-> result(term()))) ::
          result(:created | :exists)
  def hook(hooks, url, create) do
    here? = fn h -> url in [h["url"], get_in(h, ["config", "url"])] end

    with list when is_list(list) <- listed(hooks),
         false <- Enum.any?(list, here?),
         {:ok, _} <- create.() do
      {:ok, :created}
    else
      true -> {:ok, :exists}
      {:error, _} = e -> e
    end
  end

  defp listed({:ok, list, _meta}), do: list
  defp listed(error), do: error

  @doc false
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Ket.Forges.Forge
      @behaviour Ket.Integrations.Kind

      @forge_kind Keyword.fetch!(opts, :kind)

      @impl Ket.Integrations.Kind
      def capabilities, do: ["release_source", "artifact_source", "git_source"]

      @impl Ket.Integrations.Kind
      def test(inst, _opts), do: Ket.Forges.test(__MODULE__, inst)

      @impl Ket.Integrations.Kind
      def health(inst, _opts), do: Ket.Forges.health(__MODULE__, inst)

      @impl Ket.Integrations.Kind
      def receive(inst, request, _opts), do: Ket.Forges.receive(__MODULE__, inst, request)

      @impl Ket.Forges.Forge
      def poll_seconds, do: 300

      @impl Ket.Forges.Forge
      def check(_inst), do: %{}

      @impl Ket.Forges.Forge
      def downloads(_inst, _repo, _opts), do: {:error, "#{@forge_kind} has no Downloads"}

      @impl Ket.Integrations.Kind
      def validate(_config, _creds), do: :ok

      @impl Ket.Forges.Forge
      def check_run(_inst, _repo, _run), do: :unsupported

      defoverridable poll_seconds: 0,
                     check: 1,
                     downloads: 3,
                     health: 2,
                     validate: 2,
                     check_run: 3
    end
  end
end
