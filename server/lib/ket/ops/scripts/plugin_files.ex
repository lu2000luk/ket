defmodule Ket.Ops.PluginFiles.Files do
  @moduledoc false
  # Elixir source files (.ex/.exs) under KET_PLUGINS_DIR, edited from the dashboard when
  # KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS is true. Paths are relative, plain names per segment, and must resolve
  # inside the directory with symlinks followed (`Path.safe_relative/2`). The plugin loader loads compiled apps
  # (`<app>/ebin`) only: a saved source is not compiled or loaded; build it, then plugins.reload.
  alias Ket.Error
  alias Ket.Scripts.ElixirHooks
  alias OpenApiSpex.Schema

  @max_bytes 1_048_576
  @max_files 2_000
  @segment ~r/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/

  @doc false
  def max_bytes, do: @max_bytes

  @doc "Whether the dashboard may edit plugin sources (`KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS`)."
  def allowed?,
    do: Application.get_env(:ket, :boot, [])[:allow_dashboard_upload_elixir_plugins] == true

  @doc "The plugins directory, when editing is allowed and it is set."
  def root do
    cond do
      not allowed?() ->
        {:error,
         Error.new(
           :unavailable,
           "editing plugin files from the dashboard is turned off (KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS=false)"
         )}

      dir = ElixirHooks.plugins_dir() ->
        {:ok, Path.expand(dir)}

      true ->
        {:error, Error.new(:unavailable, "no plugin directory is configured (KET_PLUGINS_DIR)")}
    end
  end

  @doc "`{root, absolute path}` of a relative `.ex`/`.exs` path confined to the plugins directory."
  def resolve(rel) do
    with {:ok, root} <- root() do
      segments = String.split(rel || "", "/")

      with true <- Enum.all?(segments, &Regex.match?(@segment, &1)),
           true <- Path.extname(rel) in [".ex", ".exs"],
           {:ok, safe} <- Path.safe_relative(rel, root) do
        {:ok, Path.join(root, safe)}
      else
        _ ->
          {:error,
           Error.new(
             :invalid_input,
             "path: expected a relative .ex or .exs path inside KET_PLUGINS_DIR, got #{inspect(rel)}"
           )}
      end
    end
  end

  # a regular file (never a symlink, a directory or a device)
  @doc false
  def regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  # paths are confined by resolve/1 above
  # sobelow_skip ["Traversal.FileModule"]
  @doc false
  def list do
    with {:ok, root} <- root() do
      files =
        Path.join(root, "**/*.{ex,exs}")
        |> Path.wildcard()
        |> Enum.map(&Path.relative_to(&1, root))
        |> Enum.filter(&match?({:ok, _}, resolve(&1)))
        |> Enum.take(@max_files)
        |> Enum.flat_map(&entry(root, &1))

      {:ok, %{dir: root, files: files}}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp entry(root, rel) do
    case File.lstat(Path.join(root, rel), time: :posix) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} ->
        [%{path: rel, size: size, modified_at: DateTime.from_unix!(mtime)}]

      _ ->
        []
    end
  end

  @doc false
  def check_content(content) do
    cond do
      not is_binary(content) or not String.valid?(content) ->
        {:error, Error.new(:invalid_input, "content: expected UTF-8 text")}

      byte_size(content) > @max_bytes ->
        {:error, Error.new(:payload_too_large, "content: at most #{@max_bytes} bytes")}

      true ->
        :ok
    end
  end

  @doc false
  def not_found(rel), do: {:error, Error.new(:not_found, "no plugin file #{rel}")}

  @doc false
  def io_error(reason),
    do: {:error, Error.new(:internal, "file error: #{:file.format_error(reason)}")}

  @doc false
  def input(title, props, required),
    do: %{
      title: title,
      type: :object,
      properties:
        Map.put(props, :org_id, %Schema{type: :string, description: "Org id (`org_...`)"}),
      required: [:org_id | required],
      additionalProperties: false
    }

  @doc false
  def path_prop,
    do: %Schema{type: :string, description: "relative .ex/.exs path in KET_PLUGINS_DIR"}

  @doc false
  def example,
    do: %{path: "ket_ldap/lib/ket_ldap.ex", size: 2048, modified_at: "2026-12-01T10:00:00Z"}

  @doc false
  def gate_note,
    do:
      "Instance admin only, audited; unavailable unless KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS is true and " <>
        "KET_PLUGINS_DIR is set."
