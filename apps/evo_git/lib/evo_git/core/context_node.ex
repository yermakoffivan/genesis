defmodule EvoGit.Core.ContextNode do
  @moduledoc """
  Represents a node in the Spatial Dimension (the Context Tree).

  The type (:directory or :file) is determined at runtime, not at creation time,
  because the node may be created before the path exists in the filesystem.

  ## Multi-repo support

  The `repo_id` field identifies which repository this node belongs to in a
  multi-repo setup.  It defaults to `"primary"` for single-repo usage and is
  threaded through `load/3` and `hierarchy_nodes/3` when the node belongs to
  another repository than the agent's own — a WORKSPACE member's node carries
  that member's worktree as its `repo` and the member `id` as its `repo_id`
  (§ Workspace runs below).

  ## VCT path

  The `vct_path` field carries the canonical Virtual Context Tree URL of the
  node (`vct:///projects/foo/src/auth`, see `EvoGit.VCT.Path`) when the node's
  repository root is linked in the VCT, and `nil` otherwise. It is INTERNAL
  metadata: `path` stays the byte-identical in-repo relative `"./…"` string and
  is never derived from `vct_path`. The VCT read is total, so a missing VCT
  server or an unlinked repository simply yields `nil`. A single node reads its
  own path (`load/2,3`), while a whole chain is resolved by ONE batched read
  (`hierarchy_nodes/2,3`).

  ## Two-scope CONTEXT.md

  A `CONTEXT.md` may carry ONE divider line, the literal
  `<!-- genesis:local -->`, splitting it into a **Shared** part (applies to the
  node and its descendants) and a **Local** part (applies ONLY to agents
  assigned to that directory). `build_context/2` renders the VCT global stage
  and every ancestor stage SHARED ONLY and the assigned node in FULL, so a
  node-local note never leaks into a leaf agent's prompt. The divider logic
  lives in the pure `EvoGit.Core.ContextScope` module, and the design record is
  `docs/context-scopes.md`.

  ## Workspace runs

  A WORKSPACE run's node path is workspace-relative: `"./"` is the workspace
  itself and `"./<member-id>/src"` is inside member `<member-id>`.
  `build_context/3` accepts `:workspace`, `:workspace_root`,
  `:member_worktrees` and `:view_dir`, and then renders the WORKSPACE's own
  `CONTEXT.md` first (labelled `File: ./CONTEXT.md`, read from the real
  workspace directory) followed by the chain of every REACHED member read from
  ITS worktree (labelled `File: <member-id>/CONTEXT.md`).
  The workspace level itself is a git repository — the VCT root repository —
  and the agent's cwd is a worktree of it, so `is_ignored?/1,2` probes a
  member's OWN worktree for a member-relative path and never refuses a
  workspace-level path (`"./CONTEXT.md"`, the workspace's own tracked context
  file).
  """
  require Logger

  @enforce_keys [:path, :repo]
  defstruct [:path, :repo, :vct_path, :workspace, repo_id: "primary", member_worktrees: %{}]

  alias EvoGit.Adapters.Git
  alias EvoGit.Core.ContextScope
  alias EvoGit.Core.Workspace
  alias EvoGit.Platform

  @type t :: %__MODULE__{
          path: String.t(),
          repo: String.t(),
          vct_path: String.t() | nil,
          repo_id: String.t(),
          workspace: map() | nil,
          member_worktrees: %{optional(String.t()) => String.t()}
        }

  @doc """
  Checks if the given node's path is ignored by git (according to .gitignore).
  Returns true if the path or any parent directory is ignored.

  On a node carrying workspace facts (see `build_context/3`) the probe resolves
  the MEMBER's own worktree for a member-relative path, and a workspace-level
  path (the workspace's own directory, e.g. `"./CONTEXT.md"`) is never ignored.
  An ordinary node keeps the original in-repo probe byte-for-byte.
  A workspace whose facts carry no `"members"` list still resolves a member the
  node's own `:member_worktrees` map names; only a first segment with NO usable
  worktree is treated as a workspace-level path.
  """
  @spec is_ignored?(t()) :: boolean()
  def is_ignored?(%__MODULE__{} = node), do: is_ignored?(node, [])

  @doc """
  Workspace-aware ignore probe.

  `opts` may carry `:workspace` (the workspace facts map) and
  `:member_worktrees` (`%{member_id => worktree_path}`), overriding the values
  carried on the node struct. `"./<member-id>/…"` probes the member's own
  worktree with the member-relative path; `"./"` (the workspace's own
  directory) and an unresolvable member are never ignored, so a workspace
  member node is never refused as `:path_ignored`.
  A first segment the workspace facts do not declare is still a member scope
  when `:member_worktrees` (opts first, then the struct) holds a usable worktree
  for it.
  """
  @spec is_ignored?(t(), keyword()) :: boolean()
  def is_ignored?(%__MODULE__{} = node, opts) when is_list(opts) do
    case workspace_ignore_target(node, opts) do
      :workspace_root -> false
      {:member, worktree, path} -> check_path_ignored(path, worktree)
      :non_workspace -> check_path_ignored(node.path, node.repo)
    end
  end

  def is_ignored?(_node, _opts), do: false

  # (The node argument is always a struct here — `is_ignored?/2`'s head guard
  # already rejects anything else — so no extra fallback clause is needed.)
  defp workspace_ignore_target(%__MODULE__{} = node, opts) do
    workspace = Keyword.get(opts, :workspace, node.workspace)
    worktrees = Keyword.get(opts, :member_worktrees, node.member_worktrees)

    if is_map(workspace) and map_size(workspace) > 0 do
      case split_workspace_path(workspace, node.path) do
        :workspace_root ->
          :workspace_root

        {:member, member_id, relative} ->
          member_ignore_target(worktrees, member_id, relative)

        # A first segment the workspace facts do not declare is not a member
        # scope, UNLESS the node's own member worktrees prove otherwise: an
        # `%{member_id => worktree}` entry is the remaining evidence that
        # `"./<member-id>/…"` names a member. Anything else is a
        # workspace-level path (the workspace's own directory), which is never
        # ignored.
        :unknown_member ->
          case split_first_segment(node.path) do
            {member_id, relative} -> member_ignore_target(worktrees, member_id, relative)
            nil -> :workspace_root
          end
      end
    else
      :non_workspace
    end
  end

  # ONE member verdict: a usable worktree probes it, an unresolvable member
  # (no entry, or a blank/non-binary path) is treated as the workspace root and
  # is never ignored.
  defp member_ignore_target(worktrees, member_id, relative) do
    case fetch_member_worktree(worktrees, member_id) do
      nil -> :workspace_root
      worktree -> {:member, worktree, member_relative_path(relative)}
    end
  end

  # The first segment of a workspace-relative node path plus the remainder
  # without it, split exactly like `EvoGit.Core.Workspace.scope_for_node_path/2`
  # (`"\\"` separators, `"."`/empty segments dropped), so both rules agree on
  # where a member scope starts.
  defp split_first_segment(node_path) when is_binary(node_path) do
    case node_path
         |> String.replace("\\", "/")
         |> String.split("/", trim: true)
         |> Enum.reject(&(&1 in [".", ""])) do
      [first | rest] -> {first, Enum.join(rest, "/")}
      [] -> nil
    end
  end

  defp split_first_segment(_node_path), do: nil

  # Check if a path (and all its parent components) is ignored by git
  defp check_path_ignored(path, repo_path) when is_binary(path) and path not in [".", "./"] do
    abs_path = Platform.safe_expand(path, repo_path)

    # First, check the current path
    case Git.check_ignore(repo_path, [abs_path]) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        # If current path is not ignored, check parent directory recursively
        check_path_ignored(Path.dirname(path), repo_path)

      _ ->
        false
    end
  end

  defp check_path_ignored(_, _), do: false

  @doc """
  Normalizes a relative path to canonical "./foo/bar" format.

  Rules:
  - Raises if the path is absolute (Unix: /foo, Windows: C:\\foo)
  - Strips leading/trailing slashes
  - `""` → `"./"`, `"."` → `"./"`
  - If already starts with `"./"`, keeps as-is
  - Otherwise prepends `"./"`
  """
  @spec normalize_relpath(String.t()) :: String.t()
  def normalize_relpath(path) when is_binary(path) do
    if EvoGit.Platform.absolute_path?(path) do
      raise "normalize_relpath expects a relative path, got absolute: #{inspect(path)}"
    end

    normalized = path |> Platform.normalize_separators() |> Platform.trim_separators()

    cond do
      normalized in ["", "."] -> "./"
      String.starts_with?(normalized, "./") -> normalized
      true -> "./" <> normalized
    end
  end

  @doc """
  Loads a ContextNode from a given relative path within a repository.
  `relative_path` must be relative to `repo_path` (or "./" for root).
  `repo_path` must be the absolute path to the repository root.

  Note: This does not check if the path exists or determine its type,
  because the node may represent a path that doesn't exist yet at creation time.
  Type is determined at runtime when reading the context.
  """
  @spec load(String.t(), String.t()) :: t()
  def load(relative_path, repo_path) do
    load(relative_path, repo_path, "primary")
  end

  @doc """
  Loads a ContextNode with an explicit `repo_id` for multi-repo support.
  """
  @spec load(String.t(), String.t(), String.t()) :: t()
  def load(relative_path, repo_path, repo_id) do
    normalized_path = normalize_relpath(relative_path)

    %__MODULE__{
      path: normalized_path,
      repo: repo_path,
      vct_path: EvoGit.VCT.vct_path_for(repo_path, normalized_path),
      repo_id: repo_id
    }
  end

  @doc """
  Retrieves the full hierarchy of ContextNodes from the project root down to the given relative path.
  `relative_path` must be relative to the root of the repository.
  `repo_path` must be the absolute path to the repository root.
  The chain is purely SYNTACTIC: nodes that do not exist in the filesystem are still returned (existence is decided at READ time by `build_context/2`).
  `vct_path` for the WHOLE chain comes from ONE batched `EvoGit.VCT.vct_paths_for/2` read, never one VCT call per level.
  A missing, dead or unlinked VCT degrades only `vct_path` to `nil`; the nodes themselves are always returned.
  """
  @spec hierarchy_nodes(String.t(), String.t()) :: {:ok, [t()]} | {:error, :invalid_path}
  def hierarchy_nodes(relative_path, repo_path) do
    hierarchy_nodes(relative_path, repo_path, "primary")
  end

  @doc """
  Retrieves the full hierarchy of ContextNodes from the project root down to the given relative path,
  with an explicit `repo_id` for multi-repo support.
  Order and node fields are identical to `hierarchy_nodes/2`, and the chain's `vct_path`s come from the same ONE batched VCT read.
  """
  @spec hierarchy_nodes(String.t(), String.t(), String.t()) ::
          {:ok, [t()]} | {:error, :invalid_path}
  def hierarchy_nodes(relative_path, repo_path, repo_id)
      when is_binary(relative_path) and is_binary(repo_path) and is_binary(repo_id) do
    if Path.type(relative_path) == :relative and not String.starts_with?(relative_path, "..") do
      paths = hierarchy_paths(relative_path)

      # ONE VCT call for the WHOLE chain (never one per level): `vct_paths_for/2`
      # answers one entry per input path IN INPUT ORDER and degrades to `nil`s
      # when no server answers, so only `vct_path` can be lost here.
      vct_paths = EvoGit.VCT.vct_paths_for(repo_path, paths)

      nodes =
        paths
        |> Enum.with_index()
        |> Enum.map(fn {path, index} ->
          # `vct_path_at/2` pads a short/odd result with `nil`, so the node list
          # is always exactly `length(paths)` long.
          %__MODULE__{
            path: path,
            repo: repo_path,
            vct_path: vct_path_at(vct_paths, index),
            repo_id: repo_id
          }
        end)

      {:ok, nodes}
    else
      {:error, :invalid_path}
    end
  end

  def hierarchy_nodes(_relative_path, _repo_path, _repo_id) do
    {:error, :invalid_path}
  end

  # Builds the "./", "./foo", "./foo/bar" chain for a relative node path.
  defp hierarchy_paths(relative_path) do
    if relative_path in [".", "./"] do
      ["./"]
    else
      normalized = normalize_relpath(relative_path)

      # Path.split("./foo/bar") = [".", "foo", "bar"]
      [_dot | parts] = Path.split(normalized)
      # Build ["./", "./foo", "./foo/bar"]
      ["./" | Enum.scan(parts, "./", fn part, acc -> Path.join(acc, part) end)]
    end
  end

  # Defensive read of the batched VCT result: an index past the end (or a
  # non-list answer) yields `nil` instead of raising, so a degraded VCT never
  # costs a node.
  defp vct_path_at(vct_paths, index) when is_list(vct_paths), do: Enum.at(vct_paths, index)
  defp vct_path_at(_vct_paths, _index), do: nil

  @doc """
  Builds the string context representation for the AI by traversing the context tree.
  Per the design spec, only directories are included in the explicit context hierarchy.
  File-level context is handled implicitly by LLMs.

  YAML front matter (delimited by `---`) in CONTEXT.md files is stripped before
  inclusion. The front matter is used for metadata like skill configuration and
  is not part of the visible context tree.

  When the Virtual Context Tree's GLOBAL context is non-empty, it is rendered
  FIRST as the `global/CONTEXT.md` stage (never an OS path, never a `vct:///`
  URL) ahead of the in-repo `./CONTEXT.md` chain. Directory stages whose
  `CONTEXT.md` is absent or blank (after scope selection and front-matter
  stripping) are skipped, so no empty fenced code block is rendered.

  ## Scopes

  A `CONTEXT.md` may carry ONE divider line, the literal
  `<!-- genesis:local -->` (see `EvoGit.Core.ContextScope`). Text before it is
  **Shared** (the node and its descendants), text after it is **Local** (that
  directory's assigned agents only):

  - the global stage renders `:shared` only;
  - every ANCESTOR stage renders `:shared` only, so a parent's node-local note
    never reaches a leaf agent;
  - the ASSIGNED node (the last element of `hierarchy_nodes/2`, i.e. the root
    itself for `build_context("./", repo)`) renders the WHOLE file (`:all`).

  The divider line is never rendered. Scope selection runs on the RAW content
  before front-matter stripping and before truncation, so front matter belongs
  to the Shared part and truncation applies to the selected text only. A file
  WITHOUT a divider renders byte-identically to the pre-scope behaviour. See
  `docs/context-scopes.md`.
  """
  @spec build_context(String.t(), String.t()) :: {:ok, String.t()} | {:error, :invalid_path}
  def build_context(relative_path, repo_path) do
    build_context(relative_path, repo_path, [])
  end

  @doc """
  Builds the context string for a task, naming the LOCATION the agent runs in.

  The 2-arity form is the ordinary project task; this form adds the VCT
  location facts and the workspace-run facts.

  ## Options

    * `:vct_point` — the `"vct:///…"` point naming `repo_path`, or `nil`. It
      only ADDS one location line; the worktree line stays. Default `nil`.
    * `:workspace` — the workspace facts as a plain STRING-KEYED map
      (`%{"point", "slug", "name", "description", "path",
      "members" => [%{"id", "role", "name", "path", "point"}]}`), scope-limited
      to the members this agent may touch. When present (and non-empty) the
      node path is WORKSPACE-RELATIVE: `"./"` is the workspace itself and
      `"./<member-id>/src"` is inside member `<member-id>`. The WORKSPACE's own
      `CONTEXT.md` renders first as `File: ./CONTEXT.md`, then every REACHED
      member's chain from ITS worktree. Default `nil` (an ordinary repo run).
    * `:workspace_root` — the workspace's PHYSICAL directory (where its own
      `CONTEXT.md` lives), overriding `workspace["path"]`. Default `nil`.
    * `:member_worktrees` — `%{member_id => worktree_path}`, the worktree THIS
      agent owns for each member. A member with no worktree renders nothing.
      Default `%{}`.
    * `:view_dir` — the agent's workspace DIRECTORY (its cwd, also
      `repo_path`; a git worktree of the VCT root repository at its
      `workspaces/<slug>` subdirectory), named in the location block. Default
      `nil`.

  Byte identity is a hard requirement: with no `:vct_point` and no `:workspace`
  the output (and therefore message #1 of every existing prompt) is
  byte-identical to the 2-arity form. The point is taken from the opts ONLY —
  this module never asks the VCT server for it.
  """
  @spec build_context(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :invalid_path}
  def build_context(relative_path, repo_path, opts) when is_list(opts) do
    vct_point = normalize_vct_point(Keyword.get(opts, :vct_point))

    case Keyword.get(opts, :workspace) do
      %{} = workspace when map_size(workspace) > 0 ->
        build_workspace_context(relative_path, repo_path, opts, workspace, vct_point)

      _non_workspace ->
        build_repo_context(relative_path, repo_path, vct_point)
    end
  end

  defp build_repo_context(relative_path, repo_path, vct_point) do
    case hierarchy_nodes(relative_path, repo_path) do
      {:ok, nodes} ->
        context_max = context_max_bytes()

        # The LAST node is the assigned one: it alone renders its Local scope,
        # every ancestor (and the global stage) contributes Shared text only.
        last_index = length(nodes) - 1

        in_repo_stages =
          nodes
          |> Enum.with_index()
          |> Enum.flat_map(fn {node, index} ->
            scope = if index == last_index, do: :all, else: :shared
            in_repo_stage(node, context_max, scope)
          end)

        stages = global_stage(context_max) ++ in_repo_stages

        location_info = location_info(relative_path, repo_path, vct_point)

        {:ok, render_context_tree(stages, location_info)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A workspace run reads the WORKSPACE's own CONTEXT.md from the real
  # workspace directory and each REACHED member's chain from THAT member's
  # worktree — never the real repository, never through the workspace-directory
  # symlink. The workspace stage is the assigned node only for `"./"`;
  # otherwise it is an ancestor and contributes Shared text only.
  defp build_workspace_context(relative_path, repo_path, opts, workspace, vct_point) do
    if valid_relative_path?(relative_path) do
      context_max = context_max_bytes()
      node_path = normalize_relpath(relative_path)
      view_dir = Keyword.get(opts, :view_dir) || repo_path
      workspace_root = Keyword.get(opts, :workspace_root) || Map.get(workspace, "path")
      member_worktrees = Keyword.get(opts, :member_worktrees) || %{}

      workspace_stage =
        case workspace_root do
          root when is_binary(root) and root != "" ->
            scope = if workspace_root_node?(node_path), do: :all, else: :shared
            stage_from(root, "./CONTEXT.md", context_max, scope)

          _absent ->
            []
        end

      member_stages =
        workspace_member_stages(workspace, member_worktrees, node_path, context_max)

      stages = global_stage(context_max) ++ workspace_stage ++ member_stages

      location_info =
        workspace_location_info(node_path, workspace, view_dir, vct_point)

      {:ok, render_context_tree(stages, location_info)}
    else
      {:error, :invalid_path}
    end
  end

  defp render_context_tree(stages, location_info) do
    case stages do
      [] -> location_info
      rendered -> "# Context Tree\n" <> Enum.join(rendered, "\n\n") <> "\n\n" <> location_info
    end
  end

  defp valid_relative_path?(path) when is_binary(path) do
    Path.type(path) == :relative and not String.starts_with?(path, "..")
  end

  defp valid_relative_path?(_path), do: false

  defp workspace_root_node?(node_path), do: node_path in [".", "./"]

  # Renders one stage per member the node path REACHES: every member for the
  # workspace root, exactly the one named by `"./<member-id>/…"` otherwise, and
  # NONE for a first segment that names no member (the rule is decided once, in
  # `EvoGit.Core.Workspace.scope_for_node_path/2`).
  # Each member's chain is rendered ONCE (members are addressed by id).
  defp workspace_member_stages(workspace, member_worktrees, node_path, context_max) do
    members = workspace_members(workspace)

    case split_workspace_path(workspace, node_path) do
      :workspace_root ->
        Enum.flat_map(members, fn member ->
          member_chain(member, member_worktrees, "", context_max, :shared)
        end)

      {:member, member_id, relative_path} ->
        members
        |> Enum.filter(&(member_id(&1) == member_id))
        |> Enum.flat_map(fn member ->
          member_chain(member, member_worktrees, relative_path, context_max, :all)
        end)

      :unknown_member ->
        []
    end
  end

  # The member root chain (`<id>/CONTEXT.md`) then, when the node path is
  # deeper inside the member, every ancestor stage up to the assigned node —
  # the assigned node renders `assigned_scope` (`:all` when it is this agent's
  # node, `:shared` when the member is only an ancestor of a workspace-root
  # agent), its ancestors `:shared`.
  defp member_chain(member, member_worktrees, relative_path, context_max, assigned_scope) do
    id = member_id(member)

    case fetch_member_worktree(member_worktrees, id) do
      nil ->
        []

      worktree ->
        paths = member_paths(relative_path)
        last_index = length(paths) - 1

        paths
        |> Enum.with_index()
        |> Enum.flat_map(fn {path, index} ->
          scope = if index == last_index, do: assigned_scope, else: :shared

          stage_from(
            member_stage_dir(worktree, path),
            member_stage_label(id, path),
            context_max,
            scope
          )
        end)
    end
  end

  # `""` is the member ROOT; every deeper element is one ancestor level.
  defp member_paths(relative_path) when relative_path in ["", ".", "./"], do: [""]

  defp member_paths(relative_path) when is_binary(relative_path) do
    segments =
      relative_path
      |> String.split("/")
      |> Enum.reject(&(&1 in ["", "."]))

    ["" | Enum.scan(segments, "", fn segment, acc -> Path.join(acc, segment) end)]
  end

  defp member_paths(_relative_path), do: [""]

  defp member_stage_dir(worktree, ""), do: worktree
  defp member_stage_dir(worktree, path), do: Path.join(worktree, path)

  defp member_stage_label(id, ""), do: "#{id}/CONTEXT.md"
  defp member_stage_label(id, path), do: "#{id}/#{path}/CONTEXT.md"

  # Splits a workspace-relative node path through the ONE shared rule
  # (`EvoGit.Core.Workspace.scope_for_node_path/2`): `"./"` is the workspace
  # root, `"./<member-id>"` is that member and `"./<member-id>/src/auth"` is
  # inside it. A first segment that names NO member reaches no member at all
  # (there is nothing else at the workspace level).
  defp split_workspace_path(workspace, node_path),
    do: Workspace.scope_for_node_path(workspace, node_path)

  defp member_relative_path(""), do: "./"
  defp member_relative_path(relative_path), do: "./" <> relative_path

  defp workspace_members(%{} = workspace) do
    case Map.get(workspace, "members") do
      members when is_list(members) -> Enum.filter(members, &is_map/1)
      _absent -> []
    end
  end

  defp workspace_members(_workspace), do: []

  defp member_id(%{} = member) do
    case Map.get(member, "id") do
      id when is_binary(id) and id != "" -> id
      _absent -> ""
    end
  end

  defp member_id(_member), do: ""

  # A missing/unusable member worktree yields `nil` so the caller renders
  # nothing for that member instead of raising.
  defp fetch_member_worktree(worktrees, member_id) when is_map(worktrees) do
    case Map.get(worktrees, member_id) do
      path when is_binary(path) and path != "" -> path
      _absent -> nil
    end
  end

  defp fetch_member_worktree(_worktrees, _member_id), do: nil

  # The location block: the ONE place the absolute path of the run appears.
  #
  # No `:vct_point` renders the ORIGINAL four lines byte-for-byte (every
  # existing prompt stays stable). A project task WITH a
  # point gains exactly one line after its worktree line.
  defp location_info(relative_path, repo_path, vct_point) do
    [
      repository_line(repo_path),
      vct_line(vct_point),
      assigned_node_line(relative_path),
      fixed_location_line(),
      subagent_line()
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp repository_line(repo_path) do
    "Current Repository (worktree): '#{repo_path}'. The current working directory (cwd) is also set to the repository path."
  end

  # Only a point is a location fact; without one the block stays silent (the
  # "no empty block" rule) so an unlinked project task is byte-identical.
  defp vct_line(nil), do: nil

  defp vct_line(vct_point) do
    "VCT point: '#{vct_point}'. This task runs in that point's project repository, not inside the VCT tree."
  end

  defp assigned_node_line(relative_path) do
    "Current Assigned Node: '#{relative_path}'. You should be focusing on the context and files under this node."
  end

  defp fixed_location_line do
    "IMPORTANT: The worktree path is fixed for this agent's lifetime and the cwd is set to it. Always use relative paths when referring to files in this repository."
  end

  defp subagent_line do
    "IMPORTANT: Subagents you spawn each get their OWN isolated worktree with cwd automatically set correctly. Never include worktree paths or `cd` commands in subagent objectives — just tell them what to do (e.g., \"run `mix test`\")."
  end

  # The workspace location block: the workspace level is itself a git
  # repository (the VCT root repository), and the cwd is a worktree of it, so it
  # replaces the worktree line with the point + the workspace directory and
  # keeps the assigned node line. Every non-workspace line stays byte-identical.
  defp workspace_location_info(node_path, workspace, view_dir, vct_point) do
    [
      workspace_line(workspace, vct_point),
      assigned_node_line(node_path),
      workspace_directory_line(view_dir),
      workspace_fixed_location_line(),
      workspace_subagent_line()
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp workspace_line(workspace, vct_point) do
    point = workspace_point(workspace, vct_point)
    name = workspace_name(workspace)

    base =
      case point do
        nil -> "Current Workspace: this workspace."
        point -> "Current Workspace: '#{point}'."
      end

    suffix =
      case name do
        nil -> ""
        name -> " Workspace name: '#{name}'."
      end

    base <>
      suffix <>
      " The workspace level itself is a git repository (the VCT root repository), and the current working directory (cwd) is this workspace's directory inside a worktree of it."
  end

  defp workspace_directory_line(view_dir) when is_binary(view_dir) and view_dir != "" do
    "Current Workspace Directory: '#{view_dir}'. The cwd lives inside a git worktree of the VCT root repository, at that worktree's 'workspaces/<slug>' subdirectory. './CONTEXT.md' is this workspace's own context file, tracked by the VCT repository, so edits to it belong on this agent's branch. Each member repository appears inside as a directory symlink named by its member id: './<member-id>' points at this agent's worktree of that member repository, and member source changes are committed in each member repository separately on this same branch."
  end

  defp workspace_directory_line(_view_dir), do: nil

  defp workspace_fixed_location_line do
    "IMPORTANT: The workspace directory is a git worktree of the VCT root repository whose path is fixed for this agent's lifetime and the cwd is set to it. Always use relative paths when referring to files in this workspace."
  end

  defp workspace_subagent_line do
    "IMPORTANT: Subagents you spawn each get their OWN workspace worktree of the VCT root repository, with one member worktree per member their node path reaches. Never include worktree paths or `cd` commands in subagent objectives — just tell them what to do (e.g., \"run `mix test`\")."
  end

  defp workspace_point(%{} = workspace, vct_point) do
    case Map.get(workspace, "point") do
      point when is_binary(point) and point != "" -> point
      _absent -> vct_point
    end
  end

  defp workspace_point(_workspace, vct_point), do: vct_point

  defp workspace_name(%{} = workspace) do
    case Map.get(workspace, "name") do
      name when is_binary(name) and name != "" -> name
      _absent -> nil
    end
  end

  defp workspace_name(_workspace), do: nil

  defp normalize_vct_point(point) when is_binary(point) do
    case String.trim(point) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_vct_point(_point), do: nil

  # The VCT global context is rendered exactly like an in-repo stage, but with
  # the fixed label `global/CONTEXT.md` — never "/" or an OS path, and never the
  # `vct:///` URL of the file. It is shared with the whole tree, so only its
  # Shared scope renders.
  defp global_stage(context_max) do
    EvoGit.VCT.global_context()
    |> render_stage("global/CONTEXT.md", context_max, :shared)
    |> List.wrap()
  end

  defp in_repo_stage(%__MODULE__{} = node, context_max, scope) do
    abs_path = Platform.safe_expand(node.path, node.repo)

    file =
      if node.path == "./" do
        "./CONTEXT.md"
      else
        Path.join(node.path, "CONTEXT.md")
      end

    stage_from(abs_path, file, context_max, scope)
  end

  # Renders the stage of an explicit directory + label. Used by the ordinary
  # in-repo chain (label derived from the node path) and by a workspace run
  # (the workspace's own directory and each reached member's worktree).
  defp stage_from(dir, file, context_max, scope) when is_binary(dir) do
    if File.dir?(dir) do
      content =
        case File.read(Path.join(dir, "CONTEXT.md")) do
          {:ok, c} -> c
          _ -> ""
        end

      render_stage(content, file, context_max, scope) |> List.wrap()
    else
      []
    end
  end

  defp stage_from(_dir, _file, _context_max, _scope), do: []

  # Renders one context stage, or `nil` when the content is absent/blank after
  # scope selection and YAML front-matter stripping (a stage with nothing to
  # show is SKIPPED rather than rendered as an empty fenced block).
  #
  # The scope is applied FIRST, on the RAW content, so front matter stays in the
  # Shared part and truncation below only ever sees the selected text. On a
  # divider-less file `scope_content/2` returns the content unchanged for both
  # `:shared` and `:all`, which keeps the pre-scope rendering byte-identical.
  defp render_stage(content, file, context_max, scope) when is_binary(content) do
    display_content =
      content
      |> ContextScope.scope_content(scope)
      |> EvoGit.Skills.strip_front_matter()

    if String.trim(display_content) == "" do
      nil
    else
      # UTF-8-safe truncation via String.byte_slice/3: the stdlib
      # works on bytes and then adjusts to eliminate truncated
      # codepoints, so we never split a multi-byte character (which
      # would produce invalid UTF-8 that crashes Jason.encode! in the
      # LLM request pipeline).
      truncated_content =
        if byte_size(display_content) > context_max do
          Logger.warning("Content truncated for file: #{file}")

          String.byte_slice(display_content, 0, context_max) <>
            "\n... [Content Truncated] ..."
        else
          display_content
        end

      "File: #{file}\n```\n#{truncated_content}\n```"
    end
  end

  defp render_stage(_content, _file, _context_max, _scope), do: nil

  defp context_max_bytes do
    EvoGit.Config.resolve([:truncation, :context_max_bytes])
  end
end
