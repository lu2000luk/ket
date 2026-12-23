defmodule Ket.Legal.Requests do
  @moduledoc """
  Requests of counterparties that a member decides (22 §13.2): objections to an announced sub-processor change, sent
  from the link of the notice mail until the change takes effect, one per link (each contact of a party
  has an own one).
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Repo, Tenancy, Webhooks}

  alias Ket.Legal.{
    Document,
    DocumentVersion,
    Jobs,
    Notices,
    Parties,
    Request,
    Sealed,
    Subscriber,
    Subscribers,
    Tokens
  }

  alias Ket.Repo.Page

  @max_text 5000

  @doc "A page of requests, newest first, opened; filters `status`, `type`, `document_id`."
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Request.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, f, page) do
    q = from(r in Request, where: r.project_id == ^project_id)

    q =
      Enum.reduce(~w(status type document_id)a, q, fn k, q ->
        if f[k], do: where(q, [r], field(r, ^k) == ^f[k]), else: q
      end)

    with {:ok, {rows, next}} <-
           Page.query(q, [desc: :inserted_at, desc: :id], page[:limit], page[:after]) do
      {:ok, {Enum.map(rows, &(&1 |> open() |> opened(&1))), next}}
    end
  end

  # one text nobody can decrypt does not hide the others
  defp opened({:ok, r}, _), do: r
  defp opened(_, r), do: r

  @doc "The request `id` of the project, opened."
  @spec get(String.t(), String.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def get(project_id, id) do
    case Ket.ID.decode(id, "lrq") != :error &&
           Repo.get_by(Request, id: id, project_id: project_id) do
      %Request{} = r -> open(r)
      _ -> {:error, Error.new(:not_found, "no request #{inspect(id)} in the project")}
    end
  end

  defp open(r), do: with({:ok, body} <- Sealed.open(r), do: {:ok, %{r | body: body}})

  @doc """
  What an objection link is about: `{:ok, %{document, version, from, state}}`, `from` who was told (as in the token), `state` `open`, `sent` (it was used) or
  `closed` (the change took effect).
  """
  @spec by_token(term(), Date.t()) :: {:ok, map()} | :error
  def by_token(token, today) do
    with {:ok, [version_id | from]} <- Tokens.open("objection", token),
         %DocumentVersion{notice: %{"effective_at" => day}} = v <-
           Repo.get(DocumentVersion, version_id),
         %Document{} = d <- Repo.get(Document, v.document_id) do
      state =
        cond do
          Repo.exists?(from(r in Request, where: r.source_hash == ^Tokens.hash(token))) -> "sent"
          Date.compare(today, Date.from_iso8601!(day)) != :lt -> "closed"
          true -> "open"
        end

      {:ok, %{document: d, version: v, from: from, state: state}}
    else
      _ -> :error
    end
  end

  @doc "Stores the objection of an open link; `params` hold `text` and `name`."
  @spec object(map(), String.t(), map()) :: {:ok, Request.t()} | {:error, Error.t()}
  def object(link, token, params) do
    case trimmed(params["text"]) do
      "" ->
        {:error, Error.new(:invalid_input, "write what you object to and why")}

      text ->
        name = params["name"] |> trimmed() |> String.slice(0, 300)
        file(link, token, %{"text" => text, "name" => name})
    end
  end

  defp file(%{document: d, version: v, from: from}, token, body) do
    id = Ket.ID.generate("lrq")
    {who, email} = sender(d.project_id, from)
    body = Map.put(body, "email", email)

    with {:ok, sealed} <- Sealed.seal(body, id) do
      %Request{
        id: id,
        project_id: d.project_id,
        type: "objection",
        document_id: d.id,
        document_version: v.version,
        source_hash: Tokens.hash(token)
      }
      |> struct!(Map.merge(who, sealed))
      |> insert(body)
    end
  end

  defp insert(r, body) do
    row = r |> Ecto.Changeset.change() |> Ecto.Changeset.unique_constraint(:source_hash)
    %{org_id: org_id} = Tenancy.get_project(r.project_id)

    result =
      Repo.transact_write(fn ->
        with {:ok, r} <- Repo.insert(row) do
          system = %Actor{kind: :system}
          Webhooks.enqueue_org("legal_request.received", org_id, system, event(r))
          {:ok, %{r | body: body}}
        end
      end)

    with {:error, %Ecto.Changeset{}} <- result,
         do: {:error, Error.new(:conflict, "this objection was sent already")}
  end

  defp trimmed(v) when is_binary(v),
    do: if(String.valid?(v), do: v |> String.trim() |> String.slice(0, @max_text), else: "")

  defp trimmed(_), do: ""

  defp sender(_project_id, ["sps_" <> _ = id]) do
    with %Subscriber{} = s <- Repo.get(Subscriber, id), {:ok, s} <- Subscribers.open(s) do
      {%{subscriber_id: id}, s.email}
    else
      _ -> {%{subscriber_id: id}, nil}
    end
  end

  defp sender(project_id, [id, {:email, hash}]) do
    case Parties.get(project_id, id) do
      {:ok, p} -> {%{party_id: id}, Notices.address(p, hash)}
      _ -> {%{}, nil}
    end
  end

  @doc "The object of `legal_request.*` webhook events: no text, no people."
  def event(r),
    do: Map.take(r, ~w(id project_id type status document_id document_version party_id)a)

  @doc "Decides a request: `approved` or `rejected`; `answer` is mailed to who sent it."
  @spec decide(Request.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, Request.t()} | {:error, Error.t()}
  def decide(%{status: "needs_review"} = r, status, answer, by) do
    body = if answer, do: Map.put(r.body, "answer", answer), else: r.body

    with :ok <- answerable(r, answer),
         {:ok, sealed} <- Sealed.seal(body, r.id) do
      set =
        Map.merge(sealed, %{
          status: status,
          decided_by: by,
          decided_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      # compare-and-set: two members may decide at once
      open = from(x in Request, where: x.id == ^r.id and x.status == "needs_review")
      {n, _} = Repo.update_all(open, set: Map.to_list(set))
      if n == 1 and answer != nil, do: Jobs.Mail.enqueue(%{kind: "answer", id: r.id})

      if n == 1,
        do: {:ok, r |> struct!(set) |> Map.put(:body, body)},
        else: {:error, decided(r)}
    end
  end

  def decide(r, _status, _answer, _by), do: {:error, decided(r)}

  defp decided(r), do: Error.new(:conflict, "#{r.id} is decided already")

  defp answerable(_r, nil), do: :ok
  defp answerable(%{body: %{"email" => e}}, _) when is_binary(e), do: :ok

  defp answerable(r, _),
    do:
      {:error,
       Error.new(
         :conflict,
         "#{r.id} has no email address to answer to: leave answer out and contact them yourself"
       )}
end
