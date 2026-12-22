defmodule Ket.Legal.Parties do
  @moduledoc """
  The counterparties of legal documents (22 §12). Names, emails and phones of people are sealed with the row
  (`Ket.Legal.Sealed`); every function returns parties with `people` opened.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Document, Party, Sealed}
  alias Ket.Repo.Page

  @max_contacts 20
  @email ~r/\A[^\s@]+@[^\s@]+\.[^\s@]+\z/

  @doc "A page of parties by name; `group_key` filters, `q` searches name and numbers."
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Party.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, f, page) do
    q = from(p in Party, where: p.project_id == ^project_id and is_nil(p.deleted_at))
    q = if f[:group_key], do: where(q, [p], p.group_key == ^f.group_key), else: q

    with {:ok, {rows, next}} <-
           q
           |> Page.search([:legal_name, :registration_number, :vat_number], page[:q])
           |> Page.query([asc: :legal_name, asc: :id], page[:limit], page[:after]),
         {:ok, rows} <- open_all(rows),
         do: {:ok, {rows, next}}
  end

  defp open_all(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn p, {:ok, acc} ->
      case open(p) do
        {:ok, p} -> {:cont, {:ok, [p | acc]}}
        e -> {:halt, e}
      end
    end)
    |> then(&with {:ok, l} <- &1, do: {:ok, Enum.reverse(l)})
  end

  @doc "The party `id` of the project."
  @spec get(String.t(), String.t()) :: {:ok, Party.t()} | {:error, Error.t()}
  def get(project_id, id) do
    row =
      Ket.ID.decode(id, "lgp") != :error &&
        Repo.one(
          from(p in Party,
            where: p.id == ^id and p.project_id == ^project_id and is_nil(p.deleted_at)
          )
        )

    if row,
      do: open(row),
      else: {:error, Error.new(:not_found, "no party #{inspect(id)} in the project")}
  end

  defp open(p), do: with({:ok, people} <- Sealed.open(p), do: {:ok, %{p | people: people}})

  @doc "Creates a party; `attrs` are the company fields plus `signatory` and `contacts`."
  @spec create(String.t(), map(), String.t() | nil) ::
          {:ok, Party.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(project_id, attrs, by),
    do: with({:ok, p} <- new(project_id, attrs, by), do: insert(p))

  @doc "A checked party struct, not inserted (`insert/1`)."
  @spec new(String.t(), map(), String.t() | nil) ::
          {:ok, Party.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def new(project_id, attrs, by) do
    save(
      %Party{id: Ket.ID.generate("lgp"), project_id: project_id},
      Map.put(attrs, :created_by, by),
      &Ecto.Changeset.apply_action(&1, :insert)
    )
  end

  @doc false
  def insert(%Party{people: people} = p),
    do: with({:ok, row} <- Repo.insert(p), do: {:ok, %{row | people: people}})

  @doc "Changes the given fields; `signatory` and `contacts` replace the stored ones."
  @spec update(Party.t(), map()) :: {:ok, Party.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update(%Party{} = p, attrs), do: save(p, attrs, &Repo.update/1)

  defp save(p, attrs, write) do
    people =
      p.people
      |> put(attrs, :signatory)
      |> put(attrs, :contacts)

    with :ok <- check(people),
         {:ok, sealed} <- Sealed.seal(people, p.id),
         {:ok, row} <- p |> Party.changeset(Map.merge(attrs, sealed)) |> write.(),
         do: {:ok, %{row | people: people}}
  end

  defp put(people, attrs, key) do
    case attrs do
      %{^key => nil} -> Map.delete(people, to_string(key))
      %{^key => v} -> Map.put(people, to_string(key), plain(v))
      _ -> people
    end
  end

  # string keys, empty fields dropped
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)

  defp plain(%{} = m) do
    for {k, v} <- m, is_binary(v), v = String.trim(v), v != "", into: %{}, do: {to_string(k), v}
  end

  defp check(people) do
    contacts = people["contacts"] || []
    all = [people["signatory"] || %{} | contacts]

    cond do
      length(contacts) > @max_contacts ->
        {:error, Error.new(:invalid_input, "a party has at most #{@max_contacts} contacts")}

      bad = Enum.find(all, &(&1["email"] && not (&1["email"] =~ @email))) ->
        {:error, Error.new(:invalid_input, "#{inspect(bad["email"])} is not an email address")}

      Enum.any?(all, &Enum.any?(&1, fn {_, v} -> String.length(v) > 300 end)) ->
        {:error, Error.new(:invalid_input, "a contact field has at most 300 characters")}

      true ->
        :ok
    end
  end

  @doc "Deletes a party without live documents; the people's data is erased, archived documents keep their text."
  @spec delete(Party.t()) :: {:ok, Party.t()} | {:error, Error.t()}
  def delete(%Party{} = p) do
    n =
      Repo.aggregate(
        from(d in Document, where: d.party_id == ^p.id and d.status != "archived"),
        :count
      )

    if n > 0,
      do:
        {:error,
         Error.new(
           :conflict,
           "#{p.legal_name} has #{n} document#{if n > 1, do: "s"} that are not archived: archive them first"
         )},
      else:
        p
        |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(), sealed: nil, kid: nil)
        |> Repo.update()
  end

  @doc "`%{id => legal name}` of the parties `ids`, deleted ones too (their documents keep showing it)."
  @spec legal_names(String.t(), [String.t()]) :: %{String.t() => String.t()}
  def legal_names(_project_id, []), do: %{}

  def legal_names(project_id, ids) do
    from(p in Party,
      where: p.project_id == ^project_id and p.id in ^ids,
      select: {p.id, p.legal_name}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "The personal strings of a party (names, emails, phones), masked in documents without `pii:read`."
  @spec names(Party.t() | nil) :: [String.t()]
  def names(nil), do: []

  def names(%Party{people: people}) do
    [people["signatory"] || %{} | people["contacts"] || []]
    |> Enum.flat_map(&Map.values(Map.take(&1, ~w(name email phone))))
    |> Enum.uniq()
  end
end
