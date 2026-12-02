defmodule EvoGit.Core.Workspace do
  @moduledoc """
  The workspace unit of the Context Tree: one workspace, its ordered members
  and the facts a run needs (`docs/workspace-model.md` §1, §3).

  A workspace is a NAMED COLLECTION of one or more real git projects (member
  repositories), admitted as the one task/session value
  (`vct:///workspaces/<slug>`) behind an editable display name and an ORDERED
  member list. The workspace LEVEL ITSELF is a git repository — the VCT root
  repository at `EvoGit.VCT.root_dir/0` (`<data_dir>/vct`): a workspace run's
  agent works in a real git worktree of that repository, while each member
  keeps its own repository and worktrees.

  ## Fields

  | Field | Meaning |
  |---|---|
  | `point` | canonical `vct:///workspaces/<slug>` point |
  | `slug` | immutable point last segment |
  | `name` | editable display name |
  | `description` | free-form text, or `nil` |
  | `path` | the workspace's own directory inside the VCT root repository, or `nil` when unresolvable |
  | `members` | the RESOLVED members, in stored order (a member with no path is dropped) |

  A `%EvoGit.Core.Workspace.Member{}` carries a stable `id`, its `role`
  (`"primary"` for the first member, else `"member"`), a display `name`, the
  member repository's absolute `path` and its VCT `point` (when it is linked).

  ## Totality and purity

  Every function here is TOTAL — garbage in, `nil`/empty out, never a raise —
  and PURE: no filesystem, no process and no VCT server call. The one VCT
  dependency is the process-free `EvoGit.VCT.Table.workspace_point?/1`
  predicate. The values themselves come from `EvoGit.VCT.workspace_entries/2`
  (a `:workspace_entry` map), from a persisted task opt (`to_map/1` →
  `from_opts/1`) or from a caller building one by hand.
  """

  alias EvoGit.Core.Workspace.Member
  alias EvoGit.VCT.Table

  @enforce_keys [:point, :slug, :name]
  defstruct [:point, :slug, :name, :description, :path, members: []]

  @type t :: %__MODULE__{
          point: String.t(),
          slug: String.t(),
          name: String.t(),
          description: String.t() | nil,
          path: String.t() | nil,
          members: [Member.t()]
        }

  defmodule Member do
    @moduledoc """
    ONE resolved workspace member: a real git repository inside a workspace.

    `id` is stable for the life of the membership (it names the member's symlink
    in the workspace directory), `role` is `"primary"` for the first member and
    `"member"` for the rest, `path` is the repository's absolute OS path and
    `point` is its VCT link point when it is linked.
    """

    @enforce_keys [:id, :role, :name]
    defstruct [:id, :role, :name, :path, :point]

    @type role :: String.t()

    @type t :: %__MODULE__{
            id: String.t(),
            role: role(),
            name: String.t(),
            path: String.t() | nil,
            point: String.t() | nil
          }
  end

  @primary "primary"
  @member "member"
  @roles [@primary, @member]

  ## Construction

  @doc """
  Builds a workspace from a `EvoGit.VCT.workspace_entry()` map — the flat
  `EvoGit.VCT.workspace_entries/1,2` shape (`:slug`, `:name`, `:description`,
  `:point`, `:path`, `:members`, each member `%{id, role, name, path, point}`) —
  or returns an already-built workspace unchanged.

  Both key spellings are accepted (a decoded persisted opt is string-keyed).
  A member whose `path` is `nil` (an unresolved member) is DROPPED: it cannot be
  executed in. Anything that is not a map answers an EMPTY workspace, never a
  raise.
  """
  @spec from_entry(t() | map() | term()) :: t()
  def from_entry(%__MODULE__{} = workspace), do: workspace

  def from_entry(entry) when is_map(entry) do
    point = entry |> field(:point) |> non_blank()
    slug = entry |> field(:slug) |> non_blank()

    %__MODULE__{
      point: point || "",
      slug: slug || slug_from_point(point) || "",
      name: entry |> field(:name) |> non_blank() || slug || "",
      description: entry |> field(:description) |> non_blank(),
      path: entry |> field(:path) |> non_blank(),
      members: entry |> field(:members) |> members()
    }
  end

  def from_entry(_entry), do: %__MODULE__{point: "", slug: "", name: "", members: []}

  @doc """
  The STRING-keyed map a task opt (and JSON) carries the workspace as.

  Keys are exactly `"point"`, `"slug"`, `"name"`, `"description"`, `"path"` and
  `"members"`; each member is the STRING-keyed `"id"`, `"role"`, `"name"`,
  `"path"`, `"point"` map. String keys keep the value JSON-safe and readable by
  both a decoded persisted row and a live caller.
  """
  @spec to_map(t() | term()) :: map()
  def to_map(%__MODULE__{} = workspace) do
    %{
      "point" => workspace.point,
      "slug" => workspace.slug,
      "name" => workspace.name,
      "description" => workspace.description,
      "path" => workspace.path,
      "members" => Enum.map(workspace.members, &member_map/1)
    }
  end

  def to_map(_workspace), do: nil

  @doc """
  Reads a `%Workspace{}` back out of a task opt — `nil`, an already-built
  workspace, or the atom-/string-keyed map `to_map/1` produces.

  TOTAL: anything without a usable point (a garbage value, a partially written
  map) answers `nil`, so `nil` unambiguously means "not a workspace run".
  """
  @spec from_opts(term()) :: t() | nil
  def from_opts(nil), do: nil
  def from_opts(%__MODULE__{} = workspace), do: workspace
  def from_opts(%{} = map), do: from_map(map)
  def from_opts(_opts), do: nil

  defp from_map(map) do
    case map |> field(:point) |> non_blank() do
      nil -> nil
      _point -> from_entry(map)
    end
  end

  defp member_map(%Member{} = member) do
    %{
      "id" => member.id,
      "role" => member.role,
      "name" => member.name,
      "path" => member.path,
      "point" => member.point
    }
  end

  ## Reads

  @doc """
  `true` when the value IS a workspace run — i.e. `from_opts/1` normalizes it
  to a `%Workspace{}`.

  This is the ONE "is this a workspace run" predicate.
  `EvoGit.TaskRegistry.RuntimeOpts`, `EvoGit.TaskRegistry.Pause`,
  `EvoGit.TaskRegistry.PrevTaskRepos` and `EvoGit.TaskRegistry.TaskExecutor`
  must all call it instead of keeping private copies (a private copy in
  `TaskExecutor` today treats `:workspace => false` as a run, which is wrong).

  TOTAL and strict: `nil`, `false`, `%{}`, a keyword/option list and a
  workspace map with no usable point all answer `false`; only a `%Workspace{}`
  — or a string-/atom-keyed map carrying a point, which `from_opts/1`
  normalizes — answers `true`.
  """
  @spec run?(term()) :: boolean()
  def run?(value), do: not is_nil(from_opts(value))

  @doc """
  The workspace's PRIMARY member: the one whose `role` is `"primary"`, else the
  first member. `nil` when the workspace has no resolved member, so a caller
  that needs one repository out of a workspace (a genesis task, a PR action)
  must handle the empty case instead of guessing.
  """
  @spec primary(t() | term()) :: Member.t() | nil
  def primary(%__MODULE__{members: members}) do
    Enum.find(members, &(&1.role == @primary)) || List.first(members)
  end

  def primary(_workspace), do: nil

  @doc """
  The member with the given STABLE `id` (the name of its symlink in the
  workspace directory and of its worktree view), or `nil`.
  """
  @spec member(t() | term(), term()) :: Member.t() | nil
  def member(%__MODULE__{members: members}, id) when is_binary(id),
    do: Enum.find(members, &(&1.id == id))

  def member(_workspace, _id), do: nil

  @doc """
  Every member `id`, in stored order.
  """
  @spec member_ids(t() | term()) :: [String.t()]
  def member_ids(%__MODULE__{members: members}),
    do: Enum.map(members, & &1.id)

  def member_ids(_workspace), do: []

  @doc """
  The ONE rule that splits a workspace-RELATIVE node path into the member it
  names — shared with `EvoGit.Core.ContextNode`'s prompt rendering.

  * `:workspace_root` — `nil`, `""`, `"."`, `"./"` (the workspace itself);
  * `{:member, id, relative_path}` — the path's first segment IS a member `id`
    (`relative_path` is `""` for the member's root, else the member-relative
    path without a `./` prefix, e.g. `"src/auth"`);
  * `:unknown_member` — ANY other first segment.

  An unknown first segment reaches NO member: a workspace node path is either
  the workspace root or `"./<member-id>/…"`, so a path naming anything else is
  not a member scope (`EvoGit.Core.ContextNode` renders no member stage for it).
  Separators are normalized, so a Windows-style `".\\<member-id>\\src"` scopes
  the same way.
  """
  @spec scope_for_node_path(t() | map() | term(), term()) ::
          :workspace_root | {:member, String.t(), String.t()} | :unknown_member
  def scope_for_node_path(workspace, node_path) do
    case node_segments(node_path) do
      [] ->
        :workspace_root

      [first | rest] ->
        if member_id?(workspace, first),
          do: {:member, first, Enum.join(rest, "/")},
          else: :unknown_member
    end
  end

  @doc """
  The members a workspace-RELATIVE node path reaches (`docs/workspace-model.md`
  §3 "Member scope per agent"), decided ONCE by `scope_for_node_path/2`.

  The workspace root (`nil`, `""`, `"."`, `"./"`) reaches EVERY member; a node
  path inside `"./<member-id>"` (with or without the `./` prefix, at any depth)
  reaches exactly that member; a first segment that names NO member reaches NO
  member. `[]` for a non-workspace value.
  """
  @spec members_for_node_path(t() | term(), term()) :: [Member.t()]
  def members_for_node_path(%__MODULE__{members: members} = workspace, node_path) do
    case scope_for_node_path(workspace, node_path) do
      :workspace_root -> members
      {:member, id, _relative_path} -> Enum.filter(members, &(&1.id == id))
      :unknown_member -> []
    end
  end

  def members_for_node_path(_workspace, _node_path), do: []

  @doc """
  `true` when `point` is a WORKSPACE link point (`vct:///workspaces/<slug>`).

  Delegates to the process-free `EvoGit.VCT.Table.workspace_point?/1`, so it is
  TOTAL: a non-binary, an unparseable `"vct:garbage"` or a project/reserved
  point all answer `false`.
  """
  @spec point?(term()) :: boolean()
  def point?(point), do: Table.workspace_point?(point)

  @doc """
  A short human label for prompts and logs:
  `workspace '<name>' (vct:///workspaces/<slug>)`.
  """
  @spec describe(t() | term()) :: String.t()
  def describe(%__MODULE__{name: name, point: point}) do
    "workspace '#{name}' (#{point})"
  end

  def describe(_workspace), do: "workspace '(unknown)'"

  ## Internals

  defp members(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.map(fn {member, index} -> build_member(member, index) end)
    |> Enum.reject(&is_nil/1)
  end

  defp members(_list), do: []

  # A member without a path cannot be executed in, so it is dropped here rather
  # than surfacing as a root the runtime could never create a worktree for.
  defp build_member(member, index) when is_map(member) do
    id = member |> field(:id) |> non_blank()
    path = member |> field(:path) |> non_blank()
    name = member |> field(:name) |> non_blank()

    if is_nil(path) do
      nil
    else
      %Member{
        id: id || name || path_basename(path),
        role: member |> field(:role) |> role(index),
        name: name || id || path_basename(path),
        path: path,
        point: member |> field(:point) |> non_blank()
      }
    end
  end

  defp build_member(_member, _index), do: nil

  # A stored role is kept verbatim when it is one of the two known values;
  # otherwise it is derived from POSITION (the first member is the primary one),
  # which is the same rule the VCT's member normalization applies on read.
  defp role(role, _index) when role in @roles, do: role
  defp role(_role, 0), do: @primary
  defp role(_role, _index), do: @member

  defp node_segments(node_path) when is_binary(node_path) do
    node_path
    |> String.replace("\\", "/")
    |> String.split("/", trim: true)
    |> Enum.reject(&(&1 in [".", ""]))
  end

  defp node_segments(_node_path), do: []

  # `true` when `id` names a member of a `%Workspace{}` OR of a STRING-/atom-keyed
  # workspace facts map (the shape `EvoGit.Core.ContextNode` renders prompts
  # from), so the node-path rule is decided identically by both callers.
  defp member_id?(%__MODULE__{members: members}, id),
    do: Enum.any?(members, &(&1.id == id))

  defp member_id?(%{} = workspace, id) when is_binary(id) do
    workspace
    |> raw_members()
    |> Enum.any?(fn member -> raw_member_id(member) == id end)
  end

  defp member_id?(_workspace, _id), do: false

  defp raw_members(%{} = workspace) do
    case Map.get(workspace, "members") || Map.get(workspace, :members) do
      members when is_list(members) -> Enum.filter(members, &is_map/1)
      _absent -> []
    end
  end

  defp raw_member_id(%{} = member),
    do: Map.get(member, "id") || Map.get(member, :id)

  defp raw_member_id(_member), do: nil

  defp slug_from_point(point) when is_binary(point) do
    case String.split(point, "/", trim: true) do
      [] -> nil
      segments -> List.last(segments)
    end
  end

  defp slug_from_point(_point), do: nil

  defp path_basename(path) do
    path |> String.replace("\\", "/") |> String.split("/", trim: true) |> List.last()
  end

  # Reads a field under EITHER spelling: a live caller/entry hands atom keys, a
  # decoded persisted opt (and `to_map/1`) string keys.
  defp field(%{} = map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil
end
