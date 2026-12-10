defmodule Ket.Query.Ctx do
  @moduledoc """
  Everything a compile or execution needs besides the AST: the tenant, the clock, project defaults and limits.

    * `:env_id` - `env_...` id or UUID string; every compiled statement is scoped to it (bound param `{env:UUID}`)
    * `:now` - the query clock (UTC), fixed per request so both periods of a comparison agree
    * `:timezone` - project timezone (01 §4.9); an AST's `date_range.timezone` overrides it
    * `:database`, `:canon_fn` - the migrated database and `ket_canon` function name (ClickHouse migrator options;
      `canon_fn` defaults to `Ket.Query.canon_fn/0`)
    * `:rollup_tz_ok` - the timezone has whole-hour offsets for the whole range of dates, so hourly rollups can
      answer day-and-longer buckets (set by `Ket.Insights` from ClickHouse; false = raw events)
    * `:test_account_filters` - filters defining the env's test accounts (`exclude_test_accounts` negates them)
    * `:primary_source` - the env's primary analytics source (12 §9.4) an AST without `source` counts: `sdk`,
      `import:<kind>`, `int_...`; nil or `all` = every event (`Ket.Integrations.Imports.primary_source/1`)
    * `:prefer` - `:raw` forces raw events (tests, debugging)
    * `:request_id`, `:op` - go into the ClickHouse `log_comment`
    * `:limits` - see `Ket.Query.Limits`
    * `:group_types` - the project's group types, `%{name => index}` (`Ket.Query.Groups`)
    * `:auto_sample` - automatic sampling above `limits.sampling_threshold` (`Ket.Query.Sampling`), default off
    * `:actor` - set by `Ket.Query.compile_prepared/3`: the counted actor's SQL (nil = canonical user)
  """
  alias Ket.Query.Limits

  defstruct env_id: nil,
            now: nil,
            timezone: "UTC",
            database: "ket",
            canon_fn: nil,
            rollup_tz_ok: false,
            test_account_filters: [],
            primary_source: nil,
            prefer: nil,
            request_id: nil,
            op: "insights.query",
            limits: %{},
            group_types: %{},
            auto_sample: false,
            actor: nil

  @type t :: %__MODULE__{}

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @tz ~r/\A[A-Za-z][A-Za-z0-9_+\-]*(\/[A-Za-z0-9_+\-]+){0,2}\z/

  @doc "Validates and normalizes: env id to a UUID string, defaults filled. Raises nothing; errors are `%Ket.Error{}`."
  @spec new(keyword | map) :: {:ok, t} | {:error, Ket.Error.t()}
  def new(opts) do
    ctx = struct(__MODULE__, opts)
    ctx = %{ctx | canon_fn: ctx.canon_fn || Ket.Query.canon_fn()}

    with {:ok, env} <- env_uuid(ctx.env_id),
         :ok <- ident(ctx.database, "database"),
         :ok <- ident(ctx.canon_fn, "canon_fn"),
         :ok <- timezone(ctx.timezone) do
      {:ok,
       %{
         ctx
         | env_id: env,
           now: ctx.now || DateTime.utc_now(),
           limits: Map.merge(Limits.defaults(), Map.new(ctx.limits))
       }}
    end
  end

  @doc "A timezone name is a bound param, but it is also shape-checked so garbage fails before ClickHouse."
  @spec timezone(term) :: :ok | {:error, Ket.Error.t()}
  def timezone(tz) when is_binary(tz) do
    if Regex.match?(@tz, tz) and byte_size(tz) <= 64,
      do: :ok,
      else: {:error, Ket.Error.new(:invalid_input, "invalid timezone", %{timezone: tz})}
  end

  def timezone(_), do: {:error, Ket.Error.new(:invalid_input, "invalid timezone")}

  defp ident(v, what) do
    if is_binary(v) and Regex.match?(@ident, v),
      do: :ok,
      else: {:error, Ket.Error.new(:invalid_input, "invalid #{what} identifier")}
  end

  defp env_uuid("env_" <> _ = id) do
    case Ket.ID.decode(id, "env") do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> {:error, Ket.Error.new(:invalid_id, "invalid environment id")}
    end
  end

  defp env_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, Ket.Error.new(:invalid_id, "invalid environment id")}
    end
  end

  defp env_uuid(_), do: {:error, Ket.Error.new(:input_required, "env_id is required")}
end
