defmodule Ket.Railway.Jobs.OAuthRefresh do
  @moduledoc """
  Keeps Railway connections made with Sign in with Railway usable (27 §16 idea 12, #574): every five minutes it
  refreshes the access token of each `railway` install whose token expires within 15 minutes
  (`Ket.Railway.OAuth.refresh_due/1`). Railway access tokens live one hour.
  """
  use Oban.Worker,
    queue: :integrations,
    max_attempts: 1,
    unique: [period: 240, states: [:available, :scheduled]]

  alias Ket.Railway.OAuth

  @doc "The `Oban.Cron` crontab entry."
  def cron, do: {"*/5 * * * *", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    OAuth.refresh_due()
    :ok
  end
end
