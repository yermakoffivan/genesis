defmodule EvoGit.AgentScheduler.WorktreeRegistry do
  @moduledoc """
  PURE data transforms over `EvoGit.AgentScheduler.WorktreeManager`'s `agents`
  map.

  One agent entry tracks ONE OR MANY worktrees. A workspace run
  (`docs/workspace-model.md` §3) creates one ordinary git worktree per member
  repository, so the entry carries:

    * `:worktrees` — EVERY tracked worktree, in creation order, the PRIMARY one
      first; each element is `%{worktree_path, repo_root, branch_name, base_sha}`;
    * the scalar keys `:worktree_path`, `:repo_root`, `:branch_name` and
      `:base_sha`, which MIRROR the primary element so every pre-workspace
      caller (salvage, checkpoint, reclaim, the rebuild path) keeps working
      unchanged.

  A non-workspace agent always tracks exactly one worktree, so `worktrees` holds
  one element and the mirrored scalars are that same worktree — behaviour is
  identical to the single-worktree shape. `:status` and `:monitor_ref` are
  owned by the manager and never touched here.

  SAFETY FILTER: `put/2` DROPS any element whose `worktree_path` is a VCT
  FRAMEWORK path — the framework repository itself, an ancestor of it, or
  anything under `<vct_root>/.genesis` outside the workers directory, as decided
  by the cheap TOTAL `EvoGit.AgentScheduler.WorkspaceWorktree.framework_root?/1`
  predicate. Such a path is never tracked, so no teardown can ever destroy the
  framework repository; an agent's own `<vct_root>/.genesis/workers/<worker>`
  worktree passes the filter and is tracked as usual. When the filter empties
  the list, `put/2` answers the entry unchanged (exactly like `put(info, [])`).

  Nothing else in this module performs I/O, spawns, or talks to a GenServer:
  every function is a total map transform, so the manager's message loop stays
  free of extra work. The ONE exception is that framework filter, which resolves
  the VCT root through the predicate's bounded read.
  """

  alias EvoGit.AgentScheduler.WorkspaceWorktree
  alias EvoGit.AgentScheduler.Worktrees

  @type worktree :: %{
          worktree_path: String.t() | nil,
          repo_root: String.t() | nil,
          branch_name: String.t() | nil,
          base_sha: String.t() | nil
        }

  @doc """
  One tracked-worktree element.
  """
  @spec worktree(String.t() | nil, String.t() | nil, String.t() | nil, String.t() | nil) ::
          worktree()
  def worktree(worktree_path, repo_root, branch_name, base_sha) do
    %{
      worktree_path: worktree_path,
      repo_root: repo_root || derive_repo_root(worktree_path),
      branch_name: blank_to_nil(branch_name),
      base_sha: blank_to_nil(base_sha)
    }
  end

  @doc """
  Normalizes a caller-supplied list of worktrees into tracked-worktree elements.

  Accepts an element that is ALREADY a worktree map (atom-keyed or string-keyed),
  or a tuple `{worktree_path, repo_root, branch_name}` / `{worktree_path,
  repo_root, branch_name, base_sha}`. Anything unusable is dropped (total), and
  a worktree without a path is never tracked (it can be neither reclaimed nor
  read).
  """
  @spec normalize(term()) :: [worktree()]
  def normalize(worktrees) when is_list(worktrees) do
    worktrees
    |> Enum.map(&normalize_one/1)
    |> Enum.reject(&is_nil/1)
  end

  def normalize(_worktrees), do: []

  defp normalize_one({path, root, branch}), do: normalize_one({path, root, branch, nil})

  defp normalize_one({path, root, branch, base}),
    do: tracked(worktree(path, root, branch, base))

  defp normalize_one(%{} = map) do
    tracked(
      worktree(
        field(map, :worktree_path) || field(map, :path),
        field(map, :repo_root) || field(map, :root),
        field(map, :branch_name) || field(map, :branch),
        field(map, :base_sha) || field(map, :base)
      )
    )
  end

  defp normalize_one(_other), do: nil

  defp tracked(%{worktree_path: path} = worktree) when is_binary(path) and path != "",
    do: worktree

  defp tracked(_worktree), do: nil

  # A path that belongs to the VCT framework repository itself is never tracked
  # (see the `moduledoc` / `put/2`). TOTAL: the predicate answers `false` for an
  # unusable path, so this never rejects an ordinary worktree.
  defp framework_path?(%{worktree_path: path}), do: WorkspaceWorktree.framework_root?(path)
  defp framework_path?(_worktree), do: false

  # One element per PATH, first occurrence wins: the primary worktree a
  # workspace run's durable row also lists among its members is tracked once, so
  # a rebuilt/registered entry can never destroy the same worktree twice.
  defp dedupe(worktrees) do
    {tracked, _seen} =
      Enum.reduce(worktrees, {[], MapSet.new()}, fn
        %{worktree_path: path} = worktree, {acc, seen} ->
          if MapSet.member?(seen, path) do
            {acc, seen}
          else
            {[worktree | acc], MapSet.put(seen, path)}
          end
      end)

    Enum.reverse(tracked)
  end

  @doc """
  Builds an agent entry from a list of worktrees: the primary (first) element is
  mirrored into the scalar keys and EVERY element is kept in `:worktrees`.

  Used both for a fresh registration (`create_worktree_for_agent/6`) and for the
  crash-restart rebuild, so both paths produce the same shape.

  A FRAMEWORK path (`WorkspaceWorktree.framework_root?/1`, a cheap TOTAL
  predicate) is DROPPED here, after `dedupe/1`: the VCT framework repository —
  its root, an ancestor of it, or anything under `<vct_root>/.genesis` outside
  the workers directory — is never tracked, hence never destroyed. When nothing
  survives the filter the answer is `agent_info` unchanged, exactly like
  `put(agent_info, [])`.
  """
  @spec put(map(), [worktree()]) :: map()
  def put(agent_info, []), do: agent_info

  def put(agent_info, worktrees) when is_list(worktrees) do
    tracked =
      worktrees
      |> dedupe()
      |> Enum.reject(&framework_path?/1)

    case tracked do
      [] ->
        agent_info

      [primary | _rest] ->
        agent_info
        |> Map.merge(primary)
        |> Map.put(:worktrees, tracked)
    end
  end

  @doc """
  Appends worktrees to an existing entry (a workspace run registering its
  members' worktrees after the primary one), preserving the entry's
  `:status`/`:monitor_ref` and its primary mirror.

  Idempotent per PATH: a worktree path already tracked by this agent is not
  added again, so a retried registration cannot double-destroy.
  """
  @spec append(map(), [worktree()]) :: map()
  def append(agent_info, worktrees) when is_list(worktrees) do
    existing = all(agent_info)
    known = MapSet.new(Enum.map(existing, & &1.worktree_path))

    {appended, _known} =
      Enum.reduce(worktrees, {[], known}, fn worktree, {acc, known} ->
        if MapSet.member?(known, worktree.worktree_path) do
          {acc, known}
        else
          {[worktree | acc], MapSet.put(known, worktree.worktree_path)}
        end
      end)

    put(agent_info, existing ++ Enum.reverse(appended))
  end

  def append(agent_info, _worktrees), do: agent_info

  @doc """
  Registers ADDITIONAL worktrees for an agent, as a PURE transform of the
  manager's `agents` map (the caller stores the answer).

  An existing entry keeps its `:status`/`:monitor_ref` and its primary mirror and
  gets the new worktrees appended (never twice, by path). An ABSENT entry means
  a manager restart lost the registration while the agent kept running: the
  answer tracks the worktrees anyway, so a later teardown still reclaims them,
  with `status: :live` and `monitor_ref: nil` (the agent's own process is not
  known here — every teardown path tolerates an absent monitor ref).

  A registration whose EVERY element the framework filter drops (see `put/2`)
  tracks NOTHING, so an absent entry is not created at all: a worktree-less
  entry would only be a monitor with nothing to reclaim.
  """
  @spec register(map(), term(), term()) :: map()
  def register(agents, agent_id, worktrees) when is_map(agents) do
    case {normalize(worktrees), Map.get(agents, agent_id)} do
      {[], _absent_or_existing} ->
        agents

      {[_ | _] = entries, nil} ->
        entry = put(%{status: :live, monitor_ref: nil, base_sha: nil}, entries)

        if all(entry) == [], do: agents, else: Map.put(agents, agent_id, entry)

      {[_ | _] = entries, info} ->
        Map.put(agents, agent_id, append(info, entries))
    end
  end

  def register(agents, _agent_id, _worktrees), do: agents

  @doc """
  EVERY worktree this agent tracks, primary first.

  An entry built before this module existed (or a hand-built test entry) has no
  `:worktrees` key — it is read as the single legacy worktree.
  """
  @spec all(map()) :: [worktree()]
  def all(agent_info) when is_map(agent_info) do
    case Map.get(agent_info, :worktrees) do
      [_ | _] = worktrees -> worktrees
      _absent_or_empty -> legacy(agent_info)
    end
  end

  def all(_agent_info), do: []

  @doc """
  The PRIMARY worktree of an entry (the first tracked one), or `nil`.
  """
  @spec primary(map()) :: worktree() | nil
  def primary(agent_info), do: List.first(all(agent_info))

  defp legacy(agent_info) do
    case Map.get(agent_info, :worktree_path) do
      path when is_binary(path) and path != "" ->
        [
          worktree(
            path,
            Map.get(agent_info, :repo_root),
            Map.get(agent_info, :branch_name),
            Map.get(agent_info, :base_sha)
          )
        ]

      _no_worktree ->
        []
    end
  end

  @doc """
  The worktrees a CRASH-RESTART rebuild must re-register for an agent, beyond its
  primary one (`WorktreeManager.rebuild_monitor/3`).

  Reads them from the durable scheduler row: `%SchedMeta{}.member_worktrees`
  (`member_id => worktree_path`) supplies the paths, the workspace facts on the
  agent's spec (`spec.opts[:workspace]`) supply each member's repository root,
  and `Worktrees.branch_for/3` supplies the ONE shared branch name. A member
  whose repository root is not in the workspace facts falls back to the path's
  own `.genesis/workers/` shape — a worktree that was created is always tracked
  for reclaim, even from a partially decoded row.

  `%{}` for an ordinary single-repo agent, and for anything unusable.
  """
  @spec workspace_worktrees(map() | term(), pos_integer() | term()) :: [worktree()]
  def workspace_worktrees(meta, task_local_id) when is_map(meta) and is_integer(task_local_id) do
    case member_worktrees(meta) do
      paths when map_size(paths) == 0 ->
        []

      paths ->
        workspace = workspace_facts(meta)
        branch = Worktrees.branch_for(meta, task_local_id, Map.get(meta, :spec))

        ordered_member_paths(paths, workspace)
        |> Enum.map(fn {member_id, worktree_path} ->
          worktree(worktree_path, member_repo_root(workspace, member_id), branch, nil)
        end)
    end
  end

  def workspace_worktrees(_meta, _task_local_id), do: []

  defp member_worktrees(meta) do
    case Map.get(meta, :member_worktrees) do
      paths when is_map(paths) and map_size(paths) > 0 -> paths
      _absent_or_empty -> %{}
    end
  end

  # Workspace ORDER first (the member ids the workspace lists), then any path
  # the row carries without a matching member — nothing tracked is dropped.
  defp ordered_member_paths(paths, workspace) do
    ordered =
      workspace
      |> member_ids()
      |> Enum.flat_map(fn id ->
        case Map.fetch(paths, id) do
          {:ok, path} -> [{id, path}]
          :error -> []
        end
      end)

    listed = MapSet.new(Enum.map(ordered, fn {id, _path} -> id end))

    extra =
      paths
      |> Enum.reject(fn {id, _path} -> MapSet.member?(listed, id) end)
      |> Enum.sort_by(fn {id, _path} -> to_string(id) end)

    ordered ++ extra
  end

  defp member_ids(workspace) do
    case field(workspace, :members) do
      members when is_list(members) -> Enum.flat_map(members, &member_id/1)
      _absent -> []
    end
  end

  defp member_id(member) do
    case field(member, :id) do
      id when is_binary(id) and id != "" -> [id]
      _absent -> []
    end
  end

  defp member_repo_root(workspace, member_id) do
    workspace
    |> members()
    |> Enum.find_value(fn member ->
      if member_id_of(member) == member_id, do: field(member, :path)
    end)
  end

  defp member_id_of(member) do
    case field(member, :id) do
      id when is_binary(id) and id != "" -> id
      _absent -> nil
    end
  end

  defp members(workspace) do
    case field(workspace, :members) do
      list when is_list(list) -> list
      _absent -> []
    end
  end

  # The workspace facts a persisted spec carries (`spec.opts[:workspace]`), read
  # through `EvoGit.Core.Workspace.from_opts/1` so a STRING-keyed persisted map
  # and a live struct resolve identically. That module is created by the same
  # change set as this one, so it is resolved LAZILY: an absent/short module
  # (a partially applied tree, a test of this module alone) falls back to the
  # raw map, which the tolerant field reads above already understand.
  defp workspace_facts(meta) do
    raw = spec_workspace(Map.get(meta, :spec))

    if is_map(raw) and Code.ensure_loaded?(EvoGit.Core.Workspace) do
      case EvoGit.Core.Workspace.from_opts(raw) do
        workspace when is_map(workspace) -> workspace
        _not_a_workspace -> raw
      end
    else
      raw
    end
  end

  defp spec_workspace(%{opts: opts}) when is_list(opts) do
    case Keyword.get(opts, :workspace) do
      nil -> :proplists.get_value("workspace", opts, nil)
      workspace -> workspace
    end
  end

  defp spec_workspace(_spec), do: nil

  defp derive_repo_root(worktree_path) when is_binary(worktree_path) and worktree_path != "",
    do: Worktrees.repo_root_from_worktree(worktree_path)

  defp derive_repo_root(_worktree_path), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    if value == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil

  defp field(%{} = map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp field(_map, _key), do: nil
end
