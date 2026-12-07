defmodule Ket.Messaging.Templates.MJML do
  @moduledoc """
  MJML to HTML through the `mjml` package (the Rust `mrml` NIF, precompiled; 05 §11.5). `available?/0` probes the
  NIF once per node (`:persistent_term`); without it MJML templates are refused with `template_invalid` (reason
  `mjml_unavailable`) and raw-HTML templates still work. `config :ket, #{inspect(__MODULE__)}, available: false`
  forces the fallback (tests, a target without a precompiled NIF).
  """

  @probe "<mjml><mj-body><mj-section><mj-column><mj-text>ok</mj-text></mj-column></mj-section></mj-body></mjml>"

  @doc "Whether the NIF is loaded on this node."
  @spec available?() :: boolean()
  def available? do
    case Application.get_env(:ket, __MODULE__, [])[:available] do
      false -> false
      _ -> probe()
    end
  end

  defp probe do
    case :persistent_term.get({__MODULE__, :available}, nil) do
      nil ->
        ok = match?({:ok, _}, safe(@probe))
        :persistent_term.put({__MODULE__, :available}, ok)
        ok

      ok ->
        ok
    end
  end

  @doc "Compiles `mjml` (comments dropped): `{:ok, html}`, `{:error, message}` or `{:error, :unavailable}`."
  @spec to_html(String.t()) :: {:ok, String.t()} | {:error, String.t() | :unavailable}
  def to_html(mjml) do
    if available?(), do: safe(mjml), else: {:error, :unavailable}
  end

  defp safe(src) do
    case Mjml.to_html(src, keep_comments: false) do
      {:ok, html} -> {:ok, html}
      {:error, msg} -> {:error, to_string(msg)}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end
end
