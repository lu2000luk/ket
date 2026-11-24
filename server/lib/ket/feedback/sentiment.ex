defmodule Ket.Feedback.Sentiment do
  @moduledoc """
  Configurable sentiment options (06 §3.6, R-10): a list of `%{"value", "label", "icon", "score"}` (string keys, the
  JSON form stored in settings and sent to SDKs and scripts), list order = display order.

  `validate/1` is the one check shared by the Op, the dashboard and script deploys: 2 to 10 options, `value`
  matching `^[a-z][a-z0-9_]{0,31}$` and unique, `label` 1..40 characters, `icon` at most 16, `score` a number in
  [0, 1] and unique. A violation is `invalid_input` with `details.reason = "sentiment_options"`.

  `resolve/3` snapshots a submitted `value` against the effective list: `{value, label, score}` as stored on the
  feedback row. A value removed from the configuration within the last 24 h (`removed`, kept by
  `Ket.Feedback.Settings`) still resolves, for widgets that loaded the old config; anything else is
  `invalid_input` with `details.reason = "unknown_sentiment"`.
  """
  alias Ket.Error

  @builtin [
    %{"value" => "negative", "label" => "Negative", "icon" => "thumbs-down", "score" => 0.0},
    %{"value" => "neutral", "label" => "Neutral", "icon" => nil, "score" => 0.5},
    %{"value" => "positive", "label" => "Positive", "icon" => "thumbs-up", "score" => 1.0}
  ]
  @value ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @grace_s 86_400

  @doc "The built-in default set (negative 0, neutral 0.5, positive 1)."
  @spec builtin() :: [map()]
  def builtin, do: @builtin

  @doc "Seconds a removed option keeps resolving (24 h)."
  def grace_s, do: @grace_s

  @doc "Checks and normalizes an option list (string or atom keys); `{:ok, options}` in the stored form."
  @spec validate(term()) :: {:ok, [map()]} | {:error, Error.t()}
  def validate(list) when is_list(list) and length(list) in 2..10 do
    opts = Enum.map(list, &normalize/1)

    cond do
      Enum.member?(opts, :error) ->
        invalid(
          "each option needs a value matching ^[a-z][a-z0-9_]{0,31}$, a label of 1..40 characters, " <>
            "an icon of at most 16 characters and a score in [0, 1]"
        )

      dup?(opts, "value") ->
        invalid("option values must be unique")

      dup?(opts, "score") ->
        invalid("option scores must be unique")

      true ->
        {:ok, opts}
    end
  end

  def validate(_), do: invalid("sentiment_options takes 2 to 10 options")

  defp dup?(opts, k), do: length(Enum.uniq_by(opts, & &1[k])) != length(opts)

  defp normalize(%{} = o) do
    value = get(o, "value")
    label = get(o, "label")
    icon = get(o, "icon")
    score = get(o, "score")

    if value?(value) and label?(label) and icon?(icon) and score?(score),
      do: %{"value" => value, "label" => label, "icon" => icon, "score" => score / 1},
      else: :error
  end

  defp normalize(_), do: :error

  defp value?(v), do: is_binary(v) and v =~ @value
  defp label?(l), do: is_binary(l) and String.length(l) in 1..40
  defp icon?(i), do: is_nil(i) or (is_binary(i) and String.length(i) <= 16)
  defp score?(s), do: is_number(s) and s >= 0 and s <= 1

  # OpenApiSpex casts nested objects to atom keys; stored JSON has string keys
  @atoms %{"value" => :value, "label" => :label, "icon" => :icon, "score" => :score}
  defp get(o, k), do: Map.get(o, k, Map.get(o, @atoms[k]))

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg, %{reason: "sentiment_options"})}

  @doc """
  The stored `{value, label, score}` of `value` against `options` (the effective list), else a recently removed
  option (`removed`: `[%{"option" => option, "removed_at" => unix_s}]`) younger than 24 h at `now` (unix s).
  """
  @spec resolve(String.t(), [map()], [map()], integer()) ::
          {:ok, {String.t(), String.t(), float()}} | {:error, Error.t()}
  def resolve(value, options, removed, now \\ System.os_time(:second)) do
    recent = for %{"option" => o, "removed_at" => at} <- removed, now - at < @grace_s, do: o

    case Enum.find(options ++ recent, &(&1["value"] == value)) do
      %{"label" => l, "score" => s} ->
        {:ok, {value, l, s / 1}}

      nil ->
        {:error,
         Error.new(:invalid_input, "unknown sentiment #{inspect(value)}", %{
           reason: "unknown_sentiment"
         })}
    end
  end

  @doc "The option whose score is nearest `score` (ties: the lower option), as `{value, label, score}`."
  @spec nearest([map()], number()) :: {String.t(), String.t(), float()} | nil
  def nearest(options, score) do
    case Enum.min_by(options, &{abs(&1["score"] - score), &1["score"]}, fn -> nil end) do
      %{"value" => v, "label" => l, "score" => s} -> {v, l, s / 1}
      nil -> nil
    end
  end
end