end

defmodule Ket.Ops.PluginFiles.PluginFile do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "PluginFile",
    type: :object,
    properties: %{
      path: %Schema{type: :string, description: "relative to KET_PLUGINS_DIR"},
      size: %Schema{type: :integer},
      modified_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.PluginFiles.List do
  @moduledoc "Op `plugin_files.list`."
  alias Ket.Ops.PluginFiles.Files
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Files.input("PluginFilesListInput", %{}, []))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PluginFilesListOutput",
      type: :object,
      properties: %{
        dir: %Schema{type: :string, description: "KET_PLUGINS_DIR"},
        files: %Schema{type: :array, items: Ket.Ops.PluginFiles.PluginFile}
      }
    })
  end

  use Ket.Op,
    name: "plugin_files.list",
    summary: "List the Elixir source files in the plugins directory",
    description:
      "The .ex/.exs files under KET_PLUGINS_DIR (recursive, symlinks skipped): path, size, modified_at. " <>
        Files.gate_note(),
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/plugins/files"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :scripts,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{dir: "/var/lib/ket/plugins", files: [Files.example()]},
        note: "one source"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: Files.list()
end

defmodule Ket.Ops.PluginFiles.Get do
  @moduledoc "Op `plugin_files.get`."
  alias Ket.Ops.PluginFiles.Files
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Files.input("PluginFilesGetInput", %{path: Files.path_prop()}, [:path]))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PluginFilesGetOutput",
      type: :object,
      properties: %{path: %Schema{type: :string}, content: %Schema{type: :string}}
    })
  end

  use Ket.Op,
    name: "plugin_files.get",
    summary: "Read an Elixir source file of the plugins directory",
    description: "The text of one .ex/.exs file under KET_PLUGINS_DIR. " <> Files.gate_note(),
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/plugins/files/content"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :scripts,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", path: "ket_ldap/lib/ket_ldap.ex"},
        output: %{path: "ket_ldap/lib/ket_ldap.ex", content: "defmodule KetLdap do\nend\n"},
        note: "read one"
      }
    ]

  # paths are confined by Files.resolve/1
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def run(_actor, input, _opts) do
    with {:ok, path} <- Files.resolve(input.path) do
      with true <- Files.regular?(path), {:ok, content} <- File.read(path) do
        {:ok, %{path: input.path, content: content}}
      else
        false -> Files.not_found(input.path)
        {:error, reason} -> Files.io_error(reason)
      end
    end
  end
end

defmodule Ket.Ops.PluginFiles.Put do
  @moduledoc "Op `plugin_files.put`."
  alias Ket.Ops.PluginFiles.Files
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Files.input(
        "PluginFilesPutInput",
        %{
          path: Files.path_prop(),
          content: %Schema{type: :string, description: "UTF-8 text, at most 1 MiB"}
        },
        [:path, :content]
      )
    )
  end

  use Ket.Op,
    name: "plugin_files.put",
    summary: "Upload or replace an Elixir source file in the plugins directory",
    description:
      "Writes one .ex/.exs file under KET_PLUGINS_DIR (created with its directories, or replaced), at most 1 MiB " <>
        "of UTF-8. The loader loads compiled apps only: build the plugin, then plugins.reload. " <>
        Files.gate_note(),
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Ket.Ops.PluginFiles.PluginFile,
    http: {:put, "/api/v1/orgs/:org_id/plugins/files"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :scripts,
    idempotent: true,
    sensitive: true,
    sensitive_inputs: [:content],
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          path: "ket_ldap/lib/ket_ldap.ex",
          content: "defmodule KetLdap do\nend\n"
        },
        output: Files.example(),
        note: "upload a source"
      }
    ]

  # paths are confined by Files.resolve/1
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def run(_actor, input, _opts) do
    with {:ok, path} <- Files.resolve(input.path),
         :ok <- Files.check_content(input.content) do
      with false <- File.exists?(path) and not Files.regular?(path),
           :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(path, input.content),
           {:ok, stat} <- File.stat(path, time: :posix) do
        {:ok, %{path: input.path, size: stat.size, modified_at: DateTime.from_unix!(stat.mtime)},
         %{path: [nil, input.path], size: [nil, stat.size]}}
      else
        true -> {:error, Ket.Error.new(:conflict, "#{input.path} is not a regular file")}
        {:error, reason} -> Files.io_error(reason)
      end
    end
  end
