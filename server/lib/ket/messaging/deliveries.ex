defmodule Ket.Messaging.Deliveries do
  @moduledoc """
  The delivery log (05 §11.3 step 12, §2.4): `message_deliveries` rows (`Ket.Messaging.Delivery`) and, for every
  status change, one analytics `deliveries` row through `Ket.Messaging.Log`. `transition/4` is the only writer of a
  status after the row exists.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Messaging.{Delivery, Log}

  @max_history 50
  @statuses ~w(queued deferred suppressed sent failed delivered opened clicked bounced complained unsubscribed)

  @doc "Statuses."
  def statuses, do: @statuses

  @doc """
  Moves `d` to `status` (with `reason`) and applies `changes` (other fields), appends the history entry and logs the
  analytics row. Returns the updated row.
  """
  @spec transition(Delivery.t(), String.t(), String.t() | nil, map(), map()) :: Delivery.t()
  def transition(%Delivery{} = d, status, reason \\ nil, changes \\ %{}, log \\ %{})
      when status in @statuses do
    now = DateTime.utc_now()
    entry = %{"status" => status, "reason" => reason, "at" => DateTime.to_iso8601(now)}
    history = Enum.take(d.history ++ [entry], -@max_history)

    d =
      d
      |> Ecto.Changeset.change(
        Map.merge(%{status: status, reason: reason, history: history}, changes)
      )
      |> Repo.update!()

    Log.record(d, now, log)
    d
  end

  @doc """
  A repeat open or click of `d` (22 §6.1 totals): one analytics row with `status` and `log` (`link_index`,
  `machine_open`); the row in the app DB and its history stay as they are.
  """
  @spec repeat(Delivery.t(), String.t(), map()) :: :ok
  def repeat(%Delivery{} = d, status, log \\ %{}) when status in ~w(opened clicked) do
    Log.record(%{d | status: status, reason: nil}, DateTime.utc_now(), log)
  end

  @doc """
  Link `index` (0-based, as in the click token) of delivery `id` was clicked: `clicked` once the message was sent,
  a repeat click is logged for the totals (22 §6.1: the analytics row carries `link_index` = `index + 1`);
  anything else is a no-op.
  """
  @spec clicked(String.t(), non_neg_integer() | nil) :: :ok
  def clicked(id, index \\ nil) do
    log = if is_integer(index), do: %{link_index: index + 1}, else: %{}

    case Repo.get(Delivery, id) do
      %Delivery{status: s} = d when s in ["sent", "delivered", "opened"] ->
        transition(d, "clicked", nil, %{}, log)

      %Delivery{status: s} = d when s in ["clicked", "unsubscribed", "complained"] ->
        repeat(d, "clicked", log)

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  Attributes an opt-out to delivery `id` (22 §6.1): the unsubscribe and preference tokens carry the delivery, so a
  user leaving through a message's link moves that delivery to `unsubscribed` with `reason` (`one_click`,
  `preference_center`). Only a delivery of `env_id` and `user_id` that was sent and is not unsubscribed already;
  with `only` (`[{topic, channel}]` opted out) only when the delivery's own topic and channel are among them.
  """
  @spec unsubscribed(
          String.t() | nil,
          String.t(),
          String.t(),
          String.t(),
          :all | [{String.t(), String.t()}]
        ) ::
          :ok
  def unsubscribed(id, env_id, user_id, reason, only \\ :all)

  def unsubscribed(id, env_id, user_id, reason, only) when is_binary(id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Delivery.__schema__(:type, :id), id),
         %Delivery{env_id: ^env_id, user_id: ^user_id, status: s} = d
         when s in ["sent", "delivered", "opened", "clicked"] <- Repo.get(Delivery, id),
         true <- only == :all or {d.topic, d.channel} in only do
      transition(d, "unsubscribed", reason)
    end

    :ok
  end

  def unsubscribed(_id, _env_id, _user_id, _reason, _only), do: :ok

  @doc """
  A page of the env's deliveries, newest first; filters `user_id`, `status`, `channel`, `source`, `connection_id`,
  `template_id`, `journey_id`, `run_id` (a broadcast run, 22 §6.3), `variant`.
  """
  @spec page(String.t(), map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, filters, opts) do
    with :ok <- ids(filters), do: query(env_id, filters, opts)
  end

  defp ids(filters) do
    bad =
      for k <- [:user_id, :connection_id, :template_id, :journey_id, :run_id],
          v = filters[k],
          v != nil,
          not match?({:ok, _}, Ecto.Type.cast(Delivery.__schema__(:type, k), v)),
          do: to_string(k)

    if bad == [],
      do: :ok,
      else: {:error, Error.new(:invalid_input, "invalid #{hd(bad)}", %{field: hd(bad)})}
  end

  defp query(env_id, filters, opts) do
    q =
      Enum.reduce(filters, from(d in Delivery, where: d.env_id == ^env_id), fn
        {_, nil}, q -> q
        {:user_id, v}, q -> from(d in q, where: d.user_id == ^v)
        {:status, v}, q -> from(d in q, where: d.status == ^v)
        {:channel, v}, q -> from(d in q, where: d.channel == ^v)
        {:source, v}, q -> from(d in q, where: d.source == ^v)
        {:connection_id, v}, q -> from(d in q, where: d.connection_id == ^v)
        {:template_id, v}, q -> from(d in q, where: d.template_id == ^v)
        {:journey_id, v}, q -> from(d in q, where: d.journey_id == ^v)
        {:run_id, v}, q -> from(d in q, where: d.run_id == ^v)
        {:variant, v}, q -> from(d in q, where: d.variant == ^v)
        _, q -> q
      end)

    Repo.Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc "One delivery of the env."
  @spec get(String.t(), String.t()) :: {:ok, Delivery.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Delivery.__schema__(:type, :id), id),
         %Delivery{} = d <-
           Repo.one(from(d in Delivery, where: d.env_id == ^env_id and d.id == ^id)) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "delivery not found")}
    end
  end

  @doc "The delivery a connection's provider knows as `provider_message_id`, or nil."
  @spec by_provider_id(String.t(), String.t()) :: Delivery.t() | nil
  def by_provider_id(connection_id, provider_message_id) do
    Repo.one(
      from(d in Delivery,
        where:
          d.connection_id == ^connection_id and d.provider_message_id == ^provider_message_id,
        limit: 1
      )
    )
  end
end
