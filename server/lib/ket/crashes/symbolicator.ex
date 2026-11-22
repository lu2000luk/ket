defmodule Ket.Crashes.Symbolicator do
  @moduledoc """
  Client of `ket-symbolizer` (06 §2.5.3): JSON over HTTP/1.1 on the sidecar's unix socket (Finch), and event-level
  symbolication for the crash pipeline.

  `symbolicate/2` takes a normalized crash (`Ket.Crashes.Normalize`) and returns `{status, event}`:

    * which frames need it: a native frame with `instruction_addr` inside a `debug_meta` image with a debug id; a
      JVM frame (`module` + `function`, platform `java`) when `debug_meta` names a `proguard` image (`uuid`); a JS
      frame with `abs_path`, `lineno` and `colno` (one without an artifact counts as missing only when it looks
      minified: a `debug_id` or line ≤ 5).
    * routing: this node's symbolizer when it has one, else a node of the `:ket_symbolizer` group picked by the hash
      of `{env_id, release}` (one release's caches stay warm on one node), over `:erpc` with the deadline.
    * artifacts (`Ket.Crashes.Artifacts.lookup/2`): native and JVM by debug id; JS by the frame's `debug_id` (or a
      `sourcemap` image whose `code_file` is the frame's `abs_path`), then `release` + `dist` + path, then
      `release` + path without dist.
    * merge: a symbolicated frame takes the sidecar's `function`, `module`, `filename`, `abs_path`, `lineno`,
      `colno` and source context, keeps the minified values in `raw`, and gets `symbolicated: true`; inlined frames
      are inserted in place (`inlined: true`). Other frames are kept as they came.
    * status: `:none` (nothing to symbolicate), `:ok` (every candidate frame), `:partial`, `:missing` (no artifact
      for any candidate) or `:failed` (sidecar unavailable, error or deadline; frames unchanged).
  """
  alias Ket.Crashes.{Artifacts, Symbolizer}
  alias Ket.Error

  require Logger

  @native_images ~w(macho elf pe pdb symbolic apple wasm breakpad)
  @merge ~w(function module filename abs_path lineno colno pre_context context_line post_context)
  @raw ~w(function module filename abs_path lineno colno)
  @deadline_ms 30_000

  @doc "POSTs `body` to the sidecar path; `{:ok, decoded}` or `{:error, %Ket.Error{}}`."
  @spec request(String.t(), map(), pos_integer()) :: {:ok, map()} | {:error, Error.t()}
  def request(path, body, timeout) do
    with {:ok, sock} <- socket() do
      req =
        Finch.build(
          :post,
          "http://symbolizer" <> path,
          [{"content-type", "application/json"}],
          Jason.encode!(body),
          unix_socket: sock
        )

      case Finch.request(req, Symbolizer.finch(), receive_timeout: timeout, pool_timeout: 5_000) do
        {:ok, %{status: 200, body: b}} ->
          decode(b)

        {:ok, %{status: s, body: b}} ->
          {:error, sidecar_error(s, b)}

        {:error, e} ->
          {:error,
           Error.new(:unavailable, "the symbolizer did not answer: #{Exception.message(e)}")}
      end
    end
  catch
    :exit, reason ->
      {:error, Error.new(:unavailable, "the symbolizer did not answer: #{inspect(reason)}")}
  end

  defp socket do
    case Symbolizer.socket() do
      {:ok, sock} -> {:ok, sock}
      _ -> {:error, Error.new(:unavailable, "no symbolizer runs on this node")}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> {:error, Error.new(:unavailable, "the symbolizer answered malformed JSON")}
    end
  end

  defp sidecar_error(status, body) do
    msg =
      case Jason.decode(body) do
        {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
        _ -> "status #{status}"
      end

    cond do
      status in [400, 413, 422] -> Error.new(:invalid_input, msg)
      status == 404 -> Error.new(:not_found, msg)
      true -> Error.new(:unavailable, "the symbolizer failed: #{msg}")
    end
  end

  @doc """
  Builds caches from an artifact (`/v1/process-artifact`): `%{type, input, output_dir, minified?}` with local paths.
  """
  @spec process_artifact(map()) :: {:ok, map()} | {:error, Error.t()}
  def process_artifact(req), do: request("/v1/process-artifact", req, 600_000)

  # -- event symbolication

  @doc """
  Symbolicates a normalized crash event (see the moduledoc). Opts: `project_id` (required: artifacts are
  project-level), `env_id` (routing), `deadline_ms` (default 30 s), `context_lines` (default 5).
  """
  @spec symbolicate(map(), keyword()) :: {atom(), map()}
  def symbolicate(event, opts) do
    if Enum.any?(frames(event), &(kind(&1, event) != nil)),
      do: route(event, opts),
      else: {:none, event}
  end

  defp route(event, opts) do
    deadline = Keyword.get(opts, :deadline_ms, @deadline_ms)

    case target_node({opts[:env_id], event["release"]}) do
      nil ->
        {:failed, event}

      n when n == node() ->
        run(event, opts)

      n ->
        try do
          :erpc.call(n, __MODULE__, :run, [event, opts], deadline + 1_000)
        catch
          kind, reason ->
            Logger.warning("symbolication on #{n} failed: #{inspect({kind, reason})}")
            {:failed, event}
        end
    end
  end

  defp target_node(key) do
    nodes =
      Symbolizer.group() |> Ket.Cluster.group() |> Enum.map(&node/1) |> Enum.uniq() |> Enum.sort()

    cond do
      node() in nodes -> node()
      nodes == [] -> nil
      true -> Enum.at(nodes, :erlang.phash2(key, length(nodes)))
    end
  end

  @doc false
  # on the node whose symbolizer runs: resolve artifacts, call the sidecar, merge
  @spec run(map(), keyword()) :: {atom(), map()}
  def run(event, opts) do
    project_id = Keyword.fetch!(opts, :project_id)
    stacks = stacks(event)

    {plan, modules} =
      Enum.map_reduce(stacks, %{}, fn {_where, frames}, mods ->
        plan_frames(frames, event, project_id, mods)
      end)

    candidates = plan |> List.flatten() |> Enum.count(&(&1 != :skip))
    resolved = plan |> List.flatten() |> Enum.count(&match?({:ref, _}, &1))

    cond do
      candidates == 0 -> {:none, event}
      resolved == 0 -> {:missing, event}
      true -> call(event, stacks, plan, modules, opts, candidates)
    end
  end

  defp call(event, stacks, plan, modules, opts, candidates) do
    body = %{
      deadline_ms: Keyword.get(opts, :deadline_ms, @deadline_ms) - 1_000,
      modules: Enum.map(modules, fn {_key, m} -> Map.delete(m, :artifact_id) end),
      stacktraces:
        for {{_where, frames}, refs} <- Enum.zip(stacks, plan) do
          last = length(frames) - 1

          %{
            frames:
              for {{f, ref}, i} <- frames |> Enum.zip(refs) |> Enum.with_index() do
                frame_request(f, ref, i < last)
              end
          }
        end,
      source_context_lines: Keyword.get(opts, :context_lines, 5)
    }

    case request("/v1/symbolicate", body, Keyword.get(opts, :deadline_ms, @deadline_ms)) do
      {:ok, %{"stacktraces" => outs}} when length(outs) == length(stacks) ->
        Artifacts.touch(for {_, m} <- modules, do: m.artifact_id)
        {event, done} = merge(event, stacks, outs)
        {status(done, candidates), event}

      other ->
        Logger.warning("symbolication failed: #{inspect(other)}")
        {:failed, event}
    end
  end

  defp status(done, candidates) when done >= candidates, do: :ok
  defp status(0, _candidates), do: :missing
  defp status(_done, _candidates), do: :partial

  defp frame_request(f, {:ref, ref}, caller?) do
    %{
      module_ref: ref,
      lineno: f["lineno"],
      colno: f["colno"],
      function: f["function"],
      module: f["module"],
      filename: f["filename"],
      instruction_addr: f["instruction_addr"],
      caller: caller?
    }
  end

  defp frame_request(_f, _no_module, _caller?), do: %{}

  # the stack traces of the event: each exception's and each thread's, with where they live
  defp stacks(event) do
    exc =
      for {%{"stacktrace" => %{"frames" => [_ | _] = fs}}, i} <-
            Enum.with_index(event["exception"] || []),
          do: {{"exception", i}, fs}

    threads =
      for {%{"stacktrace" => %{"frames" => [_ | _] = fs}}, i} <-
            Enum.with_index(event["threads"] || []),
          do: {{"threads", i}, fs}

    exc ++ threads
  end

  defp frames(event), do: Enum.flat_map(stacks(event), &elem(&1, 1))

  defp kind(%{"instruction_addr" => a}, _event) when is_binary(a), do: :native

  defp kind(%{"module" => m, "function" => f}, %{"platform" => "java"} = event)
       when is_binary(m) and is_binary(f) do
    if Enum.any?(images(event), &(&1["type"] == "proguard")), do: :jvm
  end

  defp kind(%{"abs_path" => p, "lineno" => l, "colno" => c}, _event)
       when is_binary(p) and is_integer(l) and is_integer(c) and l > 0 and c > 0,
       do: :js

  defp kind(_frame, _event), do: nil

  # per frame: :skip (nothing to do), :none (a candidate without an artifact) or {:ref, module ref}
  defp plan_frames(frames, event, project_id, mods) do
    Enum.map_reduce(frames, mods, &plan_frame(&1, event, project_id, &2))
  end

  defp plan_frame(f, event, project_id, mods) do
    case kind(f, event) do
      nil -> {:skip, mods}
      k -> plan_module(k, f, module_for(k, f, event, project_id), mods)
    end
  end

  defp plan_module(:js, f, nil, mods), do: {if(minified?(f), do: :none, else: :skip), mods}
  defp plan_module(_kind, _f, nil, mods), do: {:none, mods}
  defp plan_module(_kind, _f, {key, spec}, mods), do: add_module(mods, key, spec)

  # a JS frame without an artifact only counts as missing when it looks minified (06 §2.4 step 1)
  defp minified?(f), do: is_binary(f["debug_id"]) or f["lineno"] <= 5

  defp add_module(mods, key, spec) do
    case Map.fetch(mods, key) do
      {:ok, m} ->
        {{:ref, m.ref}, mods}

      :error ->
        m = Map.put(spec, :ref, "m#{map_size(mods)}")
        {{:ref, m.ref}, Map.put(mods, key, m)}
    end
  end

  defp module_for(:native, f, event, project_id) do
    with addr when is_integer(addr) <- addr(f["instruction_addr"]),
         %{} = img <- image_at(event, addr),
         id when is_binary(id) <- img["debug_id"] || img["uuid"],
         %{} = art <- Artifacts.lookup(project_id, {:debug_id, id}),
         {:ok, path} <- Ket.Storage.local_path(art.cache_key) do
      {{art.id, img["image_addr"]},
       %{type: "symcache", path: path, image_addr: img["image_addr"], artifact_id: art.id}}
    else
      _ -> nil
    end
  end

  defp module_for(:jvm, _f, event, project_id) do
    event
    |> images()
    |> Enum.filter(&(&1["type"] == "proguard"))
    |> Enum.find_value(fn img ->
      with id when is_binary(id) <- img["uuid"] || img["debug_id"],
           %{} = art <- Artifacts.lookup(project_id, {:debug_id, id}),
           {:ok, path} <- Ket.Storage.local_path(art.cache_key) do
        {art.id, %{type: "proguard", path: path, artifact_id: art.id}}
      else
        _ -> nil
      end
    end)
  end

  defp module_for(:js, f, event, project_id) do
    abs = f["abs_path"]
    rel = event["release"]
    path = Artifacts.normalize_path(abs)

    image_id =
      Enum.find_value(images(event), fn i ->
        (i["type"] == "sourcemap" and i["code_file"] == abs) && i["debug_id"]
      end)

    keys =
      [
        (f["debug_id"] || image_id) && {:debug_id, f["debug_id"] || image_id},
        rel && event["dist"] && {:path, rel, event["dist"], path},
        rel && {:path, rel, nil, path}
      ]
      |> Enum.filter(& &1)

    with %{} = art <- Enum.find_value(keys, &Artifacts.lookup(project_id, &1)),
         {:ok, p} <- Ket.Storage.local_path(art.cache_key) do
      {art.id, %{type: "sourcemapcache", path: p, artifact_id: art.id}}
    else
      _ -> nil
    end
  end

  defp images(event), do: get_in(event, ["debug_meta", "images"]) || []

  defp image_at(event, addr) do
    Enum.find(images(event), fn img ->
      img["type"] in @native_images and
        case {addr(img["image_addr"]), size(img["image_size"])} do
          {base, sz} when is_integer(base) and is_integer(sz) -> addr >= base and addr < base + sz
          {base, nil} when is_integer(base) -> addr >= base
          _ -> false
        end
    end)
  end

  defp addr("0x" <> hex), do: parse_hex(hex)
  defp addr("0X" <> hex), do: parse_hex(hex)
  defp addr(n) when is_integer(n), do: n

  defp addr(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp addr(_), do: nil

  defp parse_hex(hex) do
    case Integer.parse(hex, 16) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp size(n) when is_integer(n), do: n
  defp size(s), do: addr(s)

  # put each stack's symbolicated frames back; returns the event and how many candidate frames got symbolicated
  defp merge(event, stacks, outs) do
    Enum.zip(stacks, outs)
    |> Enum.reduce({event, 0}, fn {{{field, i}, frames}, %{"frames" => out}}, {ev, n} ->
      by_input = Enum.group_by(out, & &1["input"])
      {new_frames, k} = merge_frames(frames, by_input)
      list = List.update_at(ev[field], i, &put_in(&1, ["stacktrace", "frames"], new_frames))
      {Map.put(ev, field, list), n + k}
    end)
  end

  defp merge_frames(frames, by_input) do
    {merged, count} =
      frames
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {f, i}, n ->
        case Enum.filter(Map.get(by_input, i, []), &(&1["status"] == "symbolicated")) do
          [] -> {[f], n}
          outs -> {Enum.map(outs, &merged_frame(f, &1)), n + 1}
        end
      end)

    {List.flatten(merged), count}
  end

  defp merged_frame(f, out) do
    raw = Map.take(f, @raw)

    f
    |> Map.drop(~w(pre_context context_line post_context))
    |> Map.merge(Map.take(out, @merge))
    |> Map.put("symbolicated", true)
    |> Map.put("raw", raw)
    |> then(&if(out["inlined"], do: Map.put(&1, "inlined", true), else: &1))
  end
end
