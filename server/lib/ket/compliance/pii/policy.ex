defmodule Ket.Compliance.PII.Policy do
  @moduledoc """
  An env's compiled PII policy (06 §5.4.2): the action per class and context, the enabled built-in detectors, the
  env's custom regex detectors and the pseudonymization pepper. Built from `environments.settings["pii"]`
  (written by the `pii_rules.update` Op):

      %{"actions" => %{"contact" => %{"event_props" => "hash"}},   # class → context → action, over the defaults
        "disabled" => ["phone"],                                    # built-in detectors that do not run
        "custom" => [%{"name" => "order_ref", "class" => "contact", "pattern" => "ORD-\\\\d{6}"}],
        "skip_flag_props" => false}                                 # scan $flag/$variant too (default: skipped)

  Defaults (the 06 §5.4.2 table): `secret` is redacted everywhere; `contact` is redacted except in feedback
  (`flag_only`) and in the declared person traits of event props (`$email`, `email`, `$phone`, `phone`, kept);
  `identifier` (IPs in text) is redacted except in feedback (`keep`).

  Production environments cannot weaken `secret` (06 §5.2): its actions stay `redact` unless the rule is
  `drop_property` or `drop_event`, and the secret detectors cannot be disabled. A stored rule that breaks this is
  ignored here and refused by the Op (`validate/2`).

  The pepper is `HMAC-SHA256(secret_key_base, "ket:pii:pepper:v1" ‖ env uuid)`, derived on every node and stored
  nowhere; `hash` tokens of one env are stable while `KET_SECRET_KEY_BASE` is.
  """

  @classes [:secret, :contact, :identifier]
  @contexts [:event_props, :crash, :breadcrumbs, :feedback, :ai_outbound]
  @actions [:redact, :hash, :drop_property, :drop_event, :flag_only, :keep]
  @strong_secret [:redact, :drop_property, :drop_event]

  @builtins [
    url_credentials: :secret,
    sensitive_param: :secret,
    auth_header: :secret,
    api_key: :secret,
    jwt: :secret,
    credit_card: :secret,
    iban: :secret,
    us_ssn: :secret,
    email: :contact,
    phone: :contact,
    ip_address: :identifier
  ]

  @max_custom 50
  @max_pattern 512
  @name ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @traits ~w($email email $phone phone)

  defstruct actions: %{},
            detectors: Keyword.keys(@builtins),
            custom: [],
            pepper: "",
            production?: false,
            skip_flag_props: true,
            traits: MapSet.new(@traits)

  @type class :: :secret | :contact | :identifier
  @type context :: :event_props | :crash | :breadcrumbs | :feedback | :ai_outbound
  @type action :: :redact | :hash | :drop_property | :drop_event | :flag_only | :keep
  @type t :: %__MODULE__{
          actions: %{{class(), context()} => action()},
          detectors: [atom()],
          custom: [{String.t(), class(), term()}],
          pepper: binary(),
          production?: boolean(),
          skip_flag_props: boolean(),
          traits: MapSet.t(String.t())
        }

  @doc "The classes, contexts and actions (in display order)."
  def classes, do: @classes
  def contexts, do: @contexts
  def actions, do: @actions

  @doc "The built-in detectors and their class, in the order they run (secrets first)."
  @spec builtins() :: [{atom(), class()}]
  def builtins, do: @builtins

  @doc "The default action of a class in a context (06 §5.4.2 table)."
  @spec default_action(class(), context()) :: action()
  def default_action(:contact, :feedback), do: :flag_only
  def default_action(:identifier, :feedback), do: :keep
  def default_action(_class, _context), do: :redact

  @doc "The policy of an env with no rules (no pepper: `hash` rules need `compile/3`)."
  @spec default() :: t()
  def default, do: %__MODULE__{actions: defaults()}

  @doc "The effective action of `class` in `context`."
  @spec action(t(), class(), context()) :: action()
  def action(%__MODULE__{actions: a}, class, context),
    do: Map.get(a, {class, context}) || default_action(class, context)

  @doc """
  Compiles the policy of an environment from its `settings`, uuid-form `env_id` (`env_…`) and `kind`. Invalid
  stored parts are skipped (the Op refuses them on write); custom patterns that do not compile are left out.
  """
  @spec compile(map() | nil, String.t() | nil, atom() | String.t() | nil) :: t()
  def compile(settings, env_id, kind) do
    rules = rules(settings)
    production? = kind in [:production, "production"]

    %__MODULE__{
      actions: Map.merge(defaults(), stored_actions(rules["actions"], production?)),
      detectors: enabled(rules["disabled"], production?),
      custom: custom(rules["custom"]),
      pepper: pepper(env_id),
      production?: production?,
      skip_flag_props: rules["skip_flag_props"] != false
    }
  end

  @doc "`compile/3` of an environment struct, secrets locked where its `lock_secret_redaction` switch is on."
  @spec for_env(map()) :: t()
  def for_env(env), do: compile(env.settings, env.id, lock_kind(env))

  @doc """
  The kind `compile/3` and `validate/2` take for `env`: `:production` (secret redaction locked on) where its
  `lock_secret_redaction` switch is on (`Ket.Tenancy.EnvBehaviour`, default: production environments).
  """
  @spec lock_kind(map()) :: :production | :custom
  def lock_kind(env),
    do:
      if(Ket.Tenancy.env_behaviour?(env, "lock_secret_redaction"), do: :production, else: :custom)

  @doc "The raw `settings[\"pii\"]` map (`%{}` when unset)."
  @spec rules(map() | nil) :: map()
  def rules(%{"pii" => %{} = r}), do: r
  def rules(_), do: %{}

  @doc """
  Checks a rules map (string keys, as stored) for an env of `kind`: `:ok` or `{:error, [%{path, message}]}`.
  """
  @spec validate(map(), atom() | String.t()) :: :ok | {:error, [map()]}
  def validate(rules, kind) do
    production? = kind in [:production, "production"]

    errors =
      action_errors(rules["actions"] || %{}, production?) ++
        disabled_errors(rules["disabled"] || [], production?) ++
        custom_errors(rules["custom"] || []) ++
        skip_errors(rules["skip_flag_props"])

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp skip_errors(v) when is_boolean(v) or is_nil(v), do: []
  defp skip_errors(_), do: [err("/skip_flag_props", "must be a boolean")]

  # -- compile

  defp defaults,
    do: for(c <- @classes, x <- @contexts, into: %{}, do: {{c, x}, default_action(c, x)})

  defp stored_actions(%{} = m, production?) do
    for {class, per} <- m,
        c = atom(class, @classes),
        is_map(per),
        {context, action} <- per,
        x = atom(context, @contexts),
        a = atom(action, @actions),
        allowed?(c, a, production?),
        into: %{},
        do: {{c, x}, a}
  end

  defp stored_actions(_, _production?), do: %{}

  defp allowed?(:secret, a, true), do: a in @strong_secret
  defp allowed?(_c, _a, _production?), do: true

  defp enabled(disabled, production?) when is_list(disabled) do
    off =
      for d <- disabled,
          {name, class} <- @builtins,
          Atom.to_string(name) == d,
          not (production? and class == :secret),
          do: name

    Keyword.keys(@builtins) -- off
  end

  defp enabled(_, _production?), do: Keyword.keys(@builtins)

  # admin-configured patterns (trusted per owner ruling), bounded to 50 x 512 bytes and run with a match limit
  # sobelow_skip ["DOS.Regex"]
  defp custom(list) when is_list(list) do
    for %{"name" => n, "class" => c, "pattern" => p} <- Enum.take(list, @max_custom),
        is_binary(n) and n =~ @name,
        class = atom(c, @classes),
        is_binary(p) and byte_size(p) in 1..@max_pattern,
        {:ok, re} <- [:re.compile(p, [:unicode])],
        do: {n, class, re}
  end

  defp custom(_), do: []

  defp atom(s, allowed) when is_binary(s), do: Enum.find(allowed, &(Atom.to_string(&1) == s))
  defp atom(a, allowed) when is_atom(a), do: if(a in allowed, do: a)
  defp atom(_, _allowed), do: nil

  defp pepper(env_id) when is_binary(env_id) do
    case Ket.ID.decode(env_id, "env") do
      {:ok, bin} ->
        secret = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-pii"
        :crypto.mac(:hmac, :sha256, secret, ["ket:pii:pepper:v1", bin])

      _ ->
        ""
    end
  end

  defp pepper(_), do: ""

  # -- validate

  defp action_errors(m, production?) when is_map(m) do
    Enum.flat_map(m, fn {class, per} ->
      cond do
        atom(class, @classes) == nil ->
          [err("/actions/#{class}", "unknown class")]

        not is_map(per) ->
          [err("/actions/#{class}", "must map contexts to actions")]

        true ->
          Enum.flat_map(per, &context_error(class, &1, production?))
      end
    end)
  end

  defp action_errors(_, _production?), do: [err("/actions", "must be an object")]

  defp context_error(class, {context, action}, production?) do
    path = "/actions/#{class}/#{context}"

    cond do
      atom(context, @contexts) == nil ->
        [err(path, "unknown context")]

      atom(action, @actions) == nil ->
        [err(path, "unknown action")]

      not allowed?(atom(class, @classes), atom(action, @actions), production?) ->
        [err(path, "secrets are always redacted or dropped in production environments")]

      true ->
        []
    end
  end

  defp disabled_errors(list, production?) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(&disabled_error(&1, production?))
  end

  defp disabled_errors(_, _production?), do: [err("/disabled", "must be a list")]

  defp disabled_error({d, i}, production?) do
    case Enum.find(@builtins, fn {n, _} -> Atom.to_string(n) == d end) do
      nil ->
        [err("/disabled/#{i}", "unknown detector")]

      {_, :secret} when production? ->
        [err("/disabled/#{i}", "secret detectors stay on in production")]

      _ ->
        []
    end
  end

  defp custom_errors(list) when is_list(list) and length(list) <= @max_custom do
    builtin = for {n, _} <- @builtins, do: Atom.to_string(n)

    {errors, _} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], MapSet.new()}, fn {c, i}, {errs, seen} ->
        {custom_error(c, "/custom/#{i}", builtin, seen) ++ errs, MapSet.put(seen, c["name"])}
      end)

    Enum.reverse(errors)
  end

  defp custom_errors(_),
    do: [err("/custom", "must be a list of at most #{@max_custom} detectors")]

  defp custom_error(%{"name" => n, "class" => c, "pattern" => p}, path, builtin, seen) do
    [
      {"/name", fn -> not (is_binary(n) and n =~ @name) end, "must match [a-z][a-z0-9_]{0,31}"},
      {"/name", fn -> n in builtin end, "is a built-in detector"},
      {"/name", fn -> MapSet.member?(seen, n) end, "is used twice"},
      {"/class", fn -> atom(c, @classes) == nil end, "must be secret, contact or identifier"},
      {"/pattern", fn -> not (is_binary(p) and byte_size(p) in 1..@max_pattern) end,
       "must be 1 to 512 bytes"},
      {"/pattern", fn -> not compiles?(p) end, "does not compile"}
    ]
    |> Enum.find(fn {_, bad?, _} -> bad?.() end)
    |> case do
      nil -> []
      {at, _, message} -> [err(path <> at, message)]
    end
  end

  defp custom_error(_c, path, _builtin, _seen), do: [err(path, "needs name, class and pattern")]

  # admin-configured patterns (trusted per owner ruling), at most 512 bytes
  # sobelow_skip ["DOS.Regex"]
  defp compiles?(p), do: match?({:ok, _}, :re.compile(p, [:unicode]))

  defp err(path, message), do: %{path: path, message: message}
end
