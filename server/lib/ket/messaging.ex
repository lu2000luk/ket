defmodule Ket.Messaging do
  @moduledoc """
  Messaging core (05 §11.3–§11.4, §12, R-28, roadmap #116): channel connections, the send pipeline and provider
  callbacks. Journeys, templates, in-app, offers and CRM sync build on it.

    * `Ket.Messaging.Connections`: `channel_connections` (`chn_`, env level): email through Swoosh (SES, Postmark,
      Resend, SendGrid, Mailgun, SMTP), webhook through a `Ket.Webhooks` endpoint, Slack and Discord through
      `Ket.Alerts.Channels`; credentials in `Ket.Vault`. `Ket.Messaging.Providers` is the provider catalog.
    * `Ket.Messaging.Send.deliver/2`: the §11.3 pipeline (dedupe, address, consent, topic, suppression, frequency
      cap, quiet hours, `messaging.beforeSend`), then `Ket.Messaging.Jobs.Deliver` sends through the provider with
      retries. `Ket.Messaging.Caps` (per-user counters at the `Ket.Shard` owner), `Ket.Messaging.QuietHours`,
      `Ket.Messaging.Settings` (env `settings["messaging"]`).
    * `Ket.Messaging.Subscriptions` (topics and per-user opt-ins), `Ket.Messaging.Suppressions` (hashed addresses).
    * `Ket.Messaging.ScriptProviders`: email providers registered by scripts (`messaging.provider.send/callback`
      hooks, `script:<slug>` connections, 05 §11.4.1).
    * `Ket.Messaging.Callbacks`: signed provider callbacks (`/api/v1/messaging/callbacks/<provider>/<chn_id>`) to
      delivery statuses and suppressions.
    * `Ket.Messaging.Templates` (#211): stored and repo templates, Liquid + MJML, the script-ctx variable namespace,
      preview and test send; `Ket.Messaging.Links`: signed click URLs and the unsubscribe/preference tokens.
    * `Ket.Messaging.InApp`: in-app messages (05 §11.6): definitions, eligibility for `/f/v1/evaluate` and the
      client flag stream, the per-user inbox and the `$message_*` events (an ingest fan-out observer).
    * `Ket.Messaging.Transactional` (#212): the `messages.send` Op's transactional send (template category,
      `vars` check, idempotency key, the confirmation preview).
    * `Ket.Messaging.Deliveries`: the delivery log, app-DB rows (`message_deliveries`, `dlv_`) plus one analytics
      `deliveries` row per status change through the `Ket.Messaging.Log` batcher.
    * `Ket.Messaging.Journeys` (#117, 05 §11.1–§11.2): journeys (`jrn_`), their published versions and enrollments
      (`enr_`). `Journeys.Graph` validates and compiles a graph; `Journeys.Engine` runs one node per
      `Ket.Messaging.Jobs.Step` job (side effect keyed by the step, then a compare-and-set commit, so a retried or
      re-run step never sends twice) and emits `$journey_step`; `Journeys.Triggers` takes accepted events from
      `Ket.Ingest.FanOut` (event and cohort-event triggers, `wait_until`, `exit_on`, goals).
    * `Ket.Messaging.Broadcasts` (#118): broadcast journeys to a cohort, once or on a recurrence (per-minute tick,
      chunked plan and enroll jobs); "unsubscribe from all" and the hosted preference center
      (`KetWeb.Preferences`) sit on `Ket.Messaging.Subscriptions`.
    * Broadcast audiences (#417, 22 §4): `Ket.Messaging.Audience` (the `broadcast.audience` block: cohorts, filters
      and lists with any/all, exclusions, sampling and a per-recipient `where`), `Ket.Messaging.AudienceLists`
      (CSV/XLSX uploads and refreshed URLs, members on the analytics backend) and
      `Ket.Messaging.Broadcasts.Estimate` (`broadcasts.estimate`: audience, reachability per channel, split, ETA).
    * Broadcast runs (#418, 22 §5, §7): `Ket.Messaging.Broadcasts.Runs` (`broadcast_runs`, `bcr_`: the recipient
      snapshot with phases and variants on the analytics backend, paged sends through the `send_broadcast` node,
      pause/resume, the A/B decision and the remainder), `Ket.Messaging.Broadcasts.Decide` (probability to be best,
      guardrails, fallbacks) and `Ket.Messaging.Broadcasts.Outcomes` (the test outcomes per variant).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Alerts,
      Ket.Analytics,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Compliance,
      Ket.ConfigVars,
      Ket.Egress,
      Ket.Error,
      Ket.Events,
      Ket.Experiments,
      Ket.Feedback,
      Ket.Flags,
      Ket.Git,
      Ket.ID,
      Ket.Idempotency,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Repo,
      Ket.Scripts,
      Ket.Query,
      Ket.Shard,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.UiKit,
      Ket.UserKV,
      Ket.Users,
      Ket.Vault,
      Ket.Webhooks,
      Ket.Config
    ],
    exports: [
      Audience,
      AudienceList,
      AudienceLists,
      AudienceLists.Parse,
      BroadcastRun,
      Broadcasts,
      Broadcasts.Block,
      Broadcasts.Decide,
      Broadcasts.Estimate,
      Broadcasts.Outcomes,
      Broadcasts.Runs,
      Broadcasts.Stats,
      Callbacks,
      Caps,
      Channels,
      Connection,
      Connections,
      Deliveries,
      Delivery,
      Email.ApiClient,
      Enrollment,
      InApp,
      InApp.Spec,
      InAppMessage,
      Jobs.AudienceImport,
      Jobs.AudienceLists,
      Jobs.BroadcastChunk,
      Jobs.BroadcastPlan,
      Jobs.BroadcastTick,
      Jobs.Deliver,
      Jobs.Node,
      Jobs.Resume,
      Jobs.Step,
      Journey,
      JourneyNodeCount,
      Journeys,
      Journeys.CustomNodes,
      Journeys.Engine,
      Journeys.Graph,
      Journeys.Triggers,
      JourneyVersion,
      Links,
      Log,
      Providers,
      QuietHours,
      ScriptProviders,
      Send,
      Settings,
      Subscription,
      Subscriptions,
      Suppression,
      Suppressions,
      Template,
      Templates,
      Templates.Filters,
      Templates.Liquid,
      TemplateVersion,
      Topic,
      Transactional,
      Unsubscribe
    ]

  @doc """
  This context's `Ket.Jobs` contribution: the `messaging` queue (provider sends, journey steps, broadcast plans)
  and the per-minute broadcast tick.
  """
  def jobs,
    do: [
      queues: [messaging: 20],
      crontab: [Ket.Messaging.Jobs.BroadcastTick.cron(), Ket.Messaging.Jobs.AudienceLists.cron()]
    ]

  @doc "Egress options of provider calls: admin-configured targets on a trusted install (private allowed, 01 §13)."
  @spec egress_opts() :: keyword()
  def egress_opts do
    cfg = Application.get_env(:ket, __MODULE__, [])

    [
      timeout: Keyword.get(cfg, :timeout, 15_000),
      allow_private: Keyword.get(cfg, :allow_private, true),
      allow_hosts: Keyword.get(cfg, :allow_hosts, [])
    ]
  end

  @doc "`sha256` of a normalized address (suppressions, delivery rows)."
  @spec address_hash(String.t()) :: binary()
  def address_hash(address), do: :crypto.hash(:sha256, normalize(address))

  @doc "A trimmed, lowercased address."
  @spec normalize(String.t()) :: String.t()
  def normalize(address), do: address |> String.trim() |> String.downcase()
end
