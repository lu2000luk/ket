defmodule Ket.Messaging.ComplianceSource do
  @moduledoc """
  The message channels of an org's environments in the subprocessor list (`Ket.Compliance.Subprocessors`, 22 §13.1):
  every live channel connection, named after its provider. A `webhook` connection is left out: its endpoint is listed
  already. A script provider (`script:<slug>`) is named by its slug: only its author knows whom it calls.
  """
  @behaviour Ket.Compliance.Subprocessors.Source

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Subprocessors
  alias Ket.Messaging.Connection
  alias Ket.{Repo, Tenancy}

  @email "email addresses, names and message text"
  @chat "message text, which can name a person"

  @vendors %{
    "ses" => %{
      name: "Amazon Web Services, Inc. (SES)",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://aws.amazon.com/compliance/gdpr-center/"
    },
    "postmark" => %{
      name: "ActiveCampaign, LLC (Postmark)",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://postmarkapp.com/dpa"
    },
    "resend" => %{
      name: "Resend",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://resend.com/legal/dpa"
    },
    "sendgrid" => %{
      name: "Twilio Inc. (SendGrid)",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.twilio.com/en-us/legal/data-protection-addendum"
    },
    "mailgun" => %{
      name: "Mailgun Technologies, Inc.",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.mailgun.com/legal/dpa/"
    },
    "slack" => %{
      name: "Slack Technologies, LLC",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://slack.com/terms-of-service/data-processing"
    },
    "discord" => %{name: "Discord Inc.", country: "US", mechanism: "sccs"}
  }

  @impl true
  def subprocessors(org_id) do
    envs =
      for p <- Tenancy.list_projects(org_id), e <- Tenancy.list_environments(p.id), do: e.id

    for c <-
          Repo.all(
            from(c in Connection,
              where: c.env_id in ^envs and is_nil(c.deleted_at) and c.provider != "webhook"
            )
          ) do
      vendor = @vendors[c.provider]
      config = c.config || %{}

      Subprocessors.entry(
        "messaging",
        name(c, vendor),
        config["host"] || config["relay"] || config["base_url"],
        "delivery of #{c.channel} messages",
        if(c.channel == "email", do: @email, else: @chat),
        c.env_id,
        vendor
        |> Subprocessors.vendor_opts()
        |> Keyword.merge(region: config["region"], since: c.inserted_at)
      )
    end
  end

  defp name(_c, %{name: name}), do: name
  defp name(%{provider: "script:" <> slug}, _), do: slug
  defp name(%{provider: "smtp"}, _), do: "Mail server"
  defp name(c, _), do: c.provider
end
