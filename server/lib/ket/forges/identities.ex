defmodule Ket.Forges.Identity do
  @moduledoc "An account `user_id` (its name `login`) on forge `host` that belongs to member `member_id` of an org (`member_forge_identities`)."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "member_forge_identities" do
    field :org_id, Ket.ID.Type, prefix: "org", primary_key: true
    field :host, :string, primary_key: true
    field :user_id, :string, primary_key: true
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :login, :string
    field :created_by, :string
    timestamps(type: :utc_datetime_usec)
  end
end

defmodule Ket.Forges.Identities do
  @moduledoc """
  Which Ket member a forge account is (14 §7.5), for approvals, authors and pushes that come from the forge.

  An explicit link (`link/5`, by the forge's own account id, so a renamed or reused login never matches) decides first.
  Without one the email the forge shows of the account is compared with the org's members, as the git source's
  `match_email` says: `verified` only on forges that show confirmed emails alone (GitHub, GitLab), `any` on every
  forge, `off` never. The email is always asked from the forge itself, never read from a webhook or a commit, where
  anybody can write anything.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Forges, Repo, Tenancy}
  alias Ket.Forges.{Forge, Identity}

  @verified ["github", "gitlab"]
  @default_hosts %{
    "github" => "github.com",
    "gitlab" => "gitlab.com",
    "bitbucket" => "bitbucket.org"
  }

  @doc "The host whose accounts forge install `inst` sees."
  @spec host(Ket.Integrations.Kind.install()) :: String.t()
  def host(inst) do
    case inst.config["base_url"] do
      url when is_binary(url) and url != "" ->
        case URI.parse(url).host do
          "api.github.com" -> "github.com"
          "api.bitbucket.org" -> "bitbucket.org"
          host -> String.downcase(host || inst.kind)
        end

      _ ->
        Map.get(@default_hosts, inst.kind, inst.kind)
    end
  end

  @doc "The linked accounts of `member_id` in the org."
  @spec list(String.t(), String.t()) :: [Identity.t()]
  def list(org_id, member_id),
    do:
      Repo.all(
        from i in Identity,
          where: i.org_id == ^org_id and i.member_id == ^member_id,
          order_by: [i.host, i.login]
      )

  @doc "Looks account `login` up on the forge install `ref` visible from `target`: `{:ok, %{host, user_id, login}}`."
  @spec find(map(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def find(target, ref, login) do
    login = String.trim_leading(login, "@")

    with {:ok, inst, mod} <- Forges.install(target, ref),
         {:ok, u} <- ask(inst, mod, login, ref),
         do: {:ok, %{host: host(inst), user_id: u.id, login: u.login}}
  end

  defp ask(inst, mod, login, ref) do
    with {:error, %Error{message: why}} <-
           Forges.call(inst, fn -> mod.user(inst, %{id: nil, login: login}) end),
         do:
           {:error,
            Error.new(
              :invalid_input,
              "#{host(inst)} did not show an account #{login}: #{why}. Check the name, and that integration #{ref} " <>
                "works (integrations.test)",
              %{reason: "forge_account"}
            )}
  end

  @doc "Links `accounts` (`find/3`) to the member; one that is another member's already is a conflict."
  @spec link(String.t(), String.t(), [map()], String.t()) :: :ok | {:error, Error.t()}
  def link(org_id, member_id, accounts, by) do
    Enum.reduce_while(accounts, :ok, fn a, :ok ->
      case Repo.get_by(Identity, org_id: org_id, host: a.host, user_id: a.user_id) do
        %Identity{member_id: other} when other != member_id ->
          {:halt,
           {:error,
            Error.new(
              :conflict,
              "#{a.login} on #{a.host} is linked to another member: unlink it there first",
              %{reason: "linked", member_id: other}
            )}}

        old ->
          {:ok, _} =
            (old ||
               %Identity{
                 org_id: org_id,
                 host: a.host,
                 user_id: a.user_id,
                 member_id: member_id,
                 created_by: by
               })
            |> Ecto.Changeset.change(login: a.login)
            |> Repo.insert_or_update()

          {:cont, :ok}
      end
    end)
  end

  @doc "Removes the member's links to `accounts` (`%{host, user_id}`)."
  @spec unlink(String.t(), String.t(), [map()]) :: :ok
  def unlink(org_id, member_id, accounts) do
    for a <- accounts,
        do:
          Repo.delete_all(
            from i in Identity,
              where:
                i.org_id == ^org_id and i.member_id == ^member_id and i.host == ^a.host and
                  i.user_id == ^a.user_id
          )

    :ok
  end

  @doc """
  The enabled org members that forge accounts `users` belong to: `%{user id => member id}`, those without one absent.
  `mode` is the source's `match_email`. Asks the forge, so outside a transaction.
  """
  @spec resolve(String.t(), map(), module(), [Forge.user() | map() | nil], atom()) :: %{
          String.t() => String.t()
        }
  def resolve(org_id, inst, mod, users, mode) do
    users = users |> Enum.filter(& &1) |> Enum.uniq_by(& &1.id)
    ids = Enum.map(users, & &1.id)

    links =
      from(i in Identity,
        where: i.org_id == ^org_id and i.host == ^host(inst) and i.user_id in ^ids,
        select: {i.user_id, i.member_id}
      )
      |> Repo.all()
      |> Map.new()

    by_email? = mode == :any or (mode == :verified and inst.kind in @verified)

    for u <- users,
        id =
          links[u.id] ||
            if(by_email? and not is_map_key(links, u.id), do: by_email(inst, mod, u)),
        member?(org_id, id),
        into: %{},
        do: {u.id, id}
  end

  # the id is compared: a login can change hands between the event and this call
  defp by_email(inst, mod, u) do
    with {:ok, %{email: email, id: id}} when is_binary(email) and id == u.id <-
           Forges.call(inst, fn -> mod.user(inst, Map.take(u, [:id, :login])) end),
         %{id: member} <- Tenancy.member_by_email(email) do
      member
    else
      _ -> nil
    end
  end

  defp member?(org_id, id),
    do: Tenancy.enabled_member(id) != nil and Tenancy.membership(org_id, id) != nil
end
