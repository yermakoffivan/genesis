defmodule EvoGit.VCT.TaskLinkage do
  @moduledoc """
  BOOT linkage of legacy project TASKS to the workspace that groups their project.

  Under the workspace model a workspace GROUPS one or more projects (git
  repositories), but a task stored before that model still names its repository
  by OS path only (`project_path`, with no
  `:workspace`/`:workspace_point`/`:vct_point` opts). This module annotates those
  rows so a workspace-scoped filter/overview can include them.

  The annotation is `tasks.linked_workspace_point` — ONE purely DESCRIPTIVE
  column (`EvoGit.Store.link_tasks_to_workspaces/2`). NOTHING here changes
  execution semantics: `opts` (where `:workspace` is the ONE execution-mode
  switch), `project_path` and `updated_at` are never written, so the task stays
  an ordinary repo task and keeps running exactly where it ran before.

  ## Planning is PURE

  `link_all/2` takes the ALREADY-DECODED `[%EvoGit.VCT.Link{}]` list from
  `EvoGit.VCT` state (`EvoGit.VCT.Links.load_table/1` is the decoding step) and
  plans `{os_path, workspace_point}` pairs without touching a process or the
  filesystem. The pair set is the UNION of two passes:

    1. the MEMBER pass — every WORKSPACE link contributes one `stored member
       path => workspace point` entry per member, the path coming from the
       stored `"path"` or, when that is absent, from the link the member's
       `"point"` resolves to (`EvoGit.VCT.Table.member_link/2`). This covers a
       repository that is a workspace member but was never registered as a
       project link (a hand-built workspace, a member added by path);
    2. the PROJECT pass — every PROJECT link whose NORMALIZED OS path is a
       member path contributes the pair with its STORED path spelling, the
       spelling the tasks' `project_path` column holds. The lookup map is keyed
       by `EvoGit.VCT.Table.normalize_os_path/1` (comparison form).

  The passes are deduped by the EXACT SQL value (a `Map` keyed by the stored
  path, `Map.put_new/3`), so a path named by two workspaces is annotated with
  the FIRST one only.

  `link_all/2` then makes exactly ONE store call. With no pairs it answers
  `{:ok, 0}` and makes NO store call at all.

  ## Idempotence

  Every pair is ONE `UPDATE … WHERE project_path = ? AND linked_workspace_point
  IS NULL AND <not already workspace-scoped>`, so a SECOND boot fills nothing
  new and reports `{:ok, 0}`; there is no other write here (no link row, no
  task row, no `updated_at`).

  ## Deliberate exclusions

    * a task that is ALREADY workspace-scoped (its opts carry a
      `$.workspace_point`, or a `$.vct_point` under `vct:///workspaces/…`) is
      never linked — that would be a second, contradictory source of truth;
    * a task whose `project_path` names no member of any workspace stays NULL;
    * a non-list link table, or a member/project without a usable path, plans
      nothing.

  `link_all_safe/2` is the boot entry point: ONE rescue/catch boundary, one
  logged warning, answer `{:ok, 0}` — boot must never fail because of linkage.
  """

  require Logger

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceEntry

  @doc """
  Plans the legacy-task → workspace pairs from `links` and writes them with ONE
  `EvoGit.Store.link_tasks_to_workspaces/2` call against `store`.

  `links` are ALREADY-DECODED `%EvoGit.VCT.Link{}` structs; a non-list plans
  nothing. Returns `{:ok, updated_count}` — the number of rows annotated by THIS
  call, so a re-run answers `{:ok, 0}` — or the store's `{:error, reason}`.
  """
  @spec link_all(term(), term()) :: {:ok, non_neg_integer()} | {:error, term()}
  def link_all(links, store) when is_list(links) do
    case plan(links) do
      [] -> {:ok, 0}
      pairs -> EvoGit.Store.link_tasks_to_workspaces(store, pairs)
    end
  end

  def link_all(_links, _store), do: {:ok, 0}

  @doc """
  Runs `link_all/2` behind ONE rescue/catch boundary, for boot.

  A planning raise, or a DEAD store (`GenServer.call/3` exits `:noproc`), is
  logged once and answers `{:ok, 0}` so the link table stays usable and boot
  never fails.
  """
  @spec link_all_safe(term(), term()) :: {:ok, non_neg_integer()} | {:error, term()}
  def link_all_safe(links, store) do
    link_all(links, store)
  rescue
    # Boot must never fail because of linkage; the link table stays usable.
    error ->
      Logger.warning("VCT: task→workspace linkage failed: #{Exception.message(error)}")
      {:ok, 0}
  catch
    # A dead/unregistered store exits the call instead of raising; the annotation
    # is best effort, so an absent store is skipped exactly like a failed plan.
    :exit, reason ->
      Logger.warning("VCT: task→workspace linkage failed: #{inspect(reason)}")
      {:ok, 0}
  end

  ## Planning

  defp plan(links) do
    coverage = coverage_map(links)

    links
    |> member_pairs()
    |> add_project_pairs(links, coverage)
    |> Map.to_list()
  end

  # The MEMBER pass: every workspace member resolved to an OS path contributes
  # `{that stored path, workspace point}`. The FIRST workspace naming an EXACT
  # path wins, so the annotation is deterministic.
  defp member_pairs(links) do
    links
    |> Table.workspace_links()
    |> Enum.reduce(%{}, fn workspace, acc -> absorb_member_pairs(links, workspace, acc) end)
  end

  defp absorb_member_pairs(links, %Link{} = workspace, acc) do
    links
    |> WorkspaceEntry.normalize_members(workspace.members)
    |> Enum.reduce(acc, fn ref, map ->
      put_member_pair(map, member_path(links, ref), workspace.point)
    end)
  end

  defp absorb_member_pairs(_links, _workspace, acc), do: acc

  defp put_member_pair(map, path, point) when is_binary(path) do
    if blank?(path), do: map, else: Map.put_new(map, path, point)
  end

  defp put_member_pair(map, _path, _point), do: map

  # The PROJECT pass: each project link whose normalized path a workspace
  # member covers contributes its STORED spelling.
  defp add_project_pairs(pairs, links, coverage) do
    links
    |> Table.project_links()
    |> Enum.reduce(pairs, fn link, map ->
      case pair(link, coverage) do
        nil -> map
        {path, point} -> Map.put_new(map, path, point)
      end
    end)
  end

  # `normalized member path => workspace point`. The FIRST workspace naming a
  # path wins: a repository reachable through two workspaces keeps the one the
  # table lists first, so the annotation is deterministic.
  defp coverage_map(links) do
    links
    |> Table.workspace_links()
    |> Enum.reduce(%{}, fn workspace, acc -> absorb_workspace(links, workspace, acc) end)
  end

  defp absorb_workspace(links, %Link{} = workspace, acc) do
    links
    |> WorkspaceEntry.normalize_members(workspace.members)
    |> Enum.reduce(acc, fn ref, map ->
      put_coverage(map, member_path(links, ref), workspace.point)
    end)
  end

  defp absorb_workspace(_links, _workspace, acc), do: acc

  defp put_coverage(map, path, point) when is_binary(path) do
    if blank?(path), do: map, else: Map.put_new(map, Table.normalize_os_path(path), point)
  end

  defp put_coverage(map, _path, _point), do: map

  # The ref's OWN `"path"` wins; a point-only ref (a legacy/hand-written member)
  # is resolved through the link it names, exactly like every other member read.
  defp member_path(links, ref) do
    case Map.get(ref, "path") do
      path when is_binary(path) -> path
      _point_only -> resolved_member_path(links, ref)
    end
  end

  defp resolved_member_path(links, ref) do
    case Table.member_link(links, ref) do
      {:ok, %Link{path: path}} when is_binary(path) -> path
      _missing_or_nested -> nil
    end
  end

  # The SQL value is the project link's STORED path — the tasks' `project_path`
  # column holds the same spelling — while the lookup key is its normalized
  # comparison form.
  defp pair(%Link{path: path}, coverage) when is_binary(path) do
    if blank?(path) do
      nil
    else
      case Map.get(coverage, Table.normalize_os_path(path)) do
        nil -> nil
        workspace_point -> {path, workspace_point}
      end
    end
  end

  defp pair(_link, _coverage), do: nil

  defp blank?(path), do: String.trim(path) == ""
end
