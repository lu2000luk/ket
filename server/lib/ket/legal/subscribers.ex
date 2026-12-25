defmodule Ket.Legal.Subscribers do
  @moduledoc """
  Who gets sub-processor change notices without being a party (22 §13.2): anybody can enter an address on the public
  page, and it counts once its owner confirmed it from the mail. The page answers the same whoever is subscribed.
  Anybody can type somebody else's address, so an address gets few confirmation mails until it is confirmed or deleted
  (`prune/1`). The limits are in `legal_settings.page` (`Ket.Legal.Settings`).
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Documents, Jobs, Sealed, Subscriber, Tokens}
  alias Ket.Repo.Page

  @email ~r/\A[^\s@<>"',;:()\[\]\\]+@[^\s@<>"',;:()\[\]\\]+\.[^\s@<>"',;:()\[\]\\]+\z/u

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
  Asks for notices: a new or unsubscribed address gets the confirmation mail (not again within
  `confirmation_resend_minutes`, at most `confirmations_per_address` times), a confirmed one nothing. `:ok` in every case, so nobody learns who is subscribed; `invalid_input` for what is no address,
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
    page = Documents.settings(project_id).page

    cond do
      row && (row.status == "confirmed" or recent?(row, page) or used_up?(row, page)) ->
        :ok

      full?(project_id, page) ->
        {:error,
         Error.new(:rate_limited, "too many subscriptions in the last hour; try again later", %{
           retry_after: 3600
         })}

      true ->
        ask(
          row || %Subscriber{id: Ket.ID.generate("sps"), project_id: project_id},
          email,
          locale,
          page
        )
    end
  end

  defp recent?(row, page) do
    minutes = page["confirmation_resend_minutes"] || 10
    DateTime.diff(DateTime.utc_now(), row.sent_at) < minutes * 60
  end

  defp used_up?(row, page),
    do: open?(row, page) and row.asks >= (page["confirmations_per_address"] || 3)

  # waits for its confirmation; what `prune/1` is about to delete starts again
  defp open?(row, page),
    do:
      row.status == "pending" and
        DateTime.compare(row.asked_at, expired(page, DateTime.utc_now())) != :lt

  defp expired(page, now), do: DateTime.add(now, -(page["confirmation_days"] || 7), :day)

  defp full?(project_id, page) do
    since = DateTime.add(DateTime.utc_now(), -3600)
    limit = page["confirmations_per_hour"] || 100

    Repo.aggregate(
      from(s in Subscriber, where: s.project_id == ^project_id and s.sent_at > ^since),
      :count
    ) >= limit
  end

  # sealing may call the key service: before the write transaction
  defp ask(s, email, locale, page) do
    now = DateTime.utc_now()
    {since, asks} = if s.sent_at && open?(s, page), do: {s.asked_at, s.asks + 1}, else: {now, 1}

    with {:ok, sealed} <- Sealed.seal(%{"email" => email}, s.id),
         set =
           Map.merge(sealed, %{
             status: "pending",
             email_hash: Tokens.email_hash(s.project_id, email),
             locale: locale,
             sent_at: now,
             asked_at: since,
             asks: asks,
             unsubscribed_at: nil
           }),
         {:ok, _} <- pending(s, set),
         do: :ok
  end

  # the same address twice at one moment: the first one mails
  defp pending(s, set) do
    Repo.transact_write(fn ->
      with {:ok, true} <- save(s, set),
           do: {:ok, Jobs.Mail.enqueue(%{kind: "confirm", id: s.id})}
    end)
  end

  defp save(%{sent_at: nil} = s, set) do
    with {:ok, _} <-
           s
           |> Ecto.Changeset.change(set)
           |> Repo.insert(on_conflict: :nothing, conflict_target: [:project_id, :email_hash]),
         do: {:ok, true}
  end

  # compare-and-set: also a confirmation that came in between stays
  defp save(s, set) do
    q =
      from(x in Subscriber,
        where: x.id == ^s.id and x.status == ^s.status and x.sent_at == ^s.sent_at
      )

    {n, _} = Repo.update_all(q, set: [{:updated_at, DateTime.utc_now()} | Map.to_list(set)])
    {:ok, n == 1}
  end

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

  @doc "Deletes the addresses nobody confirmed within `confirmation_days` of the first mail."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now) do
    pending = from(s in Subscriber, where: s.status == "pending")

    for id <- Repo.all(from(s in pending, distinct: true, select: s.project_id)), reduce: 0 do
      sum ->
        before = expired(Documents.settings(id).page, now)

        {n, _} =
          Repo.delete_all(from(s in pending, where: s.project_id == ^id and s.asked_at < ^before))

        sum + n
    end
  end
end
