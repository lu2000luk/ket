defmodule Ket.DataRequests do
  @moduledoc """
  Data request forms for the end users of a customer app (14 §13-§21, R-32, #274): a member builds a form
  (`dsr_forms`, `dsf_`), publishes it, and every verified submission (`dsr_submissions`, `dss_`) becomes a data
  subject request of `Ket.Compliance.DSR`.

    * `Definition`: the parts of a form, their defaults, the checks of a draft and of a publish, the public view.
      `Copy`: the English default of every text.
    * `Forms`: form rows; publishing freezes the draft into `published` and raises `version`; the public always gets
      the frozen copy.
    * `Submissions`: submit → verify (email link or code, signed user token, or the app's word) → match
      (`Jobs.Process`) → accept (a `dsr_`), reject, spam; request for information and reply; status; the two-factor
      export download. Nobody unverified learns anything: a public answer never depends on who exists.
    * `Limits` (rate limits by counting stored submissions), `Captcha` (the named `cap` integration), `Tokens` (only
      hashes are stored), `Files` (uploaded documents, sealed objects), `Mail` (through the environment's email
      connection, else `KET_SMTP_URL`).
    * `DSRStore` (`app:dsr_submissions`): an access export contains the person's submissions, an erasure redacts them.

    * `Page` (with `Theme` and `Markdown`): the HTML of the hosted pages, the preview and the widget's form, #275.

  `KetWeb.DataRequests` serves the public endpoints and pages under `/p/v1/dsr`.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Alerts,
      Ket.Analytics,
      Ket.Audit,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Messaging,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Users,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Assets,
      Captcha,
      Copy,
      Definition,
      DSRStore,
      Files,
      Form,
      Forms,
      Jobs.Sweep,
      Limits,
      Mail,
      Markdown,
      Page,
      Submission,
      Submissions,
      Theme
    ]

  @doc "Oban contribution (`Ket.Jobs`): the hourly expiry and retention sweep."
  def jobs, do: [crontab: [Ket.DataRequests.Jobs.Sweep.cron()]]
end
