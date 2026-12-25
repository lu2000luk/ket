defmodule Ket.Events.Builtin do
  @moduledoc """
  The built-in event registry (02 §2.1): every `$`-prefixed name Ket defines, with the properties it expects. A
  `$` name that is not here is stored as sent with the ingestion warning `unknown_builtin` (02 §2.2 risk: PostHog
  payloads share the namespace), and so is `$session_start`, which is synthetic (query time only, §3.2) and never
  sent by a conforming SDK. A built-in that lacks one of its `required` properties is stored with the warning
  `missing_builtin_property`.

  `expected` lists the properties SDKs set (the §3.1/§3.3/§3.6 capture tables): autocomplete and the definitions
  of `Ket.Events` show them; only `required` is checked at ingest.
  """

  @registry %{
    "$pageview" => {~w($current_url), ~w($current_url $title $referrer $pathname $host)},
    "$pageleave" =>
      {[], ~w($current_url $prev_pageview_duration_ms $prev_pageview_max_scroll_pct $doc_height)},
    "$screen" => {~w($screen_name), ~w($screen_name)},
    "$identify" => {[], []},
    "$create_alias" => {~w($previous_id), ~w($previous_id)},
    "$groupidentify" => {~w($group_type $group_key), ~w($group_type $group_key)},
    "$set" => {[], []},
    "$autocapture" => {[], ~w($event_type $elements_chain $current_url)},
    "$rageclick" => {[], ~w($elements_chain $current_url)},
    "$heatmap" => {~w($heatmap_points), ~w($heatmap_points $viewport_width $doc_height)},
    "$web_vitals" =>
      {[], ~w($current_url $web_vitals_LCP_value $web_vitals_INP_value $web_vitals_CLS_value
             $web_vitals_TTFB_value $web_vitals_FCP_value)},
    "$app_installed" => {[], ~w($app_version $app_build)},
    "$app_updated" => {[], ~w($app_version $app_build $previous_version $previous_build)},
    "$app_opened" => {[], ~w($app_version $app_build)},
    "$app_backgrounded" => {[], []},
    "$deep_link_opened" => {[], ~w($url)},
    "$crash" => {[], []},
    "$feedback" =>
      {[],
       ~w($feedback_id kind source sentiment_value sentiment_score rating rating_scale category $crash_id
             has_screenshot)},
    "$ai_request" => {[], []},
    "$ai_interaction" =>
      {~w($ai_conversation_id), ~w($ai_conversation_id $ai_message_id signal value)},
    "$flag_exposure" => {[], ~w($flag_key $variant)},
    "$flag_eval_summary" => {~w($evals), ~w($evals)},
    "$survey_shown" => {[], ~w($survey_id)},
    "$survey_response" => {[], ~w($survey_id)},
    "$message_shown" =>
      {~w($message_key), ~w($message_id $message_key $message_kind $variant $inbox)},
    "$message_clicked" =>
      {~w($message_key), ~w($message_id $message_key $message_kind $variant $button $url $inbox)},
    "$message_dismissed" =>
      {~w($message_key), ~w($message_id $message_key $message_kind $variant $inbox)},
    "$opt_in" => {[], []},
    "$consent" => {[], []},
    # site actions the analytics imports map (12 §9.3)
    "$goal" => {~w(goal), ~w(goal goal_id revenue)},
    "$purchase" => {[], ~w(revenue currency order_id items products)},
    "$cart_updated" => {[], ~w(cart_value currency items products)},
    "$download" => {~w($url), ~w($url $current_url)},
    "$outlink" => {~w($url), ~w($url $current_url)},
    "$search" => {~w(query), ~w(query category results)}
  }

  @names @registry |> Map.keys() |> Enum.sort()

  @doc "The built-in event names, sorted."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "True for a built-in name (`$session_start` is not one: it is never stored)."
  @spec builtin?(String.t()) :: boolean()
  def builtin?(name), do: Map.has_key?(@registry, name)

  @doc "The properties a built-in expects, or `[]`."
  @spec expected(String.t()) :: [String.t()]
  def expected(name), do: @registry |> Map.get(name, {[], []}) |> elem(1)

  @doc "The properties a built-in must carry, or `[]`."
  @spec required(String.t()) :: [String.t()]
  def required(name), do: @registry |> Map.get(name, {[], []}) |> elem(0)

  @doc """
  The ingestion warning of an event `name` with decoded `props`: `:unknown_builtin` for a `$` name that is not a
  built-in, `:missing_builtin_property` for a built-in without one of its required properties, else nil.
  """
  @spec check(String.t(), map()) :: nil | :unknown_builtin | :missing_builtin_property
  def check("$" <> _ = name, props) do
    case Map.fetch(@registry, name) do
      :error ->
        :unknown_builtin

      {:ok, {req, _}} ->
        if Enum.all?(req, &present?(props[&1])), do: nil, else: :missing_builtin_property
    end
  end

  def check(_name, _props), do: nil

  defp present?(v), do: v not in [nil, "", :null]
end
