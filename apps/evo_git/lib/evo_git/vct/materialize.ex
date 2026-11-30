defmodule EvoGit.VCT.Materialize do
  @moduledoc """
  Internal helper of `EvoGit.VCT` that materializes links under the VCT root.

  The link ROW is authoritative; the physical tree is a DERIVED best-effort
  mirror. Every filesystem step is best effort: a failure logs at most ONE
  warning and still answers `:ok`, so a read-only or symlink-less host never
  breaks a mutation or boot.

  Rules:

    * A project/reserved link's physical path is a SYMLINK to the link's OS
      path: the same target is a no-op, a different target is re-pointed, and a
      real file/directory already in the way is left untouched.
    * A workspace's physical path is a REAL DIRECTORY holding one symlink per
      resolved member in stored order; `:missing` and `:nested` members are
      skipped.
    * A point nested deeper than two segments only gets its parent directories.
    * Materialization NEVER follows a symlink and never writes inside a
      symlinked parent, so it can never mutate a linked project.
    * Nothing is ever deleted except a SYMLINK this module owns (a workspace
      directory's direct symlink children are removed, then the empty directory
      itself is best-effort removed) — a real file or directory tree is never
      deleted or recursed into.
  """

  require Logger

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table

  @symlink_unavailable_key {__MODULE__, :symlink_unavailable}

  @protected_top_level [".git", ".gitignore", "CONTEXT.md", "projects", "workspaces"]

  @doc false
  @spec reconcile([Link.t()], String.t()) :: :ok
  def reconcile(links, root_dir) when is_list(links) and is_binary(root_dir) do
    Enum.each(links, &materialize(&1, root_dir, links))
    prune(root_dir, links)
    :ok
  end

  def reconcile(_links, _root_dir), do: :ok

  @doc false
  @spec materialize(Link.t(), String.t()) :: :ok
  def materialize(%Link{} = link, root_dir) when is_binary(root_dir),
    do: do_materialize(link, root_dir, nil)

  def materialize(_link, _root_dir), do: :ok

  @doc false
  @spec materialize(Link.t(), String.t(), [Link.t()]) :: :ok
  def materialize(%Link{} = link, root_dir, links) when is_binary(root_dir) and is_list(links),
    do: do_materialize(link, root_dir, links)

  def materialize(_link, _root_dir, _links), do: :ok

  @doc false
  @spec forget_link(Link.t() | term(), String.t()) :: :ok
  def forget_link(link_or_point, root_dir) when is_binary(root_dir) do
    case forget_target(link_or_point) do
      {:ok, point, workspace?} ->
        case resolve_point(root_dir, point) do
          {:ok, physical, _segments} -> remove_objects(physical, workspace?)
          {:error, :invalid_point} -> :ok
        end

      :error ->
        :ok
    end
  end

  def forget_link(_link_or_point, _root_dir), do: :ok

  @doc false
  @spec delete_workspace(term(), String.t()) :: :ok
  def delete_workspace(point, root_dir) when is_binary(root_dir) do
    # Only a workspace's OWN physical directory `<root>/workspaces/<slug>` is a
    # deletion target; anything else (a nested point, a project link) is left
    # alone.
    case resolve_point(root_dir, point) do
      {:ok, physical, ["workspaces", _slug]} -> remove_workspace_with_context(physical)
      _other -> :ok
    end
  end

  def delete_workspace(_point, _root_dir), do: :ok

  # Removes the workspace directory's direct child SYMLINKS, a regular
  # `CONTEXT.md` file (never a directory) and then the empty directory itself,
  # all best effort.
  defp remove_workspace_with_context(physical) do
    case File.lstat(physical) do
      {:ok, %File.Stat{type: :directory}} ->
        remove_child_symlinks(physical)
        remove_workspace_context(physical)
        drop_empty_dir(physical)
        :ok

      _other ->
        :ok
    end
  end

  defp remove_workspace_context(dir) do
    path = Path.join(dir, "CONTEXT.md")

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        case File.rm(path) do
          :ok -> :ok
          {:error, reason} -> warn("cannot remove #{path}: #{inspect(reason)}")
        end

      _other ->
        :ok
    end
  end

  ## Materialization

  defp do_materialize(%Link{point: point} = link, root_dir, links) do
    case resolve_point(root_dir, point) do
      {:ok, _physical, []} ->
        :ok

      {:ok, _physical, segments} when length(segments) > 2 ->
        _ = ensure_parent_dirs(root_dir, Enum.drop(segments, -1))
        :ok

      {:ok, physical, segments} ->
        materialize_link(link, physical, segments, root_dir, links)

      {:error, :invalid_point} ->
        warn("cannot materialize #{inspect(point)}: invalid point")
        :ok
    end
  end

  defp resolve_point(root_dir, point) do
    with {:ok, physical} <- VctPath.physical_path(root_dir, point),
         {:ok, canonical} <- VctPath.canonical(point),
         {:ok, %VctPath{segments: segments}} <- VctPath.parse(canonical) do
      {:ok, physical, segments}
    else
      _reason -> {:error, :invalid_point}
    end
  end

  defp materialize_link(link, physical, segments, root_dir, links) do
    if Link.workspace?(link) do
      materialize_workspace(link, physical, segments, root_dir, links)
    else
      materialize_symlink(link, physical, segments, root_dir)
    end
  end

  defp materialize_symlink(%Link{path: target}, physical, segments, root_dir)
       when is_binary(target) do
    case ensure_parent_dirs(root_dir, Enum.drop(segments, -1)) do
      {:ok, _parent} -> place_symlink(physical, target)
      :error -> :ok
    end
  end

  defp materialize_symlink(_link, _physical, _segments, _root_dir), do: :ok

  defp materialize_workspace(link, physical, segments, root_dir, links) do
    case ensure_parent_dirs(root_dir, Enum.drop(segments, -1)) do
      {:ok, _parent} ->
        case ensure_workspace_dir(physical) do
          :ok -> sync_members(link, physical, links)
          :error -> :ok
        end

      :error ->
        :ok
    end
  end

  defp ensure_workspace_dir(physical) do
    case File.lstat(physical) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:ok, %File.Stat{type: type}} ->
        warn("leaving existing #{inspect(type)} at workspace path #{physical}")
        :error

      {:error, :enoent} ->
        case File.mkdir(physical) do
          :ok ->
            :ok

          {:error, reason} ->
            warn("cannot create workspace directory #{physical}: #{inspect(reason)}")
            :error
        end

      {:error, reason} ->
        warn("cannot inspect workspace path #{physical}: #{inspect(reason)}")
        :error
    end
  end

  ## Parent directories

  # Ensures every given segment exists as a REAL directory below `root_dir`.
  # Stops (with one warning) at a symlink or a real non-directory, so nothing is
  # ever created inside a symlinked parent.
  defp ensure_parent_dirs(root_dir, segments) do
    Enum.reduce_while(segments, {:ok, root_dir}, fn segment, {:ok, dir} ->
      next = Path.join(dir, segment)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} ->
          {:cont, {:ok, next}}

        {:error, :enoent} ->
          case File.mkdir(next) do
            :ok ->
              {:cont, {:ok, next}}

            {:error, reason} ->
              warn("cannot create directory #{next}: #{inspect(reason)}")
              {:halt, :error}
          end

        {:ok, %File.Stat{type: type}} ->
          warn("refusing to materialize inside #{next}: existing #{inspect(type)}")
          {:halt, :error}

        {:error, reason} ->
          warn("cannot inspect #{next}: #{inspect(reason)}")
          {:halt, :error}
      end
    end)
  end

  ## Symlinks

  defp place_symlink(physical, target) do
    case File.lstat(physical) do
      {:error, :enoent} ->
        create_symlink(physical, target)

      {:ok, %File.Stat{type: :symlink}} ->
        repoint_if_needed(physical, target)

      {:ok, %File.Stat{type: type}} ->
        warn("leaving existing #{inspect(type)} at #{physical}")
        :ok

      {:error, reason} ->
        warn("cannot inspect #{physical}: #{inspect(reason)}")
        :ok
    end
  end

  defp repoint_if_needed(physical, target) do
    case File.read_link(physical) do
      {:ok, ^target} ->
        :ok

      {:ok, _other} ->
        case File.rm(physical) do
          :ok ->
            create_symlink(physical, target)

          {:error, reason} ->
            warn("cannot repoint symlink #{physical}: #{inspect(reason)}")
            :ok
        end

      {:error, reason} ->
        warn("cannot read symlink #{physical}: #{inspect(reason)}")
        :ok
    end
  end

  defp create_symlink(physical, target) do
    case File.ln_s(target, physical) do
      :ok -> :ok
      {:error, reason} -> symlink_unavailable(physical, target, reason)
    end
  end

  # `File.ln_s/2` failing at the host level (e.g. Windows without the symlink
  # privilege) degrades the VCT to metadata-only mode: log ONCE per BEAM for
  # that failure class and stay silent for every further symlink.
  defp symlink_unavailable(physical, target, reason) do
    case :persistent_term.get(@symlink_unavailable_key, false) do
      true ->
        :ok

      false ->
        :persistent_term.put(@symlink_unavailable_key, true)

        warn(
          "cannot create symlink #{physical} -> #{target}: #{inspect(reason)} " <>
            "(materialization is metadata-only)"
        )

        :ok
    end
  end

  ## Workspace members

  defp sync_members(_link, _physical, nil), do: :ok

  defp sync_members(link, physical, links) do
    Enum.each(member_names(link, links), fn {name, target} ->
      place_symlink(Path.join(physical, name), target)
    end)

    :ok
  end

  # Returns `[{name, target}]` in STORED member order, skipping `:missing` and
  # `:nested` members and any resolved member without an OS path.
  defp member_names(%Link{members: members}, links) when is_list(members) do
    {pairs, _seen} =
      Enum.reduce(members, {[], MapSet.new()}, fn ref, {acc, seen} ->
        case Table.member_link(links, ref) do
          {:ok, %Link{path: target} = member} when is_binary(target) ->
            name = member_name(member, seen)
            {[{name, target} | acc], MapSet.put(seen, name)}

          _missing_or_nested ->
            {acc, seen}
        end
      end)

    Enum.reverse(pairs)
  end

  defp member_names(_link, _links), do: []

  defp member_name(%Link{} = member, seen) do
    member
    |> member_base_name()
    |> sanitize_name()
    |> dedupe_name(seen, 1)
  end

  # The display name wins when non-blank; otherwise the LAST SEGMENT of the
  # member's point names the object.
  defp member_base_name(%Link{name: name, point: point}) when is_binary(name) do
    if String.trim(name) == "", do: last_point_segment(point), else: name
  end

  defp member_base_name(%Link{point: point}), do: last_point_segment(point)

  defp sanitize_name(raw) do
    name =
      (raw || "")
      |> to_string()
      |> String.replace(~r{[/\\]}, "_")
      |> String.replace(~r/[\x00-\x1F\x7F]/, "")
      |> String.trim()

    if name in ["", ".", ".."], do: "member", else: name
  end

  defp last_point_segment(point) when is_binary(point) do
    case VctPath.parse(point) do
      {:ok, %VctPath{segments: segments}} -> List.last(segments)
      {:error, _reason} -> nil
    end
  end

  defp last_point_segment(_point), do: nil

  defp dedupe_name(base, seen, counter) do
    candidate = if counter == 1, do: base, else: base <> "-" <> Integer.to_string(counter)

    if MapSet.member?(seen, candidate) do
      dedupe_name(base, seen, counter + 1)
    else
      candidate
    end
  end

  ## Forget

  defp forget_target(%Link{point: point} = link), do: {:ok, point, Link.workspace?(link)}
  defp forget_target(point) when is_binary(point), do: {:ok, point, Table.workspace_point?(point)}
  defp forget_target(_other), do: :error

  defp remove_objects(physical, workspace?) do
    case File.read_link(physical) do
      {:ok, _target} -> remove_symlink(physical)
      {:error, _reason} -> remove_workspace(physical, workspace?)
    end
  end

  defp remove_symlink(physical) do
    case File.rm(physical) do
      :ok ->
        :ok

      {:error, reason} ->
        warn("cannot remove symlink #{physical}: #{inspect(reason)}")
        :ok
    end
  end

  defp remove_workspace(physical, true) do
    case File.lstat(physical) do
      {:ok, %File.Stat{type: :directory}} ->
        remove_child_symlinks(physical)
        drop_empty_dir(physical)

      _other ->
        :ok
    end
  end

  defp remove_workspace(_physical, _workspace?), do: :ok

  defp remove_child_symlinks(dir) do
    list_children(dir, fn child ->
      path = Path.join(dir, child)

      case File.read_link(path) do
        {:ok, _target} -> remove_symlink(path)
        {:error, _reason} -> :ok
      end
    end)
  end

  defp drop_empty_dir(dir) do
    case File.rmdir(dir) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  ## Pruning

  defp prune(root_dir, links) do
    prune_top_level(root_dir, links)
    prune_projects(root_dir, links)
    prune_workspaces(root_dir, links)
    :ok
  end

  defp prune_top_level(root_dir, links) do
    expected = expected_top_level_names(links)
    protected = MapSet.new(@protected_top_level)

    list_children(root_dir, fn child ->
      path = Path.join(root_dir, child)

      cond do
        MapSet.member?(protected, child) -> :ok
        MapSet.member?(expected, child) -> :ok
        symlink?(path) -> remove_symlink(path)
        true -> :ok
      end
    end)
  end

  defp expected_top_level_names(links) do
    Enum.reduce(links, MapSet.new(), fn %Link{point: point}, acc ->
      case VctPath.parse(point) do
        {:ok, %VctPath{segments: [name]}} -> MapSet.put(acc, name)
        _other -> acc
      end
    end)
  end

  defp prune_projects(root_dir, links) do
    projects = Path.join(root_dir, "projects")

    list_children(projects, fn child ->
      path = Path.join(projects, child)
      point = "vct:///projects/" <> child

      cond do
        Table.find_by_point(links, point) -> :ok
        symlink?(path) -> remove_symlink(path)
        true -> :ok
      end
    end)
  end

  defp prune_workspaces(root_dir, links) do
    workspaces = Path.join(root_dir, "workspaces")

    list_children(workspaces, fn child ->
      path = Path.join(workspaces, child)
      point = "vct:///workspaces/" <> child
      prune_workspace(path, point, links)
    end)
  end

  defp prune_workspace(path, point, links) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        case Table.find_by_point(links, point) do
          %Link{} = link -> prune_known_workspace(path, link, links)
          nil -> remove_workspace_dir(path)
        end

      _other ->
        :ok
    end
  end

  defp prune_known_workspace(path, link, links) do
    expected =
      link
      |> member_names(links)
      |> MapSet.new(fn {name, _target} -> name end)

    list_children(path, fn child ->
      member_path = Path.join(path, child)

      cond do
        MapSet.member?(expected, child) -> :ok
        symlink?(member_path) -> remove_symlink(member_path)
        true -> :ok
      end
    end)
  end

  defp remove_workspace_dir(path) do
    remove_child_symlinks(path)
    drop_empty_dir(path)
  end

  ## Filesystem helpers

  defp list_children(dir, fun) do
    case File.ls(dir) do
      {:ok, children} ->
        Enum.each(children, fun)
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        warn("cannot list #{dir}: #{inspect(reason)}")
        :ok
    end
  end

  defp symlink?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} -> true
      _other -> false
    end
  end

  defp warn(message), do: Logger.warning("VCT: " <> message)
end
