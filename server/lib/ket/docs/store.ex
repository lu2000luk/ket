defmodule Ket.Docs.Store do
  @moduledoc """
  The active local docs tree of this node (30 §14.1, §14.3): the image's bundled tree (`priv/docs`) or an extracted
  docs bundle. One per node; `Ket.Docs.root/0` reads `active/0` (a `:persistent_term`), so the swap is atomic and the
  BM25 index, built per root on first use, follows it.

  Activation is cluster-wide: `Ket.Docs.Bundles.activate/2` broadcasts `{:docs_active, info | nil}` on PubSub topic
  `docs:active`; every node's store takes the tarball from `Ket.Storage`, checks its sha256 and entries again,
  extracts it to `<KET_DATA_DIR>/docs/<sha256>/` (once; a finished directory carries `.ket-docs-ok`) and swaps. A
  node that cannot extract stays on the bundled tree and reports the error (`node_status/0`). At start the store
  takes the active row from the app DB (`load: true`). It also owns `Ket.Docs.Remote`'s ETS table.
  """
  use GenServer

  require Logger

  alias Ket.Docs.{Bundle, Bundles, Remote}

  @topic "docs:active"
  @key {__MODULE__, :active}
  @marker ".ket-docs-ok"

  @doc "The active bundle `%{id, sha256, version, commit, root}` of this node, or nil (the bundled tree)."
  @spec active() :: map() | nil
  def active, do: :persistent_term.get(@key, nil)

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Tells every node (this one included) to read `bundle` (`%Bundle{}`) or the bundled tree (nil)."
  @spec broadcast(Bundle.t() | nil) :: :ok
  def broadcast(bundle),
    do: Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:docs_active, info(bundle)})

  @doc false
  def info(nil), do: nil

  def info(%Bundle{} = b),
    do: %{id: b.id, sha256: b.sha256, version: b.version, commit: b.commit, files: b.file_count}

  @doc "Swaps this node's tree now (`info/1` or nil); `{:ok, active}` or `{:error, reason}` (the node stays put)."
  @spec swap(map() | nil) :: {:ok, map() | nil} | {:error, String.t()}
  def swap(info), do: GenServer.call(__MODULE__, {:swap, info}, 60_000)

  @doc "This node: `%{node, bundle_id, version, commit, error}` (`bundle_id` nil on the bundled tree)."
  @spec node_status() :: map()
  def node_status do
    a = active()
    error = GenServer.call(__MODULE__, :error, 5_000)
    %{node: to_string(node()), bundle_id: a && a.id, version: a && a.version, error: error}
  catch
    :exit, _ ->
      %{node: to_string(node()), bundle_id: nil, version: nil, error: "docs store not running"}
  end

  @doc "`node_status/0` of every connected node, this one first."
  @spec cluster_status() :: [map()]
  def cluster_status do
    nodes = [node() | Node.list()]

    nodes
    |> :erpc.multicall(__MODULE__, :node_status, [], 5_000)
    |> Enum.zip(nodes)
    |> Enum.map(fn
      {{:ok, s}, _} -> s
      {_, n} -> %{node: to_string(n), bundle_id: nil, version: nil, error: "no answer"}
    end)
  end

  @doc "The directory bundles are extracted into: `<KET_DATA_DIR>/docs` (`config :ket, Ket.Docs, data_dir:`)."
  @spec dir() :: String.t()
  def dir do
    base =
      Application.get_env(:ket, Ket.Docs, [])[:data_dir] ||
        Application.get_env(:ket, :boot, [])[:data_dir] || "/var/lib/ket"

    Path.join(base, "docs")
  end

  # -- server -------------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    Remote.init_table()
    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, %{error: nil}, if(opts[:load], do: {:continue, :load}, else: :hibernate)}
  end

  @impl true
  def handle_continue(:load, state) do
    {:noreply, apply_info(info(Bundles.active_row()), state)}
  rescue
    e ->
      Logger.warning("docs store: active bundle not loaded: #{Exception.message(e)}")
      {:noreply, state}
  end

  @impl true
  def handle_call({:swap, info}, _from, state) do
    state = apply_info(info, state)
    reply = if state.error, do: {:error, state.error}, else: {:ok, active()}
    {:reply, reply, state}
  end

  def handle_call(:error, _from, state), do: {:reply, state.error, state}

  @impl true
  def handle_info({:docs_active, info}, state), do: {:noreply, apply_info(info, state)}
  def handle_info(_msg, state), do: {:noreply, state}

  defp apply_info(nil, state) do
    put(nil)
    %{state | error: nil}
  end

  defp apply_info(%{sha256: sha} = info, state) do
    if match?(%{sha256: ^sha}, active()) do
      %{state | error: nil}
    else
      case extract(info) do
        {:ok, root} ->
          put(Map.put(info, :root, root))
          prune(sha)
          %{state | error: nil}

        {:error, reason} ->
          Logger.warning("docs store: bundle #{info.id} not activated: #{reason}")
          %{state | error: reason}
      end
    end
  end

  defp put(value) do
    old = :persistent_term.get(@key, nil)

    if old != value do
      :persistent_term.put(@key, value)
      # the old tree's index and llms-full texts would otherwise stay in memory until restart
      if old && old.root != (value && value.root), do: Ket.Docs.forget(old.root)
    end

    :ok
  end

  # the target is our own data directory and a hex sha256; entries were checked by Bundles.check_tar/1
  # sobelow_skip ["Traversal.FileModule"]
  defp extract(%{sha256: sha}) do
    root = Path.join(dir(), sha)

    if File.exists?(Path.join(root, @marker)) do
      {:ok, root}
    else
      with true <- sha =~ ~r/\A[0-9a-f]{64}\z/ || {:error, "bad sha256"},
           {:ok, bin} <- fetch(sha),
           true <- Bundles.sha256(bin) == sha || {:error, "sha256 mismatch"},
           {:ok, %{tar: tar}} <- checked(bin) do
        unpack(tar, root)
      end
    end
  end

  defp checked(bin) do
    case Bundles.check_tar(bin) do
      {:ok, _} = ok -> ok
      {:error, e} -> {:error, e.message}
    end
  end

  defp fetch(sha) do
    case Ket.Storage.get(Bundle.object_key(sha)) do
      {:ok, bin} -> {:ok, bin}
      {:error, _} -> {:error, "the bundle object is missing"}
    end
  end

  # the tar was inflated under a cap and every entry checked (Bundles.check_tar) before this extract
  # sobelow_skip ["Traversal.FileModule", "DOS.Tar"]
  defp unpack(tar, root) do
    tmp = root <> ".tmp-#{System.unique_integer([:positive])}"
    File.rm_rf(tmp)

    with :ok <- File.mkdir_p(tmp),
         :ok <- :erl_tar.extract({:binary, tar}, [{:cwd, String.to_charlist(tmp)}]),
         :ok <- File.write(Path.join(tmp, @marker), ""),
         _ <- File.rm_rf(root),
         :ok <- File.rename(tmp, root) do
      {:ok, root}
    else
      error ->
        File.rm_rf(tmp)
        {:error, "extract failed: #{inspect(error)}"}
    end
  end

  # extracted trees other than the active one are removed (the tarballs stay in storage)
  # sobelow_skip ["Traversal.FileModule"]
  defp prune(keep) do
    case File.ls(dir()) do
      {:ok, names} ->
        for n <- names, n != keep, n =~ ~r/\A[0-9a-f]{64}\z/, do: File.rm_rf(Path.join(dir(), n))
        :ok

      _ ->
        :ok
    end
  end
end
