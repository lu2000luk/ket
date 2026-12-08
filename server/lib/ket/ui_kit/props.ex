defmodule Ket.UiKit.Props do
  @moduledoc """
  Script-driven props of custom UIs (19 §8, roadmap #377): an item whose `ui.json` says `"props": "script"` gets
  its props from the provider hook `ui.props:<item path>` (`ui.item(path).props = fn` in a script; request path,
  fan-out pick, 200 ms default and 1 s maximum, fail-open) when the UI is about to show: `POST /f/v1/ui/props`
  with the slot (`KetWeb.Edge.Flags`) and the Op `ui_kit.props` (a member's dry run for a chosen user).

  The slot is resolved as `/f/v1/evaluate` resolves it for `include: ["ui"]` (the env's binding, the user's variant,
  a live preview link's version), so the props are those of the UI the user would see. The hook's ctx
  (`UiPropsContext`) holds only the requesting user (the 03 §7 `HookUser` built from the evaluation context, as
  `flags.evaluate:<key>` does), the item, the slot, the static props (`data`), the locale and the rest of the
  context. Its object result is merged over the static props and checked against the item's `props_schema` (the
  `Ket.Flags.Schema` subset) and a 64 KiB cap.

  Fail-open: no handler, `undefined`, a failure, a timeout, an invalid result or one over the cap answers the static
  props with `source: "static"` and a `reason` (`no_handler`, `undefined`, `failed`, `invalid_props`, `too_large`).
  """
  alias Ket.Error
  alias Ket.Flags.{Schema, Snapshot}
  alias Ket.Repo
  alias Ket.Scripts.{Dispatch, FlagHook}
  alias Ket.UiKit.{Delivery, Item, Version}

  @hook "ui.props:"
  @deadline_ms 1_000
  @max_bytes 64 * 1024

  @typedoc "What a resolve answers (string keys: it is the response body)."
  @type out :: %{String.t() => term()}

  @doc """
  The props of the UI bound to `slot` in `env_id` for the user of evaluation context `ctx`. `opts`: `trusted`
  (a server key or a member), `user_token`, `request` (the edge's facts), `locale`, `preview` (a `uip_` token),
  `request_id`, `deadline_ms` (default and maximum 1 s). The answer adds `item_id`, `version_id` and `variant`;
  `{:error, not_found}` when no UI shows in the slot.
  """
  @spec for_slot(String.t(), String.t(), map(), keyword()) :: {:ok, out()} | {:error, Error.t()}
  def for_slot(env_id, slot, ctx, opts \\ []) do
    eval_opts = Keyword.take(opts, [:trusted, :user_token, :request])

    case descriptor(env_id, slot, ctx, eval_opts, opts) do
      nil ->
        {:error, Error.new(:not_found, "no UI is bound to #{slot}")}

      d ->
        out = resolve(env_id, slot, d, Snapshot.context(env_id, ctx, eval_opts), opts)

        {:ok,
         Map.merge(out, %{"item_id" => d["id"], "version_id" => d["v"], "variant" => d["variant"]})}
    end
  end

  # the slot's descriptor as `include: ["ui"]` serves it: the binding's variant flag is read on the server
  defp descriptor(env_id, slot, ctx, eval_opts, opts) do
    results =
      case Delivery.variant_flags(env_id) do
        [] ->
          %{}

        keys ->
          case Snapshot.evaluate_all(env_id, ctx, [client_only: false, keys: keys] ++ eval_opts) do
            {:ok, _v, results} -> results
            _ -> %{}
          end
      end

    env_id
    |> Delivery.descriptors(
      variant: fn key -> results[key] && results[key].variant end,
      locale: opts[:locale],
      preview: opts[:preview]
    )
    |> Delivery.pick(slot)
  end

  @doc """
  The props of descriptor `d` (shown in `slot`) for evaluation `eval` (`Ket.Flags.Snapshot.context/3`). A static
  item answers its `data`; a script item runs `ui.props:<path>` (see the moduledoc).
  """
  @spec resolve(String.t(), String.t(), map(), map(), keyword()) :: out()
  def resolve(env_id, slot, d, eval, opts \\ [])

  def resolve(env_id, slot, %{"props" => "script"} = d, eval, opts) do
    with %Item{} = item <- Repo.get(Item, d["id"]),
         %Version{} = v <- Repo.get(Version, d["v"]) do
      run(env_id, slot, d, item, v, eval, opts)
    else
      _ -> static(d, "no_handler")
    end
  end

  def resolve(_env_id, _slot, d, _eval, _opts), do: static(d, nil)

  defp run(env_id, slot, d, item, v, eval, opts) do
    deadline = min(opts[:deadline_ms] || @deadline_ms, @deadline_ms)

    out =
      Dispatch.run(env_id, @hook <> item.path, fn -> ctx(slot, d, item, eval) end,
        trigger_id: "uip:" <> Ecto.UUID.generate(),
        user: app_user(eval.ctx),
        deadline_ms: deadline,
        request_id: opts[:request_id]
      )

    case out do
      {:ok, %{results: [r | _]}} -> merge(d, r, get_in(v.output, ["manifest", "props_schema"]))
      {:ok, %{results: [], failures: [_ | _]}} -> static(d, "failed")
      {:ok, %{results: []}} -> static(d, "undefined")
      :none -> static(d, "no_handler")
      _ -> static(d, "failed")
    end
  end

  defp merge(d, %{} = r, schema) do
    props = Map.merge(data(d), r)

    cond do
      byte_size(Jason.encode!(props)) > @max_bytes ->
        static(d, "too_large")

      is_map(schema) or is_boolean(schema) ->
        case Schema.validate(schema, props) do
          :ok -> script(props)
          {:error, {path, msg}} -> Map.put(static(d, "invalid_props"), "error", "#{path} #{msg}")
        end

      true ->
        script(props)
    end
  end

  defp merge(d, _r, _schema), do: static(d, "invalid_props")

  defp script(props), do: %{"props" => props, "source" => "script"}

  defp static(d, nil), do: %{"props" => data(d), "source" => "static"}
  defp static(d, reason), do: %{"props" => data(d), "source" => "static", "reason" => reason}

  defp data(d), do: d["data"] || %{}

  # 03 §7 UiPropsContext
  defp ctx(slot, d, item, %{ctx: full, proven: proven}) do
    user = if is_map(full["user"]), do: full["user"], else: %{}

    %{
      item: %{
        id: item.id,
        path: item.path,
        kind: item.kind,
        version: d["v"],
        variant: d["variant"]
      },
      slot: slot,
      props: data(d),
      locale: d["locale"],
      user: FlagHook.hook_user(user, proven),
      context: Map.drop(full, ["user", "$proven"])
    }
  end

  defp app_user(%{"user" => %{"appId" => app}}) when is_binary(app) and app != "", do: app
  defp app_user(%{"user" => %{"anonymousId" => a}}) when is_binary(a) and a != "", do: a
  defp app_user(_), do: nil
end
