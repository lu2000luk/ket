defmodule Ket.Scripts.Dispatch.Result do
  @moduledoc """
  Hook results checked against the catalog's `result_schema` (03 §6.2 rule 7): an invalid result is the handler's
  failure (`status: invalid_result`, counted by the breaker, fail mode applies). `nil` (undefined) is always valid:
  it means "no result" for pick hooks.

  The checks cover the shapes the call sites read (03 §7, §8 "result shapes"):

  | schema | valid result |
  |---|---|
  | `nil` | anything (the return value is ignored) |
  | `ModelPick` | an alias or model id string, a list of them, `{"model": id}` or `{"chain": [id, ...]}` |
  | `AliasResolution` | a model string (`$$ket:alias=<alias>`, `raw:<provider>/<model>`, an alias) or a ModelRef `{"id": …}` |
  | `string \\| undefined` | a non-empty string (a variant key) or `{"variant": key}` |
  | `TransformResult \\| void` | `{"drop"?: [event id], "set"?: {event id: object}}` |
  | `PolicyTargetResult \\| undefined` | `{"dims": {name: number}}` or `{"cohort": key}` |
  | `Record<string, PolicyAssignment \\| null> \\| undefined` | an object |
  | `AiUpstreamRequest`, `AiClientResponse`, `AiStreamResult`, `AiErrorVerdict`, `InsightTransformResult` | an object |
  | `Response \\| JsonValue`, `CompVal<K>` | any JSON value (the call site checks the rest) |
  | `EvalScore \| undefined` | a number, a boolean, or `{"score"?: number, "passed"?: boolean, "reason"?}` |
  | `DatasetEntry[] \| undefined` | a list of objects (the preprocess checks each as a dataset item) |
  | `ProviderSendResult` | `{"status": "sent"}` (`providerMessageId` a string, `costMicros` a non-negative integer, both optional), `{"status": "rejected", "reason": string, "suppress"?: "hard_bounce" \| "invalid"}` or `{"status": "retry", "retryAfterMs"?: integer ≥ 0, "reason"?: string}` |
  | `ProviderCallbackResult` | `{"events": [{"providerMessageId": string, "status": delivered \| bounced \| complained \| opened \| clicked \| unsubscribed, "bounce"?: hard \| soft, "ts"?}], "response"?: {"status": 100..599, "body"?: string}}` |
  | `JourneyNodeResult` | `{"port": string, "data"?: object}` (the journey checks the port and `data` schema) |
  | `UiPropsResult \| undefined` | an object (merged into the UI's props, then checked against its `props_schema`) |

  Unknown schema names accept any JSON value.
  """

  @objects ~w(AiUpstreamRequest AiClientResponse AiStreamResult AiErrorVerdict InsightTransformResult)

  @spec valid?(String.t() | nil, term()) :: boolean()
  def valid?(_schema, nil), do: true
  def valid?(nil, _result), do: true

  def valid?("ModelPick", r),
    do: model?(r) or (is_list(r) and r != [] and Enum.all?(r, &model?/1))

  def valid?("AliasResolution", r),
    do: (is_binary(r) and r != "") or match?(%{"id" => id} when is_binary(id) and id != "", r)

  def valid?("string | undefined", r),
    do: (is_binary(r) and r != "") or match?(%{"variant" => v} when is_binary(v) and v != "", r)

  def valid?("TransformResult | void", %{} = r) do
    Map.keys(r) -- ["drop", "set"] == [] and
      (r["drop"] == nil or (is_list(r["drop"]) and Enum.all?(r["drop"], &is_binary/1))) and
      (r["set"] == nil or (is_map(r["set"]) and Enum.all?(r["set"], fn {_, v} -> is_map(v) end)))
  end

  def valid?("PolicyTargetResult | undefined", %{"dims" => d}) when is_map(d),
    do: Enum.all?(d, fn {_, v} -> is_number(v) end)

  def valid?("PolicyTargetResult | undefined", %{"cohort" => c}), do: is_binary(c)
  def valid?("Record<string, PolicyAssignment | null> | undefined", r), do: is_map(r)

  def valid?("EvalScore | undefined", r) when is_number(r) or is_boolean(r), do: true

  def valid?("EvalScore | undefined", %{} = r),
    do: is_number(r["score"]) or is_boolean(r["passed"])

  def valid?("EvalScore | undefined", _r), do: false
  def valid?("DatasetEntry[] | undefined", r), do: is_list(r) and Enum.all?(r, &is_map/1)

  def valid?("ProviderSendResult", %{"status" => "sent"} = r),
    do:
      opt?(r["providerMessageId"], &(is_binary(&1) and byte_size(&1) in 1..998)) and
        opt?(r["costMicros"], &(is_integer(&1) and &1 >= 0))

  def valid?("ProviderSendResult", %{"status" => "rejected", "reason" => reason} = r),
    do: is_binary(reason) and r["suppress"] in [nil, "hard_bounce", "invalid"]

  def valid?("ProviderSendResult", %{"status" => "retry"} = r),
    do: opt?(r["retryAfterMs"], &(is_integer(&1) and &1 >= 0)) and opt?(r["reason"], &is_binary/1)

  def valid?("ProviderSendResult", _r), do: false

  def valid?("ProviderCallbackResult", %{"events" => events} = r) when is_list(events),
    do: Enum.all?(events, &callback_event?/1) and opt?(r["response"], &response?/1)

  def valid?("ProviderCallbackResult", _r), do: false

  def valid?("JourneyNodeResult", %{"port" => p} = r) when is_binary(p),
    do: r["data"] == nil or is_map(r["data"])

  def valid?("JourneyNodeResult", _r), do: false
  def valid?("UiPropsResult | undefined", r), do: is_map(r)
  def valid?(schema, r) when schema in @objects, do: is_map(r)

  def valid?(schema, _r)
      when schema in [
             "TransformResult | void",
             "PolicyTargetResult | undefined"
           ],
      do: false

  def valid?(_schema, _r), do: true

  defp opt?(nil, _check), do: true
  defp opt?(v, check), do: check.(v)

  @callback_statuses ~w(delivered bounced complained opened clicked unsubscribed)

  defp callback_event?(%{"providerMessageId" => id, "status" => s} = e),
    do:
      is_binary(id) and id != "" and s in @callback_statuses and
        e["bounce"] in [nil, "hard", "soft"] and opt?(e["ts"], &is_integer/1)

  defp callback_event?(_e), do: false

  defp response?(%{"status" => s} = r),
    do: is_integer(s) and s in 100..599 and opt?(r["body"], &is_binary/1)

  defp response?(_r), do: false

  defp model?(s) when is_binary(s), do: s != ""
  defp model?(%{"model" => m}) when is_binary(m), do: m != ""

  defp model?(%{"chain" => [_ | _] = c}),
    do: Enum.all?(c, &(is_binary(&1) or match?(%{"id" => _}, &1)))

  defp model?(%{"id" => id}) when is_binary(id), do: true
  defp model?(_), do: false
end
