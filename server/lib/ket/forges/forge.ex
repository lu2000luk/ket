defmodule Ket.Forges.Forge do
  @moduledoc """
  One forge client (14 §4): the REST calls Ket makes to GitHub, GitLab, Bitbucket Cloud and Data Center, Gitea and
  Forgejo, normalized. `use Ket.Forges.Forge, kind: "github"` also makes the module a `Ket.Integrations.Kind`
  (meta, config schema, test, health, inbound webhook handling through `Ket.Forges.receive/3`).

  Normalized shapes (atom keys): repo `%{full_name, default_branch, private, url}`; branch `%{name, sha,
  protected}`; release `%{id, tag, name, notes, sha, commitish, url, released_at, prerelease, draft, assets}` with
  asset `%{id, name, size, url, digest}`; tag `%{name, sha, message, date}`; CI artifact `%{id, name, size, url,
  run_id, workflow, job, branch, sha, expired, digest}`; commit `%{sha, parent_sha, author_name, author_email,
  authored_at, message, url}`. Webhook events (`events/2`): `{:release, release}`, `{:release_deleted, tag}`,
  `{:tags, [tag]}`, `{:deployment, %{environment, sha, url, at}}`, `{:ci_success, %{branch, sha, run_id, at}}`,
  `{:installation, id}`, `:push` (a branch moved, was created or deleted), `:sync` (something changed: poll now).

  The write half (14 §7.3, `Ket.GitSource`): `remote/2` (clone URL, page, default branch), `git_auth/1` (the user and
  password of git over HTTPS), `protection/3` (`review`: the forge takes changes of the branch, also from these
  credentials, only through a pull/merge request, false where its API does not say who is exempt; `signed`: it wants signed commits; false when the credentials cannot read the rules),
  `commit_files/3` (one commit through the forge's commit API) and `create_pr/3`. A `t:commit/0` carries the head it
  was made on, which every forge that can checks.

  Seams for the PR lifecycle (#269): `pr/3`, `reviews/3`, `approve/3`, `merge/4` and `post_status/4` join this
  behaviour there.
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

  @doc "The items of a paged rule list; one the credentials cannot read counts as empty."
  @spec rules(result([map()]) | {:ok, [map()], map()}) :: [map()]
  def rules({:ok, list, _meta}), do: list
  def rules({:ok, list}) when is_list(list), do: list
  def rules(_unreadable), do: []

  @doc "`message` with the member as co-author, for a commit the forge itself authors and signs."
  @spec co_authored(commit()) :: String.t()
  def co_authored(c),
    do:
      String.trim_trailing(c.message) <>
        "\n\nCo-authored-by: #{c.author.name} <#{c.author.email}>\n"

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

      defoverridable poll_seconds: 0, check: 1, downloads: 3, health: 2, validate: 2
    end
  end
end
