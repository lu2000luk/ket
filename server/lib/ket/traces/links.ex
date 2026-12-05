defmodule Ket.Traces.Links do
  @moduledoc """
  Permission-checked links of a request trace (13 §15.5): for the calling actor, each linked record is returned as
  `%{kind, id, parent, href}` only when the actor holds the kind's permission (`Ket.Trace.Links`) on the trace's
  scope; otherwise the link is left out and the `ket.link.*` attributes are stripped from the spans, so neither the
  record nor its id is shown. The web app renders the `href` it gets and keeps no route table of its own.

  Spans are `Ket.Trace` maps (`attrs`) or stored rows (`"attributes"`); both keep their shape.
  """
  alias Ket.Trace.Links, as: Registry

  @link_attrs ~w(ket.link.kind ket.link.id ket.link.parent ket.link.ids ket.link.more ket.link.url)

  @doc """
  Resolves `links` (`kind:id` strings, the trace header) and the spans' `ket.link.*` attributes for `actor` on
  `scope` (`%{org_id, project_id, env_id}` of the trace). Returns `%{links: [...], spans: [...]}`.
  """
  @spec resolve(term(), map(), [String.t()], [map()]) :: %{links: [map()], spans: [map()]}
  def resolve(actor, scope, links, spans) do
    kinds =
      (Enum.map(links, &elem(split(&1), 0)) ++ Enum.flat_map(spans, &span_kinds/1)) |> Enum.uniq()

    allowed = Map.new(kinds, &{&1, allowed?(actor, scope, &1)})
    parents = parents(spans)

    resolved =
      for l <- links,
          {kind, id} = split(l),
          Map.get(allowed, kind, false),
          do: %{
            kind: kind,
            id: id,
            parent: parents[{kind, id}],
            href: Registry.href(kind, id, parents[{kind, id}])
          }

    %{links: resolved, spans: Enum.map(spans, &strip(&1, allowed))}
  end

  @doc "True when `actor` may open records of `kind` in `scope` (an unknown kind: never)."
  @spec allowed?(term(), map(), String.t()) :: boolean()
  def allowed?(actor, scope, kind) do
    case Registry.get(kind) do
      %{permission: perm} -> Ket.Authz.can?(actor, perm, scope)
      nil -> false
    end
  end

  defp split(link) do
    case String.split(link, ":", parts: 2) do
      [kind, id] -> {kind, id}
      [kind] -> {kind, ""}
    end
  end

  defp attrs(%{attrs: a}) when is_map(a), do: a
  defp attrs(%{"attributes" => a}) when is_map(a), do: a
  defp attrs(_), do: %{}

  defp put_attrs(%{attrs: _} = s, a), do: %{s | attrs: a}
  defp put_attrs(%{"attributes" => _} = s, a), do: Map.put(s, "attributes", a)
  defp put_attrs(s, _a), do: s

  defp span_kinds(s) do
    case attrs(s) do
      %{"ket.link.kind" => k} -> [k]
      _ -> []
    end
  end

  defp parents(spans) do
    for s <- spans,
        a = attrs(s),
        is_binary(a["ket.link.parent"]),
        into: %{},
        do: {{a["ket.link.kind"], a["ket.link.id"]}, a["ket.link.parent"]}
  end

  defp strip(s, allowed) do
    a = attrs(s)

    case a do
      %{"ket.link.kind" => k} ->
        if Map.get(allowed, k, false), do: s, else: put_attrs(s, Map.drop(a, @link_attrs))

      _ ->
        s
    end
  end
end
