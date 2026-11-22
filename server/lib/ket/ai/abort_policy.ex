defmodule Ket.AI.AbortPolicy do
  @moduledoc """
  Client-abort behaviour (OD-61, 04 §3.6): what the relay does when the app's client disconnects mid-stream.
  `cancel` closes the upstream connection (usage estimated); `drain` keeps reading to upstream EOF (exact usage).

  A stored policy is `:cancel`, `:drain` or `%{when: "<KEX>"}`: a KEX boolean (`Ket.Flags.Expr` with the
  variable schema `vars/0`) evaluated at abort time, `true` → drain. It is an Ecto type over a text column
  (`"cancel"`, `"drain"` or the JSON `{"when":"…"}`); `compile/1` turns it into the hot-path form the snapshot
  keeps (the KIR loaded once).

  Resolution (`resolve/2`), first set wins: the per-request value (script effect `ai.set_abort_behavior`, see
  `effect/1`, or the `ket-on-client-abort` header from an `sk` key), then the model's policy, then `cancel`.
  """
  use Ecto.Type

  require Logger
  alias Ket.Error
  alias Ket.Flags.{Expr, KIR}
  alias Ket.Flags.KIR.Eval

  @type t :: :cancel | :drain | %{when: String.t()}
  @type compiled :: :cancel | :drain | {:when, term()}

  # 04 §3.6: what routing rules see (§7.2, as far as the proxy has it today) plus the stream's progress
  @vars %{
    "request.model" => :string,
    "request.format" => :string,
    "request.stream" => :bool,
    "request.est_input_tokens" => :number,
    "request.messages_length" => :number,
    "request.has_tools" => :bool,
    "request.properties.*" => :dyn,
    "client" => :string,
    "key.id" => :string,
    "key.kind" => :string,
    "provider.slug" => :string,
    "provider.api_type" => :string,
    "upstream_model" => :string,
    "stream.elapsed_ms" => :number,
    "stream.output_tokens_est" => :number
  }

  @doc "The variables an `on_client_abort.when` expression may read, with their types."
  @spec vars() :: %{String.t() => atom()}
  def vars, do: @vars

  @doc """
  Validates a policy from an Op input or a stored row: `"cancel"`, `"drain"` (or the atoms), or `%{when: src}`
  (string or atom key) whose source compiles to a local KEX boolean.
  """
  @spec parse(term()) :: {:ok, t()} | {:error, Error.t()}
  def parse(v) when v in [:cancel, "cancel"], do: {:ok, :cancel}
  def parse(v) when v in [:drain, "drain"], do: {:ok, :drain}
  def parse(%{"when" => src} = m) when map_size(m) == 1, do: parse(%{when: src})

  def parse(%{when: src} = m) when is_binary(src) and map_size(m) == 1 do
    case compile_src(src) do
      {:ok, _} ->
        {:ok, %{when: src}}

      {:error, e} ->
        {:error,
         Error.new(:invalid_input, "on_client_abort.when: #{e.message}", %{
           errors: [%{path: "on_client_abort.when", message: e.message, line: e.line, col: e.col}]
         })}
    end
  end

  def parse(_),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "on_client_abort is \"cancel\", \"drain\" or {\"when\": \"<KEX>\"}"
       )}

  @doc "The hot-path form: the `when` source compiled and its KIR loaded (a broken stored source → `:cancel`)."
  @spec compile(t()) :: compiled()
  def compile(%{when: src}) do
    case compile_src(src) do
      {:ok, kir} ->
        {:when, kir}

      {:error, e} ->
        Logger.warning("on_client_abort.when no longer compiles (#{e.message}); using cancel")
        :cancel
    end
  end

  def compile(p) when p in [:cancel, :drain], do: p

  defp compile_src(src) do
    with {:ok, %{kir: kir, regex: regex, locality: :local}} <- Expr.compile(src, vars: @vars),
         {:ok, loaded} <- KIR.load(kir, %{"regex" => regex}) do
      {:ok, loaded}
    else
      {:ok, %{locality: :server}} ->
        {:error, %{line: 1, col: 1, message: "only local data can be read"}}

      {:error, %{} = e} ->
        {:error, e}

      {:error, msg} ->
        {:error, %{line: 1, col: 1, message: msg}}
    end
  end

  @doc """
  The action for one abort: `request` (`:cancel`, `:drain` or nil) wins over the model's compiled policy;
  a `when` expression is evaluated against `vars_fun.()` (built only then), and an evaluation error cancels.
  """
  @spec decide(:cancel | :drain | nil, compiled() | nil, (-> map())) :: :cancel | :drain
  def decide(request, _model, _vars_fun) when request in [:cancel, :drain], do: request

  def decide(_, {:when, kir}, vars_fun) do
    case Eval.eval_condition(kir, vars_fun.()) do
      {:ok, true} -> :drain
      _ -> :cancel
    end
  end

  def decide(_, model, _) when model in [:cancel, :drain], do: model
  def decide(_, _, _), do: :cancel

  @doc """
  The per-request value of the script effect `ai.set_abort_behavior` (`ctx.setAbortBehavior(...)`, 04 §16) in
  its wire shape, or of the `ket-on-client-abort` header: `:cancel`, `:drain`, or `nil` (anything else).
  """
  @spec effect(term()) :: :cancel | :drain | nil
  def effect(%{"t" => "ai.set_abort_behavior", "v" => v}), do: effect(v)
  def effect("cancel"), do: :cancel
  def effect("drain"), do: :drain
  def effect(_), do: nil

  @doc "The JSON form for Op outputs: `\"cancel\"`, `\"drain\"` or `%{when: src}`."
  @spec view(t() | nil) :: String.t() | map() | nil
  def view(p) when is_atom(p) and p != nil, do: Atom.to_string(p)
  def view(p), do: p

  @doc "A compiled policy for Op outputs that only see the snapshot: `:cancel`, `:drain` or `:when` (a KEX policy)."
  @spec label(compiled() | nil) :: :cancel | :drain | :when | nil
  def label({:when, _}), do: :when
  def label(p), do: p

  # --- Ecto.Type (text column) -------------------------------------------------------------------------------------

  @impl true
  def type, do: :string

  @impl true
  def cast(v) do
    case parse(v) do
      {:ok, p} -> {:ok, p}
      {:error, _} -> :error
    end
  end

  @impl true
  def load("cancel"), do: {:ok, :cancel}
  def load("drain"), do: {:ok, :drain}

  def load(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, %{"when" => src}} when is_binary(src) -> {:ok, %{when: src}}
      _ -> :error
    end
  end

  def load(_), do: :error

  @impl true
  def dump(p) when p in [:cancel, :drain], do: {:ok, Atom.to_string(p)}
  def dump(%{when: src}) when is_binary(src), do: {:ok, JSON.encode!(%{"when" => src})}
  def dump(_), do: :error
end