end

defmodule Ket.Ops.PluginFiles.Rename do
  @moduledoc "Op `plugin_files.rename`."
  alias Ket.Ops.PluginFiles.Files

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Files.input(
        "PluginFilesRenameInput",
        %{path: Files.path_prop(), to: Files.path_prop()},
        [:path, :to]
      )
    )
  end

  use Ket.Op,
    name: "plugin_files.rename",
    summary: "Rename or move an Elixir source file in the plugins directory",
    description:
      "Renames one .ex/.exs file under KET_PLUGINS_DIR to `to` (also .ex/.exs, inside the directory; never " <>
        "overwrites). " <> Files.gate_note(),
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Ket.Ops.PluginFiles.PluginFile,
    http: {:post, "/api/v1/orgs/:org_id/plugins/files/rename"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :scripts,
    sensitive: true,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          path: "ket_ldap/lib/old.ex",
          to: "ket_ldap/lib/ket_ldap.ex"
        },
        output: Files.example(),
        note: "rename"
      }
    ]

  # paths are confined by Files.resolve/1
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def run(_actor, input, _opts) do
    with {:ok, from} <- Files.resolve(input.path),
         {:ok, to} <- Files.resolve(input.to) do
      cond do
        not Files.regular?(from) ->
          Files.not_found(input.path)

        File.exists?(to) ->
          {:error, Ket.Error.new(:conflict, "#{input.to} already exists")}

        true ->
          rename(from, to, input)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp rename(from, to, input) do
    with :ok <- File.mkdir_p(Path.dirname(to)),
         :ok <- File.rename(from, to),
         {:ok, stat} <- File.stat(to, time: :posix) do
      {:ok, %{path: input.to, size: stat.size, modified_at: DateTime.from_unix!(stat.mtime)},
       %{path: [input.path, input.to]}}
    else
      {:error, reason} -> Files.io_error(reason)
    end
  end
end

defmodule Ket.Ops.PluginFiles.Delete do
  @moduledoc "Op `plugin_files.delete`."
  alias Ket.Ops.PluginFiles.Files
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Files.input("PluginFilesDeleteInput", %{path: Files.path_prop()}, [:path]))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PluginFilesDeleteOutput",
      type: :object,
      properties: %{path: %Schema{type: :string}}
    })
  end

  use Ket.Op,
    name: "plugin_files.delete",
    summary: "Delete an Elixir source file from the plugins directory",
    description: "Deletes one .ex/.exs file under KET_PLUGINS_DIR. " <> Files.gate_note(),
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/orgs/:org_id/plugins/files"},
    risk: :destructive,
    exposure: [:rest, :mcp],
    toolset: :scripts,
    sensitive: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", path: "ket_ldap/lib/old.ex"},
        output: %{path: "ket_ldap/lib/old.ex"},
        note: "delete"
      }
    ]

  # paths are confined by Files.resolve/1
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def run(_actor, input, _opts) do
    with {:ok, path} <- Files.resolve(input.path) do
      with true <- Files.regular?(path), :ok <- File.rm(path) do
        {:ok, %{path: input.path}, %{path: [input.path, nil]}}
      else
        false -> Files.not_found(input.path)
        {:error, reason} -> Files.io_error(reason)
      end
    end
  end
end
