defmodule Ket.Fixtures.KPK do
  @moduledoc """
  KPK v1 test encoder (02 §4) and realistic batch generators, shared by ExUnit and
  `bench/wire_decode.exs`.

  An event is a map:

      %{event: "$pageview", ts: epoch_ms, anonymous_id: "…" | nil, app_user_id: "…" | nil,
        session_id: <<_::128>> | nil, context: map | nil, consent: 0x4001,
        uuid: <<_::128>> | nil, properties: map, set: map | nil, set_once: map | nil,
        unset: [key] | nil, groups: [{type, key}] | nil}

  Values are `nil`, booleans, integers, floats, strings, lists, maps, `DateTime`s (ms precision)
  and `{:uuid, <<_::128>>}`. This is not the reference encoder (roadmap #19): it builds one schema
  per (name, key set, types), inlines strings over 256 bytes (so repeated element chains stay in STRINGS), and puts `nil` properties and
  properties past the 64th into `extra`.
  """
  use Boundary, deps: [], exports: []

  import Bitwise

  @batch_id <<0x01, 0x9A, 0xA0, 0xF1, 0x2C, 0x3D, 0x7A, 0x11, 0x9B, 0x22, 0x33, 0x44, 0x55, 0x66,
              0x77, 0x88>>
  @codecs %{none: 0, deflate: 1, gzip: 2, zstd: 3}
  @inline_over 256

  def batch_id, do: @batch_id

  @doc "A frame (02 §4.3). Options: `:codec` (#{inspect(Map.keys(@codecs))}), `:batch_id`, `:sent_at`, `:count`, `:identity`."
  def frame(events, opts \\ []) do
    body = body(events, Keyword.get(opts, :identity, []))
    codec = Keyword.get(opts, :codec, :none)

    data =
      case codec do
        :none -> body
        :deflate -> :zlib.zip(body)
        :gzip -> :zlib.gzip(body)
        :zstd -> IO.iodata_to_binary(:zstd.compress(body))
      end

    header(byte_size(body), Keyword.put_new(opts, :count, length(events))) <> data
  end

  @doc "A frame header with codec `none` (or `opts[:codec]`) and no flags."
  def header(body_len, opts) do
    codec = Map.fetch!(@codecs, Keyword.get(opts, :codec, :none))
    batch_id = Keyword.get(opts, :batch_id, @batch_id)
    sent_at = Keyword.get(opts, :sent_at, 1_795_168_805_250)

    <<"KPK", 1, codec, 0, Keyword.fetch!(opts, :count)::little-16, batch_id::binary-16,
      sent_at::little-64, body_len::little-32>>
  end

  @doc "The uncompressed body (02 §4.4); `identity` is the `0x81 IDENTITY` section as `[{app_user_id, token}]`."
  def body(events, identity \\ []) do
    base_ts = events |> Enum.map(& &1.ts) |> Enum.min()
    tables = %{str: {%{}, []}, uuid: {%{}, []}, ctx: {%{}, []}, schema: {%{}, []}}
    {records, st} = Enum.map_reduce(events, Map.put(tables, :base_ts, base_ts), &event/2)

    {ids, st} =
      Enum.map_reduce(identity, st, fn {user, token}, st ->
        {i, st} = str(st, user)
        {[uvarint(i), uvarint(byte_size(token)), token], st}
      end)

    IO.iodata_to_binary([
      <<base_ts::little-64>>,
      section(0x01, table(st.str, &[uvarint(byte_size(&1)), &1])),
      if(uuids?(st), do: section(0x02, table(st.uuid, & &1)), else: []),
      if(map_size(elem(st.ctx, 0)) > 0, do: section(0x03, table(st.ctx, & &1)), else: []),
      section(0x04, table(st.schema, & &1)),
      section(0x05, [uvarint(length(records)), records]),
      if(identity != [], do: section(0x81, [uvarint(length(ids)), ids]), else: [])
    ])
  end

  defp uuids?(st), do: map_size(elem(st.uuid, 0)) > 0

  defp event(e, st) do
    {typed, extra} =
      e |> Map.get(:properties, %{}) |> Enum.sort() |> Enum.split_with(&(elem(&1, 1) != nil))

    {typed, spill} = Enum.split(typed, 64)
    fields = Enum.map(typed, fn {k, v} -> {k, field_type(v)} end)

    {schema, st} =
      intern(st, :schema, {e.event, fields}, fn _, st ->
        {name, st} = str(st, e.event)

        {keys, st} =
          Enum.map_reduce(fields, st, fn {k, t}, st ->
            {i, st} = str(st, k)
            {[uvarint(i), t], st}
          end)

        {[uvarint(name), uvarint(length(fields)), keys], st}
      end)

    {anon, st} = opt_ref(st, :str, e[:anonymous_id])
    {app_user, st} = opt_ref(st, :str, e[:app_user_id])
    {session, st} = opt_ref(st, :uuid, e[:session_id])

    {context, st} =
      case e[:context] do
        nil -> {0, st}
        c -> st |> intern(:ctx, c, &map/2) |> then(fn {i, st} -> {i + 1, st} end)
      end

    {uuid, st} =
      case e[:uuid] do
        nil ->
          {[], st}

        u ->
          {i, st} = intern(st, :uuid, u)
          {uvarint(i), st}
      end

    {values, st} = Enum.map_reduce(typed, st, fn {_, v}, st -> typed(v, st) end)
    {extra_bytes, st} = if spill ++ extra == [], do: {[], st}, else: map(spill ++ extra, st)
    {set, st} = if e[:set], do: map(e.set, st), else: {[], st}
    {set_once, st} = if e[:set_once], do: map(e.set_once, st), else: {[], st}

    {unset, st} =
      list(st, e[:unset], fn key, st ->
        {k, st} = str(st, key)
        {uvarint(k), st}
      end)

    {groups, st} =
      list(st, e[:groups], fn {type, key}, st ->
        {t, st} = str(st, type)
        {k, st} = str(st, key)
        {[uvarint(t), uvarint(k)], st}
      end)

    head =
      flag(e[:uuid], 0) ||| flag(extra_bytes != [], 1) ||| flag(e[:set], 2) |||
        flag(e[:set_once], 3) ||| flag(e[:unset], 4) ||| flag(e[:groups], 5)

    {[
       head,
       uvarint(schema),
       uvarint(e.ts - st.base_ts),
       uvarint(anon),
       uvarint(app_user),
       uvarint(session),
       uvarint(context),
       <<Map.get(e, :consent, 0x4001)::little-16>>,
       uuid,
       presence(length(fields)),
       values,
       extra_bytes,
       set,
       set_once,
       unset,
       groups
     ], st}
  end

  defp flag(v, _bit) when v in [nil, false], do: 0
  defp flag(_, bit), do: 1 <<< bit

  defp presence(nf) do
    for i <- 0..(div(nf + 7, 8) - 1)//1, into: <<>>, do: <<(1 <<< min(nf - 8 * i, 8)) - 1>>
  end

  defp list(st, nil, _), do: {[], st}

  defp list(st, items, fun) do
    {encoded, st} = Enum.map_reduce(items, st, fun)
    {[uvarint(length(items)), encoded], st}
  end

  defp map(entries, st) do
    {encoded, st} =
      Enum.map_reduce(entries, st, fn {k, v}, st ->
        {i, st} = str(st, k)
        {value, st} = tagged(v, st)
        {[uvarint(i), value], st}
      end)

    {[uvarint(Enum.count(entries)), encoded], st}
  end

  defp field_type(v) when is_boolean(v), do: 0x10
  defp field_type(v), do: tag(v)

  defp tag(nil), do: 0x00
  defp tag(false), do: 0x01
  defp tag(true), do: 0x02
  defp tag(i) when is_integer(i), do: 0x03
  defp tag(f) when is_float(f), do: 0x04
  defp tag(s) when is_binary(s) and byte_size(s) > @inline_over, do: 0x06
  defp tag(s) when is_binary(s), do: 0x05
  defp tag(l) when is_list(l), do: 0x07
  defp tag(%DateTime{}), do: 0x09
  defp tag({:uuid, _}), do: 0x0A
  defp tag(m) when is_map(m), do: 0x08

  defp tagged(v, st) do
    {p, st} = payload(v, st)
    {[tag(v), p], st}
  end

  defp typed(v, st) when is_boolean(v), do: {if(v, do: 1, else: 0), st}
  defp typed(v, st), do: payload(v, st)

  defp payload(v, st) when v in [nil, false, true], do: {[], st}
  defp payload(i, st) when is_integer(i), do: {svarint(i), st}
  defp payload(f, st) when is_float(f), do: {<<f::little-float-64>>, st}

  defp payload(s, st) when is_binary(s) and byte_size(s) > @inline_over,
    do: {[uvarint(byte_size(s)), s], st}

  defp payload(s, st) when is_binary(s) do
    {i, st} = str(st, s)
    {uvarint(i), st}
  end

  defp payload(l, st) when is_list(l) do
    {items, st} = Enum.map_reduce(l, st, &tagged/2)
    {[uvarint(length(l)), items], st}
  end

  defp payload(%DateTime{} = d, st),
    do: {svarint(DateTime.to_unix(d, :millisecond) - st.base_ts), st}

  defp payload({:uuid, u}, st) do
    {i, st} = intern(st, :uuid, u)
    {uvarint(i), st}
  end

  defp payload(m, st) when is_map(m), do: map(m, st)

  defp str(st, s), do: intern(st, :str, s)

  defp opt_ref(st, _, nil), do: {0, st}

  defp opt_ref(st, kind, v) do
    {i, st} = intern(st, kind, v)
    {i + 1, st}
  end

  # Tables are {key => index, [payload] newest first}; `encode` builds a payload on first use.
  defp intern(st, kind, key, encode \\ &{&1, &2}) do
    case st |> Map.fetch!(kind) |> elem(0) do
      %{^key => i} ->
        {i, st}

      _ ->
        {payload, st} = encode.(key, st)
        {index, list} = Map.fetch!(st, kind)
        i = map_size(index)
        {i, Map.put(st, kind, {Map.put(index, key, i), [payload | list]})}
    end
  end

  defp table({index, list}, fun),
    do: [uvarint(map_size(index)), list |> Enum.reverse() |> Enum.map(fun)]

  defp section(type, payload), do: [type, uvarint(IO.iodata_length(payload)), payload]

  def uvarint(n) when n < 0x80, do: <<n>>
  def uvarint(n), do: <<1::1, n &&& 0x7F::7, uvarint(n >>> 7)::binary>>

  def svarint(n), do: uvarint(bxor(n <<< 1, n >>> 63))

  @doc "The JSON projection (02 §4.5) of a value, as `:json.decode/1` returns it."
  def json(nil), do: :null
  def json(%DateTime{} = d), do: DateTime.to_iso8601(d)
  def json({:uuid, u}), do: uuid_string(u)
  def json(l) when is_list(l), do: Enum.map(l, &json/1)
  def json(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, json(v)} end)
  def json(v), do: v

  def uuid_string(<<a::32, b::16, c::16, d::16, e::48>>) do
    [<<a::32>>, <<b::16>>, <<c::16>>, <<d::16>>, <<e::48>>]
    |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end

  @session <<0x01, 0x9A, 0xA0, 0xF1, 0x2C, 0x3D, 0x7E, 0x4F, 0x8A, 0x5B, 0x6C, 0x7D, 0x8E, 0x9F,
             0xA0, 0xB1>>
  @context %{
    "$os" => "Mac OS X",
    "$os_version" => "15.1.0",
    "$browser" => "Chrome",
    "$browser_version" => 131,
    "$device_type" => "Desktop",
    "$screen_width" => 1728,
    "$screen_height" => 1117,
    "$viewport_width" => 1440,
    "$viewport_height" => 900,
    "$lib" => "web",
    "$lib_version" => "1.0.0",
    "$timezone" => "Europe/Rome"
  }
  @pages [
    {"/", "Ket: product analytics you host"},
    {"/pricing", "Pricing | Ket"},
    {"/docs/quickstart", "Quickstart | Ket docs"},
    {"/docs/sdk/js", "JavaScript SDK | Ket docs"},
    {"/blog/kpk-wire-format", "Designing a packed wire format | Ket blog"},
    {"/signup", "Create your account | Ket"},
    {"/changelog", "Changelog | Ket"},
    {"/dashboard/insights", "Insights | Ket"}
  ]
  @targets [
    {"button", "Start free", "btn btn-primary"},
    {"a", "Docs", "nav-link"},
    {"button", "Copy", "copy-btn"},
    {"a", "Pricing", "nav-link"},
    {"button", "Subscribe", "btn btn-secondary"}
  ]

  @doc """
  A single-session, single-device web batch like 02 §4.12's: pageviews, autocapture clicks with
  element chains, page leaves, web vitals, custom events and one `$identify`; 12-key context.
  Deterministic for a given `seed`.
  """
  def web_events(n, seed \\ 1) do
    st = %{
      rand: :rand.seed_s(:exsss, {seed, 7, 11}),
      ts: 1_795_168_800_000,
      page: hd(@pages),
      user: nil
    }

    identify_at = div(n * 3, 5)

    {events, _} =
      Enum.map_reduce(0..(n - 1)//1, st, fn i, st ->
        {gap, st} = uniform(st, 15_000)
        st = %{st | ts: st.ts + 200 + gap}

        {e, st} =
          if i == identify_at and n > 1, do: identify(st), else: random_event(st)

        e =
          Map.merge(
            %{
              ts: st.ts,
              anonymous_id: "019aa0f1-2c3d-7e4f-8a5b-6c7d8e9fa0b1",
              app_user_id: st.user,
              session_id: @session,
              context: @context,
              consent: 0x4001
            },
            e
          )

        {e, st}
      end)

    events
  end

  @doc "1000 web events padded to a body just under the 4 MiB limit (the max-size frame)."
  def max_size_events(seed \\ 1) do
    pad = String.duplicate("lorem ipsum ", 340)
    Enum.map(web_events(1000, seed), &put_in(&1, [:properties, "$payload"], pad))
  end

  defp identify(st) do
    st = %{st | user: "user_4821"}

    {%{
       event: "$identify",
       app_user_id: st.user,
       properties: %{"$current_url" => url(st.page)},
       set: %{"email" => "ada@example.com", "plan" => "pro", "seats" => 5},
       set_once: %{"first_seen" => DateTime.from_unix!(st.ts - 86_400_000, :millisecond)}
     }, st}
  end

  defp random_event(st) do
    {roll, st} = uniform(st, 100)
    {path, title} = st.page

    cond do
      roll <= 35 ->
        {page, st} = pick(st, @pages)

        {%{
           event: "$pageview",
           properties: %{
             "$current_url" => url(page),
             "$host" => "ket.dev",
             "$pathname" => elem(page, 0),
             "$title" => elem(page, 1),
             "$referrer" => url(st.page),
             "$referring_domain" => "ket.dev"
           }
         }, %{st | page: page}}

      roll <= 65 ->
        {{tag, text, classes}, st} = pick(st, @targets)

        {%{
           event: "$autocapture",
           properties: %{
             "$event_type" => "click",
             "$el_text" => text,
             "$elements_chain" =>
               ~s|#{tag}.#{String.replace(classes, " ", ".")}:nth-child(#{byte_size(text)})nth-of-type="1"attr__class="#{classes}";| <>
                 "div.hero-actions:nth-child(2);section.hero;main#content;body",
             "$current_url" => url(st.page),
             "$pathname" => path
           }
         }, st}

      roll <= 75 ->
        {duration, st} = uniform(st, 120_000)
        {scroll, st} = uniform(st, 100)

        {%{
           event: "$pageleave",
           properties: %{
             "$current_url" => url(st.page),
             "$prev_pageview_duration" => duration / 1000,
             "$prev_pageview_max_scroll_percentage" => scroll / 100,
             "$title" => title
           }
         }, st}

      roll <= 85 ->
        {lcp, st} = uniform(st, 4000)
        {cls, st} = uniform(st, 300)
        {inp, st} = uniform(st, 500)

        {%{
           event: "$web_vitals",
           properties: %{
             "$current_url" => url(st.page),
             "$web_vitals_LCP_value" => lcp + 0.5,
             "$web_vitals_CLS_value" => cls / 1000,
             "$web_vitals_INP_value" => inp
           }
         }, st}

      roll <= 93 ->
        {plan, st} = pick(st, ["free", "pro", "team"])
        {seats, st} = uniform(st, 20)

        {%{
           event: "signup_clicked",
           properties: %{"plan" => plan, "seats" => seats, "source" => "pricing_table"}
         }, st}

      true ->
        {qty, st} = uniform(st, 3)

        {%{
           event: "add_to_cart",
           properties: %{
             "sku" => "KET-SELFHOST-#{qty}",
             "price" => 49.0 * qty,
             "qty" => qty,
             "tags" => ["self-host", "annual"],
             "trial" => qty == 1
           }
         }, st}
    end
  end

  defp url({path, _}), do: "https://ket.dev" <> path

  defp uniform(st, n) do
    {x, rand} = :rand.uniform_s(n, st.rand)
    {x, %{st | rand: rand}}
  end

  defp pick(st, list) do
    {i, st} = uniform(st, length(list))
    {Enum.at(list, i - 1), st}
  end
end
