defmodule Ket.Cluster.Skew do
  @moduledoc """
  Version skew guard (08 §6): nodes on release N and N-1 (minor) interoperate during a rolling upgrade; a node whose
  release differs in major, or by more than one minor, is disconnected as soon as it connects (and again whenever
  libcluster reconnects it), with an error log naming both versions. A peer that cannot answer its version (an
  older release without this module) is kept.
  """
  use GenServer
  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "This node's release version."
  @spec version() :: String.t()
  def version, do: to_string(Application.spec(:ket, :vsn) || "0.0.0")

  @doc "Whether releases `a` and `b` may run in one cluster: same major, minors at most one apart."
  @spec compatible?(String.t(), String.t()) :: boolean()
  def compatible?(a, b) do
    case {parse(a), parse(b)} do
      {{ma, mi_a}, {ma, mi_b}} -> abs(mi_a - mi_b) <= 1
      {{_, _}, {_, _}} -> false
      # an unparsable version (a dev build): no opinion
      _ -> true
    end
  end

  defp parse(v) do
    case Version.parse(v) do
      {:ok, %Version{major: ma, minor: mi}} -> {ma, mi}
      :error -> nil
    end
  end

  @impl true
  def init(opts) do
    :ok = :net_kernel.monitor_nodes(true)

    {:ok,
     %{
       version: Keyword.get(opts, :version, version()),
       remote: Keyword.get(opts, :remote, &remote/1)
     }}
  end

  @impl true
  def handle_info({:nodeup, node}, st) do
    case st.remote.(node) do
      {:ok, theirs} ->
        unless compatible?(st.version, theirs) do
          Logger.error(
            "node #{node} runs Ket #{theirs}, this node #{st.version}: more than one minor apart, disconnected (upgrade one minor at a time)"
          )

          Node.disconnect(node)
        end

      :error ->
        :ok
    end

    {:noreply, st}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  defp remote(node) do
    {:ok, :erpc.call(node, __MODULE__, :version, [], 5_000)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
