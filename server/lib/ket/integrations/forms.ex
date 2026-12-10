defmodule Ket.Integrations.Forms do
  @moduledoc """
  The form platform kinds (14 Part B, R-32), capability `survey_source`: `google_forms`, `typeform`, `tally`,
  `jotform`, `surveymonkey`, `formbricks`, `limesurvey`, `fillout` and the generic `form_webhook`. A kind reads a
  platform's forms, definitions and responses into the shapes below; `Ket.Feedback.Imports` maps them to Ket survey
  questions and imports the responses as survey feedback. Kinds implement this behaviour next to
  `Ket.Integrations.Kind`, whose `sync/3` and `receive/3` they hand to `Ket.Feedback.Imports` (`sync/3`,
  `receive/3` here).

    * `forms/2`: the forms the credentials reach, `[%{"id", "title", "url"}]`;
    * `definition/3`: one form, `%{"id", "title", "url", "questions", "hidden"}` where each question is
      `%{"ref", "title", "kind", "suggest", "low", "high", "choices"}`: `ref` the platform's question id, `kind`
      its own type name, `suggest` the proposed Ket type (`nps`, `rating`, `single_choice`, `multi_choice`,
      `open_text`, `respondent`, or `skip` for matrix, ranking, file upload and the like), `low` / `high` the
      bounds of a scale, `choices` the option labels; `hidden` the hidden field / URL parameter names;
    * `responses/4`: a page after `cursor` (the kind's own map): `{:ok, responses, cursor, more?}`, each response
      `%{"id", "submitted_at" (ISO 8601), "answers" => %{ref => value}, "hidden" => %{name => value}, "email"}`
      with a number for scales, a label for a single choice, a list of labels for several, text otherwise;
    * optional `response/4` (one response by id: platforms whose pushes carry ids only), `push/3` (a verified
      inbound request → `{:responses, form_id, [response]}`, `{:fetch, form_id, [id]}`, `{:poll, form_id}`,
      `{:definition, form_id}` or `:ignore`), `watch/4` (registers the platform's webhook or watch for a form:
      `%{url, secret}` → the push state to keep, which may carry a `secret` the endpoint must take) and
      `renew/4` (a watch that expires);
    * `poll_minutes/0` (the poll interval) and `link_style/0` (`:query` or `:hash`: where a per-user link puts the
      respondent parameter).

  HTTP goes through `Ket.Integrations.AdSpend.request/4` (retries on 429 and 5xx, the vendor's message on errors).
  `config :ket, #{inspect(__MODULE__)}, base_urls: %{service => url}, allow_hosts: [...], tries: n` points the kinds
  at a fake (`Ket.Test.FakeForms`).
  """
  alias Ket.Integrations
  alias Ket.Integrations.AdSpend

  alias Ket.Integrations.Kinds.Forms.{
    Fillout,
    Formbricks,
    FormWebhook,
    GoogleForms,
    Jotform,
    LimeSurvey,
    SurveyMonkey,
    Tally,
    Typeform
  }

  @type install :: Ket.Integrations.Kind.install()
  @type push ::
          {:responses, String.t(), [map()]}
          | {:fetch, String.t(), [String.t()]}
          | {:poll, String.t()}
          | {:definition, String.t()}
          | :ignore

  @callback forms(install(), keyword()) :: {:ok, [map()]} | {:error, String.t()}
  @callback definition(install(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback responses(install(), String.t(), map(), keyword()) ::
              {:ok, [map()], map(), boolean()} | {:error, String.t()}
  @callback response(install(), String.t(), String.t(), keyword()) ::
              {:ok, map()} | {:error, String.t()}
  @callback push(install(), map(), keyword()) :: {:ok, push()} | {:error, String.t()}
  @callback watch(install(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback renew(install(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback poll_minutes() :: pos_integer()
  @callback link_style() :: :query | :hash
  @optional_callbacks response: 4, push: 3, watch: 4, renew: 4

  @kinds %{
    "google_forms" => GoogleForms,
    "typeform" => Typeform,
    "tally" => Tally,
    "jotform" => Jotform,
    "surveymonkey" => SurveyMonkey,
    "formbricks" => Formbricks,
    "limesurvey" => LimeSurvey,
    "fillout" => Fillout,
    "form_webhook" => FormWebhook
  }
  @capability "survey_source"

  @base %{
    "google_forms" => "https://forms.googleapis.com",
    "google_drive" => "https://www.googleapis.com",
    "google_oauth" => "https://oauth2.googleapis.com",
    "google_jwks" => "https://www.googleapis.com/oauth2/v3/certs",
    "typeform" => "https://api.typeform.com",
    "typeform_eu" => "https://api.eu.typeform.com",
    "tally" => "https://api.tally.so",
    "jotform" => "https://api.jotform.com",
    "jotform_eu" => "https://eu-api.jotform.com",
    "jotform_hipaa" => "https://hipaa-api.jotform.com",
    "surveymonkey" => "https://api.surveymonkey.com",
    "surveymonkey_eu" => "https://api.eu.surveymonkey.com",
    "surveymonkey_ca" => "https://api.surveymonkey.ca",
    "formbricks" => "https://app.formbricks.com",
    "fillout" => "https://api.fillout.com",
    "fillout_eu" => "https://eu-api.fillout.com"
  }

  @doc "The form platform kinds, key → module."
  @spec kinds() :: %{String.t() => module()}
  def kinds, do: @kinds

  @doc "The module of form kind `kind`, or nil."
  @spec module(String.t()) :: module() | nil
  def module(kind), do: @kinds[kind]

  @doc "The capability an install must provide to feed a survey."
  def capability, do: @capability

  # --- calls (errors masked, raises are the call's failure) ----------------------------------------------------------

  @doc "`forms/2` of `inst`'s kind."
  def forms(inst, opts \\ []), do: call(inst, :forms, [opts])

  @doc "`definition/3` of `inst`'s kind."
  def definition(inst, form_id, opts \\ []), do: call(inst, :definition, [form_id, opts])

  @doc "`responses/4` of `inst`'s kind."
  def responses(inst, form_id, cursor, opts \\ []),
    do: call(inst, :responses, [form_id, cursor || %{}, opts])

  @doc "`response/4` of `inst`'s kind (`{:error, _}` when it has none)."
  def response(inst, form_id, id, opts \\ []), do: call(inst, :response, [form_id, id, opts])

  @doc "`push/3` of `inst`'s kind (`:ignore` when it has none)."
  def push(inst, request, opts \\ []) do
    if exports?(inst, :push, 3), do: call(inst, :push, [request, opts]), else: {:ok, :ignore}
  end

  @doc "`watch/4` of `inst`'s kind (`:none` when the platform has no push Ket can register)."
  def watch(inst, form_id, target, opts \\ []) do
    if exports?(inst, :watch, 4), do: call(inst, :watch, [form_id, target, opts]), else: :none
  end

  @doc "`renew/4` of `inst`'s kind (`:none` when its watches do not expire)."
  def renew(inst, form_id, state, opts \\ []) do
    if exports?(inst, :renew, 4), do: call(inst, :renew, [form_id, state, opts]), else: :none
  end

  @doc "The poll interval of `kind` in minutes."
  def poll_minutes(kind), do: if(mod = @kinds[kind], do: mod.poll_minutes(), else: 5)

  @doc "Where `kind`'s per-user links carry the respondent parameter: `:query` or `:hash`."
  def link_style(kind), do: if(mod = @kinds[kind], do: mod.link_style(), else: :query)

  defp exports?(inst, fun, arity) do
    mod = @kinds[inst.kind]
    mod != nil and Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity)
  end

  defp call(inst, fun, args) do
    cond do
      @kinds[inst.kind] == nil ->
        {:error, "#{inst.kind} is not a form platform"}

      exports?(inst, fun, length(args) + 1) ->
        Integrations.guarded(inst, fn -> apply(@kinds[inst.kind], fun, [inst | args]) end)

      true ->
        {:error, "#{inst.kind} does not support #{fun}"}
    end
  end

  # --- the Kind callbacks the form kinds share ------------------------------------------------------------------------

  @doc "The kinds' `test/2`: the forms the credentials reach."
  def test(inst, opts) do
    with {:ok, forms} <- forms(inst, opts),
         do:
           {:ok,
            %{forms: length(forms), form_ids: forms |> Enum.take(20) |> Enum.map(& &1["id"])}}
  end

  # Ket.Feedback depends on Ket.Integrations, so the importer is named at run time (no compile-time cycle)
  defp imports, do: Module.concat(["Ket", "Feedback", "Imports"])

  @doc "The kinds' `sync/3`: an import run of the surveys linked to the install (`Ket.Feedback.Imports.sync/3`)."
  def sync(inst, args, opts), do: imports().sync(inst, args, opts)

  @doc "The kinds' `receive/3`: a verified push (`Ket.Feedback.Imports.receive/3`)."
  def receive(inst, request, opts), do: imports().receive(inst, request, opts)

  # --- HTTP and values for the kinds ----------------------------------------------------------------------------------

  @doc "The base URL of `service` (`typeform`, `google_forms`, ...)."
  @spec base(String.t()) :: String.t()
  def base(service), do: (config()[:base_urls] || %{})[service] || Map.fetch!(@base, service)

  @doc "An install's own API URL (self-hosted platforms), else the base of `service`; no trailing slash."
  def api_url(inst, service) do
    case inst.config["api_url"] do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> base(service)
    end
  end

  @doc "One HTTP call (`Ket.Integrations.AdSpend.request/4`) with this module's egress exemptions."
  @spec request(String.t(), String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def request(method, url, headers, opts \\ []) do
    defaults = [allow_hosts: config()[:allow_hosts] || [], tries: config()[:tries] || 3]
    AdSpend.request(method, url, headers, Keyword.merge(defaults, opts))
  end

  @doc "The JSON body of a 2xx answer as a map, else an error naming `what`."
  def body({:ok, %{body: %{} = b}}, _what), do: {:ok, b}
  def body({:ok, %{body: b}}, _what) when is_list(b), do: {:ok, b}
  def body({:ok, _}, what), do: {:error, "#{what} returned an unexpected response"}
  def body(error, _what), do: error

  defp config, do: Application.get_env(:ket, __MODULE__, [])

  @doc "A question of a definition (string keys)."
  @spec question(term(), term(), String.t(), String.t(), map()) :: map()
  def question(ref, title, kind, suggest, extra \\ %{}) do
    Map.merge(
      %{
        "ref" => to_string(ref),
        "title" => title |> to_string() |> String.slice(0, 500),
        "kind" => kind,
        "suggest" => suggest,
        "low" => nil,
        "high" => nil,
        "choices" => []
      },
      extra
    )
  end

  @doc """
  The suggestion for a scale `low..high`: `nps` for 0..10 under an NPS-like title ("recommend"), else `rating`
  when it fits Ket's 2..10 points, else `skip`.
  """
  @spec scale(term(), integer() | nil, integer() | nil) :: String.t()
  def scale(title, 0, 10) do
    if to_string(title) =~ ~r/recommend|empfehl|consigli|recomend|nps/i, do: "nps", else: "rating"
  end

  def scale(_title, low, high) when is_integer(low) and is_integer(high) and (high - low) in 1..9,
    do: "rating"

  def scale(_title, _low, _high), do: "skip"

  @doc "A scale's suggestion and bounds for `question/5`: `{suggest, %{low, high}}`."
  def scaled(title, low, high), do: {scale(title, low, high), %{"low" => low, "high" => high}}

  @doc "A timestamp (ISO 8601 or unix seconds) as ISO 8601 UTC, or nil."
  def iso(nil), do: nil
  def iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def iso(n) when is_integer(n), do: n |> DateTime.from_unix!() |> DateTime.to_iso8601()

  def iso(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        DateTime.to_iso8601(dt)

      _ ->
        # "YYYY-MM-DD HH:MM:SS" (Jotform, LimeSurvey), read as UTC
        case NaiveDateTime.from_iso8601(String.replace(s, " ", "T")) do
          {:ok, n} -> n |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
          _ -> nil
        end
    end
  end

  def iso(_), do: nil

  @doc "An integer from a number or numeric string, else the value unchanged."
  def int(n) when is_integer(n), do: n
  def int(f) when is_float(f) and f == trunc(f), do: trunc(f)

  def int(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} -> n
      _ -> s
    end
  end

  def int(v), do: v

  @doc "Joins `url` and a query map (`&` when it already has one)."
  def with_query(url, q) when q == %{}, do: url

  def with_query(url, q) do
    sep = if String.contains?(url, "?"), do: "&", else: "?"
    url <> sep <> URI.encode_query(q)
  end

  @doc "A request header (lowercase name) of a received request, or nil."
  def header(%{headers: h}, name) when is_map(h), do: h[name]
  def header(_req, _name), do: nil

  @doc "The JSON body of a received request, or an error."
  def json(%{body: body}) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> {:error, "the push is not a JSON object"}
    end
  end
end
