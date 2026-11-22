defmodule Ket.Scripts.Runtime.Cgroup do
  @moduledoc """
  Makes `/sys/fs/cgroup/ket/wd` a subtree MuonTrap can create per-process cgroups under (S5).

  Only inside a private cgroup namespace (this process sits at its root, `0::/`), which is Docker's default on
  cgroup v2: remount the cgroup fs read-write (needs CAP_SYS_ADMIN), move every process of the namespace root into
  `init` (cgroup v2 forbids controllers on a cgroup that holds processes) and enable `memory cpu pids` down to the
  base. Anywhere else nothing is touched and `{:error, reason}` is returned.
  """
  @root "/sys/fs/cgroup"
  @ctrl "+memory +cpu +pids"

  @spec delegate(String.t()) :: :ok | {:error, String.t()}
  def delegate(base \\ "ket/wd") do
    case File.read("/proc/self/cgroup") do
      {:ok, own} when own in ["0::/\n", "0::/init\n"] -> do_delegate(base)
      {:ok, _} -> {:error, "not at the root of a private cgroup v2 namespace"}
      {:error, _} -> {:error, "no cgroup v2"}
    end
  end

  # fixed cgroup v2 paths, base from operator config; mount found on PATH with fixed args
  # sobelow_skip ["CI.System", "Traversal.FileModule"]
  defp do_delegate(base) do
    if File.touch(Path.join(@root, "cgroup.procs")) != :ok do
      mount =
        System.find_executable("mount") ||
          raise "no mount binary to remount the cgroup fs read-write"

      {_, 0} = System.cmd(mount, ["-o", "remount,rw", @root], stderr_to_stdout: true)
    end

    File.mkdir_p!(Path.join(@root, "init"))

    for pid <- @root |> Path.join("cgroup.procs") |> File.read!() |> String.split(),
        do: File.write(Path.join(@root, "init/cgroup.procs"), pid)

    File.write!(Path.join(@root, "cgroup.subtree_control"), @ctrl)

    for dir <- base |> Path.split() |> Enum.scan(@root, &Path.join(&2, &1)) do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "cgroup.subtree_control"), @ctrl)
    end

    :ok
  rescue
    e -> {:error, Exception.message(e)}
  end
end
