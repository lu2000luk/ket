defmodule Ket.Test.FakeForms do
  @moduledoc """
  The form platform APIs of `Ket.Integrations.Forms` as one fake (14 Part B), Bandit on port 0, each under its own
  path prefix (`/typeform`, `/google`, `/tally`, `/jotform`, `/surveymonkey`, `/formbricks`, `/limesurvey`,
  `/fillout`). Definitions and responses come from the recorded fixtures in `test/support/fixtures/forms/`: one
  logical form ("Product NPS": an NPS question, a 5-point rating, a Free / Pro choice, an open text, one question
  Ket skips, the `ket_respondent` hidden field) and two responses (9 / 4 / Pro with the respondent hidden field,
  3 / 2 / Free without), in each platform's own shape. The respondent value is `__RESPONDENT__` in the fixtures and
  `put(fake, :token, t)` sets what is served; `add(fake, platform, item)` appends a response.
  `log/1` lists `{method, path, query, body}`.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @dir Path.expand("fixtures/forms", __DIR__)
  @platforms ~w(typeform google_forms tally jotform surveymonkey formbricks limesurvey fillout)

  def start do
    fixtures =
      Map.new(
        @platforms,
        &{&1, @dir |> Path.join(&1 <> ".json") |> File.read!() |> Jason.decode!()}
      )

    {:ok, agent} = Agent.start(fn -> %{fixtures: fixtures, extra: %{}, token: "", log: []} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  @doc "The base URLs for `config :ket, Ket.Integrations.Forms, base_urls:`."
  def base_urls(%{url: u}),
    do: %{
      "typeform" => u <> "/typeform",
      "typeform_eu" => u <> "/typeform",
      "google_forms" => u <> "/google",
      "google_drive" => u <> "/google",
      "google_oauth" => u <> "/google",
      "google_jwks" => u <> "/google/jwks",
      "tally" => u <> "/tally",
      "jotform" => u <> "/jotform",
      "surveymonkey" => u <> "/surveymonkey",
      "formbricks" => u <> "/formbricks",
      "fillout" => u <> "/fillout"
    }

  @doc "The fixture of `platform` (as decoded, `__RESPONDENT__` unreplaced)."
  def fixture(platform),
    do: @dir |> Path.join(platform <> ".json") |> File.read!() |> Jason.decode!()

  def put(%{agent: a}, key, value), do: Agent.update(a, &Map.put(&1, key, value))

  @doc "Appends a response item (platform shape) to `platform`'s responses."
  def add(%{agent: a}, platform, item),
    do:
      Agent.update(a, fn s ->
        %{s | extra: Map.update(s.extra, platform, [item], &(&1 ++ [item]))}
      end)

  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  # --- plug -----------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_body(conn)
    q = conn.query_params

    Agent.update(agent, fn s ->
      %{s | log: [{conn.method, conn.request_path, q, body} | s.log]}
    end)

    st = Agent.get(agent, & &1)
    [platform | rest] = conn.path_info

    case route(platform, conn.method, rest, q, body, st) do
      {status, reply} -> json(conn, status, reply, st.token)
      :not_found -> json(conn, 404, %{"message" => "not found"}, "")
    end
  end

  defp json(conn, status, reply, token) do
    body = reply |> Jason.encode!() |> String.replace("__RESPONDENT__", token)
    conn |> put_resp_content_type("application/json") |> send_resp(status, body)
  end

  defp fx(st, p), do: st.fixtures[p]
  defp items(st, p, key), do: (fx(st, p)[key] || []) ++ Map.get(st.extra, p, [])

  # --- Typeform -----------------------------------------------------------------------------------------------------

  defp route("typeform", "GET", ["forms"], _q, _b, st), do: {200, fx(st, "typeform")["forms"]}

  defp route("typeform", "GET", ["forms", "tf1"], _q, _b, st),
    do: {200, fx(st, "typeform")["definition"]}

  defp route("typeform", "GET", ["forms", "tf1", "responses"], q, _b, st) do
    rs =
      for r <- items(st, "typeform", "responses"),
          q["since"] == nil or r["submitted_at"] >= q["since"],
          do: r

    {200, %{"items" => rs, "total_items" => length(rs), "page_count" => 1}}
  end

  defp route("typeform", "PUT", ["forms", "tf1", "webhooks", tag], _q, _b, _st),
    do: {200, %{"tag" => tag}}

  # --- Google -------------------------------------------------------------------------------------------------------

  defp route("google", "POST", ["token"], _q, _b, _st),
    do: {200, %{"access_token" => "g-at", "expires_in" => 3599}}

  defp route("google", "GET", ["drive", "v3", "files"], _q, _b, st),
    do: {200, fx(st, "google_forms")["files"]}

  defp route("google", "GET", ["jwks"], _q, _b, st), do: {200, %{"keys" => st[:jwks] || []}}

  defp route("google", "GET", ["v1", "forms", "gf1"], _q, _b, st),
    do: {200, fx(st, "google_forms")["definition"]}

  defp route("google", "GET", ["v1", "forms", "gf1", "responses"], q, _b, st) do
    since =
      case q["filter"] do
        "timestamp >= " <> t -> t
        _ -> nil
      end

    rs =
      for r <- items(st, "google_forms", "responses"),
          since == nil or r["lastSubmittedTime"] >= since,
          do: r

    {200, %{"responses" => rs}}
  end

  defp route("google", "GET", ["v1", "forms", "gf1", "responses", id], _q, _b, st) do
    case Enum.find(items(st, "google_forms", "responses"), &(&1["responseId"] == id)) do
      nil -> :not_found
      r -> {200, r}
    end
  end

  defp route("google", "POST", ["v1", "forms", "gf1", "watches"], _q, b, _st) do
    event = get_in(Jason.decode!(b), ["watch", "eventType"])
    expires = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.to_iso8601()

    {200,
     %{"id" => "w-" <> String.downcase(event), "eventType" => event, "expireTime" => expires}}
  end

  # --- Tally --------------------------------------------------------------------------------------------------------

  defp route("tally", "GET", ["forms"], _q, _b, st), do: {200, fx(st, "tally")["forms"]}

  defp route("tally", "GET", ["forms", "tl1"], _q, _b, st),
    do: {200, fx(st, "tally")["definition"]}

  defp route("tally", "GET", ["forms", "tl1", "submissions"], q, _b, st) do
    all = items(st, "tally", "submissions")

    rs =
      if a = q["afterId"], do: all |> Enum.drop_while(&(&1["id"] != a)) |> Enum.drop(1), else: all

    {200, %{"submissions" => rs, "questions" => fx(st, "tally")["questions"], "hasMore" => false}}
  end

  defp route("tally", "POST", ["webhooks"], _q, _b, _st), do: {201, %{"id" => "twh1"}}

  # --- Jotform ------------------------------------------------------------------------------------------------------

  defp route("jotform", "GET", ["user", "forms"], _q, _b, st),
    do: {200, fx(st, "jotform")["forms"]}

  defp route("jotform", "GET", ["form", "jf1"], _q, _b, st), do: {200, fx(st, "jotform")["form"]}

  defp route("jotform", "GET", ["form", "jf1", "questions"], _q, _b, st),
    do: {200, fx(st, "jotform")["questions"]}

  defp route("jotform", "GET", ["form", "jf1", "submissions"], q, _b, st) do
    since = q["filter"] && Jason.decode!(q["filter"])["created_at:gt"]

    rs =
      for s <- items(st, "jotform", "submissions"), since == nil or s["created_at"] > since, do: s

    {200, %{"responseCode" => 200, "content" => rs}}
  end

  defp route("jotform", "GET", ["submission", id], _q, _b, st) do
    case Enum.find(items(st, "jotform", "submissions"), &(&1["id"] == id)) do
      nil -> :not_found
      s -> {200, %{"responseCode" => 200, "content" => s}}
    end
  end

  defp route("jotform", "POST", ["form", "jf1", "webhooks"], _q, _b, _st),
    do: {200, %{"responseCode" => 200, "content" => %{"0" => "hook"}}}

  # --- SurveyMonkey -------------------------------------------------------------------------------------------------

  defp route("surveymonkey", "GET", ["v3", "surveys"], _q, _b, st),
    do: {200, fx(st, "surveymonkey")["surveys"]}

  defp route("surveymonkey", "GET", ["v3", "surveys", "sm1", "details"], _q, _b, st),
    do: {200, fx(st, "surveymonkey")["details"]}

  defp route("surveymonkey", "GET", ["v3", "surveys", "sm1", "collectors"], _q, _b, st),
    do: {200, fx(st, "surveymonkey")["collectors"]}

  defp route("surveymonkey", "GET", ["v3", "surveys", "sm1", "responses", "bulk"], q, _b, st) do
    since = q["start_modified_at"]

    rs =
      for r <- items(st, "surveymonkey", "responses"),
          since == nil or String.slice(r["date_modified"], 0, 19) >= since,
          do: r

    {200, %{"data" => rs, "per_page" => 100, "page" => 1, "total" => length(rs), "links" => %{}}}
  end

  defp route(
         "surveymonkey",
         "GET",
         ["v3", "surveys", "sm1", "responses", id, "details"],
         _q,
         _b,
         st
       ) do
    case Enum.find(items(st, "surveymonkey", "responses"), &(&1["id"] == id)) do
      nil -> :not_found
      r -> {200, r}
    end
  end

  defp route("surveymonkey", "POST", ["v3", "webhooks"], _q, _b, _st),
    do: {201, %{"id" => "smw1"}}

  # --- Formbricks ---------------------------------------------------------------------------------------------------

  defp route("formbricks", "GET", ["api", "v1", "management", "surveys"], _q, _b, st),
    do: {200, fx(st, "formbricks")["surveys"]}

  defp route("formbricks", "GET", ["api", "v1", "management", "surveys", "fb1"], _q, _b, st),
    do: {200, fx(st, "formbricks")["survey"]}

  defp route("formbricks", "GET", ["api", "v2", "management", "responses"], q, _b, st) do
    since = q["startDate"]

    rs =
      for r <- items(st, "formbricks", "responses"),
          since == nil or r["updatedAt"] >= since,
          do: r

    {200, %{"data" => rs, "meta" => %{"total" => length(rs)}}}
  end

  defp route("formbricks", "POST", ["api", "v2", "management", "webhooks"], _q, _b, st),
    do: {201, %{"data" => %{"id" => "fbw1", "secret" => st[:formbricks_secret]}}}

  # --- LimeSurvey (JSON-RPC) ----------------------------------------------------------------------------------------

  defp route("limesurvey", "POST", ["index.php", "admin", "remotecontrol"], _q, b, st) do
    %{"method" => m, "params" => params} = Jason.decode!(b)
    {200, %{"id" => 1, "result" => rpc(m, params, st), "error" => nil}}
  end

  # --- Fillout ------------------------------------------------------------------------------------------------------

  defp route("fillout", "GET", ["v1", "api", "forms"], _q, _b, st),
    do: {200, fx(st, "fillout")["forms"]}

  defp route("fillout", "GET", ["v1", "api", "forms", "fo1"], _q, _b, st),
    do: {200, fx(st, "fillout")["form"]}

  defp route("fillout", "GET", ["v1", "api", "forms", "fo1", "submissions"], q, _b, st) do
    since = q["afterDate"]

    rs =
      for s <- items(st, "fillout", "submissions"),
          since == nil or s["submissionTime"] > since,
          do: s

    {200, %{"responses" => rs, "totalResponses" => length(rs), "pageCount" => 1}}
  end

  defp route("fillout", "GET", ["v1", "api", "forms", "fo1", "submissions", id], _q, _b, st) do
    case Enum.find(items(st, "fillout", "submissions"), &(&1["submissionId"] == id)) do
      nil -> :not_found
      s -> {200, %{"submission" => s}}
    end
  end

  defp route("fillout", "POST", ["v1", "api", "webhook", "create"], _q, _b, _st),
    do: {200, %{"id" => 4242}}

  defp route(_platform, _method, _path, _q, _b, _st), do: :not_found

  defp rpc("get_session_key", ["lime", "lime-pass"], _st), do: "sess1"
  defp rpc("get_session_key", _params, _st), do: %{"status" => "Invalid user name or password"}
  defp rpc("release_session_key", _params, _st), do: "OK"
  defp rpc("list_surveys", ["sess1" | _], st), do: fx(st, "limesurvey")["surveys"]
  defp rpc("get_language_properties", ["sess1" | _], st), do: fx(st, "limesurvey")["language"]
  defp rpc("list_questions", ["sess1", 123_456 | _], st), do: fx(st, "limesurvey")["questions"]

  defp rpc("get_question_properties", ["sess1", qid | _], st),
    do:
      fx(st, "limesurvey")["answeroptions"][to_string(qid)] ||
        %{"answeroptions" => "No available answer options"}

  defp rpc(
         "export_responses",
         ["sess1", 123_456, "json", _lang, "complete", "code", "long", from | _],
         st
       ) do
    case for(r <- items(st, "limesurvey", "responses"), from == nil or r["id"] >= from, do: r) do
      [] ->
        %{"status" => "No Response found for Token"}

      rs ->
        # the older export shape: each response keyed by its id
        out = %{"responses" => for(r <- rs, do: %{to_string(r["id"]) => r})}
        out |> Jason.encode!() |> String.replace("__RESPONDENT__", st.token) |> Base.encode64()
    end
  end

  defp rpc(_m, _params, _st), do: %{"status" => "Invalid session key"}
end
