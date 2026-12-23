defmodule Ket.Otel.Forward.Rule do
  @moduledoc """
  A forward rule (`forward_rules`, `fwr_`, 21 §5.2): what one destination install receives of an environment's
  telemetry. `parse/1` validates a definition (a stored rule, a draft of `forward_rules.preview`), `compile/2` turns
  one into the form `Ket.Otel.Forward.Pipeline` runs.

    * `signals`: `traces`, `logs`, `metrics` (default all three); a Ket peer also takes `events` (the environment's
      analytics events) and `alerts` (its incidents, firing and resolved, 21 §9.4)
    * `filter`: KEX over `vars/0`; empty matches everything
    * `sample_pct` (0..100) by trace id (events: by user), with `keep_errors` (error spans, log records from ERROR on)
    * `include_pulled`: also items an integration pulled (21 §4.2) or a peer pushed, not only received ones
    * `pii`: `{"mode": "env_policy" | "raw" | "env_policy_plus", "keys": [{"key": glob, "action": "mask" | "hash" |
      "drop"}]}` (`keys` with `env_policy_plus`; events and alerts have no raw form)
    * `attributes`: ordered `{"op": "drop" | "keep_only", "keys": [glob]}`, `{"op": "rename", "from", "to"}`, `{"op":
      "set", "key", "value"}`, each with `on`: `attributes` (default: the span's, record's or point's) or `resource`
    * `batch`: `max_items`, `max_bytes`, `max_delay_ms`, `compression` (null: the install's own setting)
  """
  use Ket.ID.Schema, prefix: "fwr"

  alias Ket.Error
  alias Ket.Flags.{Expr, KIR}

  @type t :: %__MODULE__{}

  @telemetry ~w(traces logs metrics)
  @signals @telemetry ++ ~w(events alerts)
  @modes ~w(env_policy raw env_policy_plus)
  @actions ~w(mask hash drop)
  @targets ~w(attributes resource)
  @batch %{
    "max_items" => {512, 1, 10_000},
    "max_bytes" => {1_048_576, 1_024, 8_388_608},
    "max_delay_ms" => {1_000, 0, 30_000}
  }
  @compressions ~w(gzip none)
  # structural bounds: they keep one rule cheap to run per item
  @max_ops 50
  @max_keys 50
  @max_key 256
  @max_value 4096

  @vars %{
    "signal" => :string,
    "service" => :string,
    "name" => :string,
    "kind" => :string,
    "status" => :string,
    "duration_ms" => :number,
    "severity" => :number,
    "severity_text" => :string,
    "body" => :string,
    "trace_id" => :string,
    "sampled" => :bool,
    "source" => :string,
    "user" => :string,
    "resource.*" => :dyn,
    "attrs.*" => :dyn,
    "metric.kind" => :string,
    "metric.unit" => :string
  }

  schema "forward_rules" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :destination_id, Ket.ID.Type, prefix: "int"
    field :position, :integer
    field :name, :string
    field :enabled, :boolean, default: true
    field :signals, Ket.Types.JSON, default: []
    field :filter, :string
    field :sample_pct, :float, default: 100.0
    field :keep_errors, :boolean, default: true
    field :include_pulled, :boolean, default: false
    field :pii, Ket.Types.JSON, default: %{}
    field :attributes, Ket.Types.JSON, default: []
    field :batch, Ket.Types.JSON, default: %{}
    field :last_error, :string
    field :last_error_at, :utc_datetime_usec
    field :created_by, :string
    timestamps()
  end

  @definition ~w(name enabled signals filter sample_pct keep_errors include_pulled pii attributes batch)a

  @doc "The fields a caller sets."
  def fields, do: @definition

  @doc "What a rule may forward."
  def signals, do: @signals

  @doc "The filter's variables (KEX custom schema)."
  def vars, do: @vars

  @doc "The batch bounds: `%{key => {default, min, max}}`."
  def batch_bounds, do: @batch

  @doc "The stored definition of a rule, string keys (what `parse/1` takes)."
  @spec definition(t()) :: map()
  def definition(r), do: Map.new(@definition, &{Atom.to_string(&1), Map.get(r, &1)})

  @doc "Validates a definition (string keys): the rule's fields with their defaults, or `invalid_input`."
  @spec parse(map()) :: {:ok, map()} | {:error, Error.t()}
  def parse(d) do
    with {:ok, name} <- name(d["name"]),
         {:ok, signals} <- signals(d["signals"]),
         {:ok, filter} <- filter(d["filter"]),
         {:ok, pct} <- pct(d["sample_pct"], signals),
         {:ok, pii} <- pii(d["pii"]),
         :ok <- raw_ok(pii, signals),
         {:ok, ops} <- ops(d["attributes"]),
         {:ok, batch} <- batch(d["batch"]) do
      {:ok,
       %{
         name: name,
         enabled: d["enabled"] != false,
         signals: signals,
         filter: filter,
         sample_pct: pct,
         keep_errors: d["keep_errors"] != false,
         include_pulled: d["include_pulled"] == true,
         pii: pii,
         attributes: ops,
         batch: batch
       }}
    end
  end

  defp name(n) when is_binary(n) and byte_size(n) in 1..200, do: {:ok, n}
  defp name(_), do: error("name", "is 1 to 200 bytes")

  defp signals(nil), do: {:ok, @telemetry}

  defp signals([_ | _] = l) do
    case Enum.reject(l, &(&1 in @signals)) do
      [] -> {:ok, Enum.filter(@signals, &(&1 in l))}
      _ -> error("signals", "holds #{Enum.join(@signals, ", ")}")
    end
  end

  defp signals(_), do: error("signals", "is a non-empty list of #{Enum.join(@signals, ", ")}")

  defp filter(f) when f in [nil, ""], do: {:ok, nil}

  defp filter(f) when is_binary(f) do
    if String.trim(f) == "",
      do: {:ok, nil},
      else: with({:ok, _kir} <- compile_filter(f), do: {:ok, f})
  end

  defp filter(_), do: error("filter", "is a KEX string")

  defp pct(nil, _signals), do: {:ok, 100.0}

  defp pct(n, signals) when is_number(n) and n >= 0 and n <= 100 do
    whole = Enum.filter(signals, &(&1 in ~w(metrics alerts)))

    if n < 100 and whole != [],
      do:
        error(
          "sample_pct",
          "cannot be under 100 on a rule with #{Enum.join(whole, " or ")}: they are not sampled. Give the other signals their own rule"
        ),
      else: {:ok, n * 1.0}
  end

  defp pct(_, _), do: error("sample_pct", "is a number from 0 to 100")

  # Ket keeps events and incidents only as the policy left them
  defp raw_ok(%{"mode" => "raw"}, signals) do
    case Enum.filter(signals, &(&1 in ~w(events alerts))) do
      [] ->
        :ok

      l ->
        error(
          "pii.mode",
          "raw is for traces, logs and metrics: #{Enum.join(l, " and ")} leave with the environment's PII policy applied. Give them their own rule with env_policy"
        )
    end
  end

  defp raw_ok(_pii, _signals), do: :ok

  defp pii(nil), do: {:ok, %{"mode" => "env_policy"}}

  defp pii(%{} = p) do
    mode = p["mode"] || "env_policy"
    keys = p["keys"] || []

    if mode in @modes,
      do: with(:ok <- pii_keys(mode, keys), do: {:ok, pii(mode, keys)}),
      else: error("pii.mode", "is one of #{Enum.join(@modes, ", ")}")
  end

  defp pii(_), do: error("pii", "is an object with a mode")

  defp pii("env_policy_plus", keys),
    do: %{"mode" => "env_policy_plus", "keys" => Enum.map(keys, &Map.take(&1, ["key", "action"]))}

  defp pii(mode, _keys), do: %{"mode" => mode}

  defp pii_keys("env_policy_plus", [_ | _] = keys) when length(keys) <= @max_keys do
    if Enum.all?(keys, &(is_map(&1) and glob?(&1["key"]) and &1["action"] in @actions)),
      do: :ok,
      else: error("pii.keys", "each has a key (a glob) and an action: mask, hash or drop")
  end

  defp pii_keys("env_policy_plus", _),
    do: error("pii.keys", "is a list of 1 to #{@max_keys} {key, action} with env_policy_plus")

  defp pii_keys(_mode, []), do: :ok
  defp pii_keys(_mode, _), do: error("pii.keys", "needs mode env_policy_plus")

  defp ops(nil), do: {:ok, []}

  defp ops(l) when is_list(l) and length(l) <= @max_ops do
    l
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {o, i}, {:ok, acc} ->
      case op(o) do
        {:ok, o} -> {:cont, {:ok, [o | acc]}}
        {:error, msg} -> {:halt, error("attributes[#{i}]", msg)}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp ops(_), do: error("attributes", "is a list of at most #{@max_ops} operations")

  defp op(%{} = o) do
    on = o["on"] || "attributes"

    if on in @targets,
      do: with({:ok, op} <- op(o["op"], o), do: {:ok, Map.put(op, "on", on)}),
      else: {:error, "on is attributes or resource"}
  end

  defp op(_), do: {:error, "is an object with an op"}

  defp op(name, %{"keys" => [_ | _] = keys})
       when name in ["drop", "keep_only"] and length(keys) <= @max_keys do
    if Enum.all?(keys, &glob?/1),
      do: {:ok, %{"op" => name, "keys" => keys}},
      else: {:error, "keys are globs of 1 to #{@max_key} bytes"}
  end

  defp op(name, _) when name in ["drop", "keep_only"],
    do: {:error, "#{name} needs keys: 1 to #{@max_keys} globs"}

  defp op("rename", %{"from" => from, "to" => to}) do
    if key?(from) and key?(to),
      do: {:ok, %{"op" => "rename", "from" => from, "to" => to}},
      else: {:error, "rename takes from and to: keys of 1 to #{@max_key} bytes"}
  end

  defp op("rename", _), do: {:error, "rename needs from and to"}

  defp op("set", %{"key" => key, "value" => v}) do
    if key?(key) and value?(v),
      do: {:ok, %{"op" => "set", "key" => key, "value" => v}},
      else:
        {:error, "set takes a key and a string (up to #{@max_value} bytes), number or boolean"}
  end

  defp op("set", _), do: {:error, "set needs key and value"}
  defp op(_, _), do: {:error, "op is drop, keep_only, rename or set"}

  defp value?(v),
    do: is_number(v) or is_boolean(v) or (is_binary(v) and byte_size(v) <= @max_value)

  defp key?(k), do: is_binary(k) and byte_size(k) in 1..@max_key
  defp glob?(g), do: key?(g)

  defp batch(nil), do: batch(%{})

  defp batch(%{} = b) do
    numbers =
      Enum.reduce_while(@batch, {:ok, %{}}, fn {k, {default, lo, hi}}, {:ok, acc} ->
        case Map.get(b, k) || default do
          n when is_integer(n) and n >= lo and n <= hi -> {:cont, {:ok, Map.put(acc, k, n)}}
          _ -> {:halt, error("batch.#{k}", "is an integer from #{lo} to #{hi}")}
        end
      end)

    with {:ok, numbers} <- numbers do
      if b["compression"] in [nil | @compressions],
        do: {:ok, Map.put(numbers, "compression", b["compression"])},
        else: error("batch.compression", "is gzip, none or null (the integration's setting)")
    end
  end

  defp batch(_), do: error("batch", "is an object")

  defp error(field, msg),
    do: {:error, Error.new(:invalid_input, "#{field} #{msg}", %{field: field})}

  # --- the compiled form ------------------------------------------------------------------------------------------

  @doc """
  A definition (`parse/1` output or a stored rule) ready to run: globs split, the filter loaded. A filter that no
  longer compiles (a language change) matches nothing.
  """
  @spec compile(map()) :: map()
  def compile(r) do
    kir =
      with f when is_binary(f) <- r.filter,
           {:ok, kir} <- compile_filter(f) do
        kir
      else
        nil -> true
        {:error, _} -> false
      end

    %{
      id: Map.get(r, :id),
      name: r.name,
      signals: r.signals,
      filter: kir,
      sample_pct: r.sample_pct,
      keep_errors: r.keep_errors,
      include_pulled: r.include_pulled,
      raw?: r.pii["mode"] == "raw",
      pii: for(%{"key" => k, "action" => a} <- r.pii["keys"] || [], do: {glob(k), a}),
      attributes: Enum.map(r.attributes, &compile_op/1),
      batch: r.batch
    }
  end

  defp compile_op(%{"op" => op, "keys" => keys, "on" => on}) when op in ["drop", "keep_only"],
    do: {String.to_existing_atom(op), target(on), Enum.map(keys, &glob/1)}

  defp compile_op(%{"op" => "rename", "from" => from, "to" => to, "on" => on}),
    do: {:rename, target(on), from, to}

  defp compile_op(%{"op" => "set", "key" => k, "value" => v, "on" => on}),
    do: {:set, target(on), k, v}

  defp target("resource"), do: :resource
  defp target(_), do: :attrs

  @doc "A filter expression ready for `Ket.Otel.Forward.Item.vars/1`, or why it is not one (also a pull's filter)."
  @spec compile_filter(String.t()) :: {:ok, term()} | {:error, Error.t()}
  def compile_filter(src) do
    case Expr.compile(src, vars: @vars) do
      {:ok, %{locality: :server}} ->
        error("filter", "cannot use cohorts or other server lookups")

      {:ok, c} ->
        case KIR.load(flat(c.kir), %{"regex" => c.regex}) do
          {:ok, kir} -> {:ok, kir}
          {:error, msg} -> error("filter", msg)
        end

      {:error, %{line: l, col: c, message: m, hint: h}} ->
        {:error,
         Error.new(:invalid_input, "filter: #{l}:#{c}: #{m}", %{
           field: "filter",
           line: l,
           col: c,
           hint: h
         })}
    end
  end

  # attribute keys hold dots: `attrs.http.route` reads the key `http.route`, not a map `http`
  defp flat([op, path]) when op in ["v", "has"] do
    segs = if is_binary(path), do: String.split(path, "."), else: path

    case segs do
      [root, _ | _] when root in ["attrs", "resource"] ->
        [op, [root, segs |> tl() |> Enum.join(".")]]

      _ ->
        [op, path]
    end
  end

  defp flat(l) when is_list(l), do: Enum.map(l, &flat/1)
  defp flat(v), do: v

  # --- globs --------------------------------------------------------------------------------------------------------

  # `*` is any run of characters. Matched piece by piece, so no pattern backtracks
  defp glob(pattern), do: String.split(pattern, "*")

  @doc "Whether `key` matches one of the compiled `globs`."
  @spec match_any?([[String.t()]], String.t()) :: boolean()
  def match_any?(globs, key), do: Enum.any?(globs, &matches?(&1, key))

  @doc "Whether `key` matches a compiled glob."
  @spec matches?([String.t()], String.t()) :: boolean()
  def matches?([exact], key), do: key == exact

  def matches?([first | rest], key) do
    if String.starts_with?(key, first),
      do: rest(rest, binary_part(key, byte_size(first), byte_size(key) - byte_size(first))),
      else: false
  end

  defp rest([last], key), do: String.ends_with?(key, last)
  defp rest(["" | t], key), do: rest(t, key)

  defp rest([piece | t], key) do
    case :binary.match(key, piece) do
      {at, len} -> rest(t, binary_part(key, at + len, byte_size(key) - at - len))
      :nomatch -> false
    end
  end
end
