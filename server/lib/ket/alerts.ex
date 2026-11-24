defmodule Ket.Alerts do
  @moduledoc """
  Alert delivery (06 §2.10; shared with insight alerts later): `Ket.Alerts.Channels` sends one message to Discord,
  Slack, email (SMTP through `Ket.Alerts.SMTP`, `KET_SMTP_URL`), a Standard Webhooks signed webhook, PagerDuty
  (Events API v2) or Microsoft Teams (Workflows webhook). Callers resolve secrets before they hand an action over;
  nothing here reads the app DB. Outbound HTTP goes through `Ket.Egress` (address pinning, metadata IPs refused).
  """
  use Boundary, deps: [Ket.Egress, Ket.Error], exports: [Channels, SMTP]
end
