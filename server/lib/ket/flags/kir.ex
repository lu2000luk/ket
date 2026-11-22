defmodule Ket.Flags.KIR do
  @moduledoc """
  KIR (05 §3.6) → the tuple form `Ket.Flags.KIR.Eval` interprets. `load/2` validates the JSON node (opcodes,
  arity, paths), resolves payload references (`set`, `re`, `seg`) and precompiles regexes and CIDRs, so the
  interpreter never sees malformed input. The wire format is documented in `packages/flag-vectors/README.md`.
  """

  alias Ket.Flags.KIR.Eval

  # a left-leaning chain `a + b + c + …` of up to @max_nodes operands nests this deep
  @max_depth 600
  @max_nodes 5000
  @cmp %{"<" => :lt, "<=" => :le, ">" => :gt, ">=" => :ge}
  @vcmp %{"v<" => :lt, "v<=" => :le, "v>" => :gt, "v>=" => :ge, "v==" => :eq}
  @arith %{"+" => :add, "-" => :sub, "*" => :mul, "/" => :div, "%" => :rem}
  @fns %{
    "size" => {:size, 1},
    "startsWith" => {:startsWith, 2},
    "endsWith" => {:endsWith, 2},
    "contains" => {:contains, 2},
    "lower" => {:lower, 1},
    "upper" => {:upper, 1},
    "now" => {:now, 0}
  }
  @srv_field ~w(user geo request)
  @srv_path ~w(kv profile)

  @type payload :: %{optional(String.t()) => map()}

  @doc "Payload keys (all optional): `sets`, `regex`, `segments`, as in the rule payload (05 §4.3)."
  @spec load(term(), payload()) :: {:ok, term()} | {:error, String.t()}
  def load(kir, payload \\ %{}) do
    # nodes are counted after segment references expand, so `["and", ["seg","s"], ["seg","s"]]` chains are bounded
    {:ok, conv(kir, Map.put(payload, :nodes, :counters.new(1, [])), 0)}
  catch
    {:bad_kir, msg} -> {:error, msg}
    {:kex_error, msg} -> {:error, msg}
  end

  defp bad(msg), do: throw({:bad_kir, msg})

  defp conv(_, _, d) when d > @max_depth, do: bad("KIR nested deeper than #{@max_depth}")

  defp conv(v, %{nodes: n} = p, d) do
    :counters.add(n, 1, 1)
    if :counters.get(n, 1) > @max_nodes, do: bad("KIR has more than #{@max_nodes} nodes")
    node(v, p, d)
  end

  defp node(v, _, _) when is_nil(v) or is_boolean(v) or is_binary(v), do: v
  defp node(v, _, _) when is_number(v), do: Eval.num(v)
  defp node([op | args], p, d) when is_binary(op), do: op(op, args, p, d + 1)
  defp node(v, _, _), do: bad("not a KIR node: #{inspect(v, limit: 5)}")

  defp op("v", [path], _, _), do: {:var, path(path)}
  defp op("has", [path], _, _), do: {:has, path(path)}

  defp op("list", items, p, d) do
    items = Enum.map(items, &conv(&1, p, d))
    if Enum.any?(items, &is_tuple/1), do: {:list, items}, else: items
  end

  defp op("in", [a, ["set", id]], p, d), do: {:in, conv(a, p, d), {:set, set(p, id)}}
  defp op("set", _, _, _), do: bad("set is only valid as the right side of in")
  defp op("==", [a, b], p, d), do: {:eq, conv(a, p, d), conv(b, p, d)}
  defp op("!=", [a, b], p, d), do: {:ne, conv(a, p, d), conv(b, p, d)}
  defp op("in", [a, b], p, d), do: {:in, conv(a, p, d), conv(b, p, d)}

  defp op(o, [a, b], p, d) when is_map_key(@cmp, o),
    do: {:cmp, @cmp[o], conv(a, p, d), conv(b, p, d)}

  defp op(o, [a, b], p, d) when is_map_key(@vcmp, o),
    do: {:vcmp, @vcmp[o], conv(a, p, d), conv(b, p, d)}

  defp op(o, [a, b], p, d) when is_map_key(@arith, o),
    do: {:arith, @arith[o], conv(a, p, d), conv(b, p, d)}

  defp op("neg", [a], p, d), do: {:neg, conv(a, p, d)}
  defp op("and", [_ | _] = xs, p, d), do: {:and, Enum.map(xs, &conv(&1, p, d))}
  defp op("or", [_ | _] = xs, p, d), do: {:or, Enum.map(xs, &conv(&1, p, d))}
  defp op("not", [a], p, d), do: {:not, conv(a, p, d)}
  defp op("?:", [c, a, b], p, d), do: {:if, conv(c, p, d), conv(a, p, d), conv(b, p, d)}

  defp op("fn", [name | args], p, d) when is_map_key(@fns, name) do
    {f, arity} = @fns[name]
    if length(args) != arity, do: bad("fn #{name} takes #{arity} arguments")
    {:fn, f, Enum.map(args, &conv(&1, p, d))}
  end

  defp op("re", [a, id], p, d), do: {:re, conv(a, p, d), regex(p, id)}

  defp op(o, [l, x, body], p, d) when o in ["exists", "all"] and is_binary(x),
    do: {String.to_existing_atom(o), conv(l, p, d), x, conv(body, p, d)}

  defp op("bucket", [salt], _, _) when is_binary(salt), do: {:bucket, salt}

  defp op("layer", [salt, from, to], _, _)
       when is_binary(salt) and is_integer(from) and is_integer(to),
       do: {:layer, salt, from, to}

  defp op("seg", [id], p, d) do
    case p["segments"] do
      %{^id => seg} -> conv(seg, p, d)
      _ -> bad("unknown segment #{inspect(id)}")
    end
  end

  defp op("srv", ["cohort", key], _, _) when is_binary(key), do: {:srv, :cohort, key}

  defp op("srv", ["cidr", a, cidr], p, d) when is_binary(cidr) do
    case parse_cidr(cidr) do
      {:ok, net} -> {:srv, :cidr, conv(a, p, d), net}
      :error -> bad("invalid CIDR #{inspect(cidr)}")
    end
  end

  defp op("srv", ["counts", event], _, _) when is_binary(event),
    do: {:srv, ["user", "counts", event]}

  defp op("srv", [kind, field], _, _) when kind in @srv_field and is_binary(field),
    do: {:srv, [kind, field]}

  defp op("srv", [kind, path], _, _) when kind in @srv_path,
    do: {:srv, ["user", kind | path(path)]}

  defp op(o, _, _, _), do: bad("unknown opcode or arity: #{inspect(o)}")

  defp path(s) when is_binary(s) and s != "", do: String.split(s, ".")

  defp path([_ | _] = segs) do
    if Enum.all?(segs, &is_binary/1), do: segs, else: bad("bad path #{inspect(segs)}")
  end

  defp path(other), do: bad("bad path #{inspect(other)}")

  defp set(p, id) do
    case p["sets"] do
      %{^id => items} when is_list(items) -> MapSet.new(items, &Eval.num/1)
      _ -> bad("unknown set #{inspect(id)}")
    end
  end

  # patterns come from the snapshot of saved flags, validated by Expr.Regex (authors are trusted, R-1)
  # sobelow_skip ["DOS.Regex"]
  defp regex(p, id) do
    with %{^id => src} when is_binary(src) <- p["regex"] || %{},
         {:ok, re} <- :re.compile(src, [:unicode, :dollar_endonly]) do
      re
    else
      _ -> bad("unknown or invalid regex #{inspect(id)}")
    end
  end

  @doc "Parses `addr/bits` (IPv4 or IPv6) into `{addr_tuple, bits, total_bits}`."
  @spec parse_cidr(String.t()) :: {:ok, tuple()} | :error
  def parse_cidr(cidr) do
    with [addr, bits] <- String.split(cidr, "/"),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(addr)),
         size = if(tuple_size(ip) == 4, do: 32, else: 128),
         {n, ""} when n >= 0 and n <= size <- Integer.parse(bits) do
      {:ok, {ip, n, size}}
    else
      _ -> :error
    end
  end
end
