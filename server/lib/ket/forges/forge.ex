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
  `{:installation, id}`, `:sync` (something changed: poll now).

  Seams for the forge-primary git source (#268–#270): `commit_files/4`, `create_pr/3`, `pr/3`, `reviews/3`,
  `approve/3`, `merge/4`, `post_status/4` and `protection/3` join this behaviour there.
  """

  @type inst :: Ket.Integrations.Kind.install()
  @type result(t) :: {:ok, t} | {:error, String.t()}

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

  @doc false
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Ket.Forges.Forge
      @behaviour Ket.Integrations.Kind

      @forge_kind Keyword.fetch!(opts, :kind)

      @impl Ket.Integrations.Kind
      def capabilities, do: ["release_source", "artifact_source"]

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
