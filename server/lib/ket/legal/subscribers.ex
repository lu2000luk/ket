defmodule Ket.Legal.Subscribers do
  @moduledoc """
  Who gets sub-processor change notices without being a party (22 §13.2): anybody can enter an address on the public
  page, and it counts once its owner confirmed it from the mail. The page answers the same whoever is subscribed.
  Unconfirmed addresses are deleted after 7 days (`prune/1`).
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Documents, Jobs, Sealed, Subscriber, Tokens}
  alias Ket.Repo.Page

  @email ~r/\A[^\s@<>"',;:()\[\]\\]+@[^\s@<>"',;:()\[\]\\]+\.[^\s@<>"',;:()\[\]\\]+\z/u
  @resend_s 600
  @pending_days 7

  @doc "A page of subscribers, newest first, with their addresses opened; filter `status`."
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Subscriber.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, f, page) do
    q = from(s in Subscriber, where: s.project_id == ^project_id)
    q = if f[:status], do: where(q, [s], s.status == ^f.status), else: q

    with {:ok, {rows, next}} <-
           Page.query(q, [desc: :inserted_at, desc: :id], page[:limit], page[:after]),
         do: {:ok, {Enum.map(rows, &(&1 |> open() |> elem_or(&1))), next}}
  end

  # one address nobody can decrypt does not hide the others
  defp elem_or({:ok, s}, _), do: s
  defp elem_or(_, s), do: s

  @doc "The subscriber with its `email`."
  @spec open(Subscriber.t()) :: {:ok, Subscriber.t()} | {:error, Error.t()}
  def open(s), do: with({:ok, body} <- Sealed.open(s), do: {:ok, %{s | email: body["email"]}})

  @doc """
  Asks for notices: a new or unsubscribed address gets the confirmation mail (at most one per #{div(@resend_s, 60)} minutes),
  a confirmed one nothing. `:ok` in every case, so nobody learns who is subscribed; `invalid_input` for what is no address,
  `rate_limited` when the project mailed its hourly number of confirmations.
  """
  @spec subscribe(String.t(), term(), String.t() | nil) :: :ok | {:error, Error.t()}
  def subscribe(project_id, email, locale) do
    if is_binary(email) and String.length(email) <= 254 and String.trim(email) =~ @email,
      do: wanted(project_id, Tokens.normalize(email), locale),
      else:
        {:error,
         Error.new(:invalid_input, "enter an email address, for example name@example.com")}
  end

  defp wanted(project_id, email, locale) do
    hash = Tokens.email_hash(project_id, email)
    row = Repo.get_by(Subscriber, project_id: project_id, email_hash: hash)

    cond do
      row && (row.status == "confirmed" or recent?(row.sent_at)) ->
        :ok

      full?(project_id) ->
        {:error,
         Error.new(:rate_limited, "too many subscriptions in the last hour; try again later", %{
           retry_after: 3600
         })}

      true ->
        ask(
          row || %Subscriber{id: Ket.ID.generate("sps"), project_id: project_id},
          email,
          locale
        )
    end
  end

  defp recent?(nil), do: false
  defp recent?(at), do: DateTime.diff(DateTime.utc_now(), at) < @resend_s

  defp full?(project_id) do
    since = DateTime.add(DateTime.utc_now(), -3600)
    limit = Documents.settings(project_id).page["confirmations_per_hour"] || 100

    Repo.aggregate(
      from(s in Subscriber, where: s.project_id == ^project_id and s.sent_at > ^since),
      :count
    ) >= limit
  end

  # sealing may call the key service: before the write transaction
  defp ask(s, email, locale) do
    with {:ok, sealed} <- Sealed.seal(%{"email" => email}, s.id),
         set =
           Map.merge(sealed, %{
             status: "pending",
             email_hash: Tokens.email_hash(s.project_id, email),
             locale: locale,
             sent_at: DateTime.utc_now(),
             unsubscribed_at: nil
           }),
         {:ok, _} <- s |> Ecto.Changeset.change(set) |> pending(),
         do: :ok
  end

  # the same address twice at one moment: the first one mails
  defp pending(row) do
    Repo.transact_write(fn ->
      with {:ok, s} <- save(row), do: {:ok, Jobs.Mail.enqueue(%{kind: "confirm", id: s.id})}
    end)
  end

  defp save(%{data: %{sent_at: nil}} = row),
    do: Repo.insert(row, on_conflict: :nothing, conflict_target: [:project_id, :email_hash])

  defp save(row), do: Repo.update(row)

  @doc "The subscriber of a mailed link of `kind` (`confirm`, `unsubscribe`), opened."
  @spec by_token(String.t(), term()) :: {:ok, Subscriber.t()} | :error
  def by_token(kind, token) do
    with {:ok, [id]} <- Tokens.open(kind, token),
         %Subscriber{} = s <- Repo.get(Subscriber, id),
         {:ok, s} <- open(s) do
      {:ok, s}
    else
      _ -> :error
    end
  end

  @doc "Confirms a pending subscription; a link used after unsubscribing does nothing."
  @spec confirm(Subscriber.t()) :: {:ok, Subscriber.t()}
  def confirm(%{status: "pending"} = s),
    do:
      s
      |> Ecto.Changeset.change(status: "confirmed", confirmed_at: DateTime.utc_now())
      |> Repo.update()

  def confirm(s), do: {:ok, s}

  @doc "Ends a subscription; the address is kept only as its hash, so a later sign-up is a new one."
  @spec unsubscribe(Subscriber.t()) :: {:ok, Subscriber.t()} | {:error, Error.t()}
  def unsubscribe(s) do
    with {:ok, sealed} <- Sealed.seal(%{}, s.id),
         do:
           s
           |> Ecto.Changeset.change(
             Map.merge(sealed, %{status: "unsubscribed", unsubscribed_at: DateTime.utc_now()})
           )
           |> Repo.update()
  end

  @doc "Deletes a subscriber."
  @spec remove(String.t(), String.t()) :: {:ok, Subscriber.t()} | {:error, Error.t()}
  def remove(project_id, id) do
    case Ket.ID.decode(id, "sps") != :error &&
           Repo.get_by(Subscriber, id: id, project_id: project_id) do
      %Subscriber{} = s -> Repo.delete(s)
      _ -> {:error, Error.new(:not_found, "no subscriber #{inspect(id)} in the project")}
    end
  end

  @doc "Deletes the addresses nobody confirmed in #{@pending_days} days."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now) do
    before = DateTime.add(now, -@pending_days, :day)

    {n, _} =
      Repo.delete_all(
        from(s in Subscriber, where: s.status == "pending" and s.updated_at < ^before)
      )

    n
  end
end
