defmodule Ket.Legal.Consistency do
  @moduledoc """
  Compares the text of a policy, agreement or record with what the install does (22 §17), without a model: `check/3`
  finds recipients the text does not name, recipients it names that are gone, retention periods that differ, transfers
  without a safeguard, places nobody recorded and purposes or activities without a legal basis. `facts` is a snapshot
  of today (`Ket.Legal.Facts`).

  A name counts as named when it, or the host behind it, is anywhere in the text; a period is compared in the table
  row or line that starts with the data kind's label. What a text says in other words is the model's part
  (`Ket.Agent.LegalAssist`).
  """
  alias Ket.Legal.Ropa

  # the texts that must name every recipient (GDPR Art 13(1)(e), 28(2), 30(1)(d))
  @recipients ~w(dpa privacy_policy ropa subprocessors)
  @bases ~w(privacy_policy ropa)
  @retention ~w(dpa privacy_policy ropa)
  @infrastructure ~w(infrastructure key_management)
  @groups %{
    "ai_provider" => "AI provider",
    "ai_search" => "AI search engine",
    "messaging" => "message service",
    "crm" => "CRM"
  }

  @type finding :: %{
          kind: String.t(),
          severity: String.t(),
          item: String.t() | nil,
          message: String.t(),
          fix: String.t(),
          quote: String.t() | nil,
          source: String.t()
        }

  @doc "The document types `check/3` knows rules for."
  def types, do: Enum.uniq(@recipients ++ @bases ++ @retention)

  @doc """
  The findings for `text` of document `type`, worst first. `opts`: `old`, the facts the text was made from, finds
  recipients that are gone; `legal_bases`, the owner's picks (`Ket.Legal.Settings`).
  """
  @spec check(String.t(), map(), keyword()) :: [finding()]
  def check(text, facts, opts) do
    type = opts[:type]
    # Markdown escapes and case do not hide a name
    raw = String.replace(text, "\\", "")
    text = String.downcase(raw)

    (on(type, @recipients, fn -> missing(text, facts) ++ gone(text, facts, opts[:old]) end) ++
       on(type, @recipients, fn -> incomplete(facts) end) ++
       on(type, @retention, fn -> retention(raw, facts) end) ++
       on(type, @bases, fn -> bases(type, facts, opts[:legal_bases] || %{}) end))
    |> Enum.sort_by(&{rank(&1.severity), &1.kind, &1.item})
  end

  @doc "The order of severities, the worst first."
  def rank("high"), do: 0
  def rank("medium"), do: 1
  def rank(_), do: 2

  defp on(type, types, fun), do: if(type in types, do: fun.(), else: [])

  defp recipients(facts), do: (facts["subprocessors"] || []) ++ (facts["infrastructure"] || [])

  defp named?(text, e), do: has?(text, e["name"]) or has?(text, e["host"])

  # whole words: "X" is not named by "example"
  defp has?(_text, v) when v in [nil, ""], do: false

  defp has?(text, v),
    do: text =~ ~r/(?<![\p{L}\p{N}])#{Regex.escape(String.downcase(v))}(?![\p{L}\p{N}])/u

  defp missing(text, facts) do
    all = recipients(facts)
    env = facts["env"]["name"]

    for {category, entries} <- Enum.group_by(all, & &1["category"]),
        absent = Enum.reject(entries, &named?(text, &1)),
        absent != [],
        finding <- missing(category, entries, absent, env),
        do: finding
  end

  # none of a kind is named: one finding says so
  defp missing(category, entries, absent, env)
       when is_map_key(@groups, category) and length(entries) == length(absent) do
    names = Enum.map_join(absent, ", ", & &1["name"])

    [
      finding(
        "missing_recipient",
        "high",
        names,
        "The document names no #{@groups[category]}, but the environment #{env} uses #{length(absent)}: #{names}."
      )
    ]
  end

  defp missing(category, _entries, absent, env) do
    severity = if category in @infrastructure, do: "medium", else: "high"

    for e <- absent do
      finding(
        "missing_recipient",
        severity,
        e["name"],
        "The document does not name #{e["name"]}#{purpose(e)}, which the environment #{env} uses."
      )
    end
  end

  defp purpose(%{"purpose" => p}) when is_binary(p) and p != "", do: " (#{p})"
  defp purpose(_), do: ""

  defp gone(_text, _facts, nil), do: []

  defp gone(text, facts, old) do
    now = MapSet.new(recipients(facts), & &1["name"])

    for name <- old |> recipients() |> Enum.map(& &1["name"]) |> Enum.uniq(),
        not MapSet.member?(now, name),
        has?(text, name) do
      finding(
        "removed_recipient",
        "low",
        name,
        "The document names #{name}, which the install no longer uses."
      )
    end
  end

  defp incomplete(facts) do
    unsafe =
      for t <- facts["transfers"] || [], t["safeguard"] in [nil, "none", "not recorded"] do
        finding(
          "transfer_without_safeguard",
          "high",
          t["name"],
          "Data goes to #{t["name"]} in #{t["country"]}, and no transfer mechanism is recorded for it (GDPR Art 46).",
          "Record it with subprocessors.update_entry (mechanism), then render again."
        )
      end

    placeless =
      for e <- recipients(facts), e["location"] in [nil, ""] do
        finding(
          "missing_location",
          "low",
          e["name"],
          "Nobody recorded where #{e["name"]} processes the data.",
          "Set location or country with subprocessors.update_entry, then render again."
        )
      end

    unsafe ++ placeless
  end

  defp retention(text, facts) do
    lines = text |> String.split("\n") |> Enum.map(&String.trim_leading(&1, "|"))

    for r <- facts["retention"] || [],
        labelled = for(l <- lines, rest = after_label(l, r), do: {l, rest}),
        {line, said} <- Enum.take(said(labelled), 1),
        finding = retention_finding(said, r),
        do: Map.put(finding, :quote, String.trim(line))
  end

  # the first line of the data kind with a period, else one that says something else after the label
  defp said(labelled) do
    periods = for {line, rest} <- labelled, p = period(rest), do: {line, p}

    if periods == [],
      do: for({l, rest} <- labelled, rest =~ ~r/[\p{L}\p{N}]/u, do: {l, :unreadable}),
      else: periods
  end

  defp retention_finding(:unreadable, r) do
    finding(
      "retention_unreadable",
      "low",
      r["label"],
      "The period the document gives for #{r["label"]} could not be read; the install keeps them #{words(r["days"])}.",
      "Compare it yourself, or write the period in days, months or years, or as \"until deleted\"."
    )
  end

  defp retention_finding({days, words}, r) do
    if not same?(days, r["days"]) do
      finding(
        "retention_differs",
        "medium",
        r["label"],
        "The document says #{r["label"]} are kept #{words}; the install keeps them #{words(r["days"])}."
      )
    end
  end

  defp same?(%Range{} = range, days) when is_integer(days), do: days in range
  defp same?(said, days), do: said == days

  # what follows the data kind's name at the start of a line, or nil
  defp after_label(line, r) do
    line = line |> String.trim_leading() |> String.trim_leading("- ") |> String.downcase()

    Enum.find_value(
      [r["label"], r["category"]],
      &(is_binary(&1) and rest(line, String.downcase(&1)))
    )
  end

  # "product usage events" does not match "product usage events and sessions"
  defp rest(line, label) do
    with {^label, rest} <- String.split_at(line, String.length(label)),
         true <- rest =~ ~r/\A\s*(\||:|,|for |are |is |kept|\d|until|\z)/ do
      rest
    else
      _ -> nil
    end
  end

  @unit_days %{"day" => 1..1, "week" => 7..7, "month" => 30..31, "year" => 365..366}

  # `{days, words}` of a down-cased line, `days` a range because a month has 30 or 31, nil for "until deleted"; or nil
  defp period(text) do
    case Regex.run(
           ~r/(?<![\d.,])(\d{1,3}(?:,\d{3})|\d{1,6})[\s-]*(day|week|month|year)s?\b/,
           text
         ) do
      [words, n, unit] ->
        n = n |> String.replace(",", "") |> String.to_integer()
        low..high//_ = @unit_days[unit]
        {(n * low)..(n * high)//1, words}

      nil ->
        if text =~ "until deleted", do: {nil, "until deleted"}
    end
  end

  defp words(nil), do: "until deleted"
  defp words(days), do: "#{days} days"

  defp bases(type, facts, picked) do
    purposes =
      for p <- facts["purposes"] || [], not is_map_key(picked, p["key"]) do
        no_basis("purpose", p["key"], p["name"])
      end

    activities =
      for a <- facts["activities"] || [],
          type == "ropa",
          a["legal_basis"] in [nil, "", "not recorded", Ropa.open_basis()],
          do: no_basis("activity", a["key"], a["name"])

    purposes ++ activities
  end

  defp no_basis(what, key, name) do
    finding(
      "missing_legal_basis",
      "medium",
      name,
      "Nobody picked a legal basis for the #{what} #{name} (GDPR Art 6).",
      "Pick it with legal_settings.update (legal_bases.#{key}), then render again."
    )
  end

  defp finding(
         kind,
         severity,
         item,
         message,
         fix \\ "Render the document again (legal_documents.render), or change the text if it was written by hand."
       ),
       do: %{
         kind: kind,
         severity: severity,
         item: item,
         message: message,
         fix: fix,
         quote: nil,
         source: "facts"
       }
end
