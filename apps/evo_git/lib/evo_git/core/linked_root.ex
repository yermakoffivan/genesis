defmodule EvoGit.Core.LinkedRoot do
  @moduledoc """
  ONE additional root handed to an agent, built from VCT WORKSPACE MEMBERS.

  A workspace's member list (link metadata) expresses everything an agent needs
  to know about the extra repositories it may read: an ordered set of roots,
  each with the point naming it. They therefore converge here, on one ordered
  list, so a prompt block, a sandbox read grant and a read-only rule are written
  ONCE.

  ## Fields

  | Field | Meaning |
  |---|---|
  | `id` | stable name: the last segment of the member's point (its workspace symlink name) |
  | `root` | the absolute OS path the agent reads |
  | `point` | the VCT point naming that path (`"vct:///…"`), or `nil` when nothing links it |
  | `description` | free-form text (`nil` when absent) |
  | `writable` | ALWAYS `false` — a workspace member is read-only BY CONSTRUCTION |
  | `kind` | ALWAYS `:workspace_member` — the provenance |

  ## The funnel

  `from_workspace_members/1` is the ONE entry point a caller needs: it turns a
  workspace resolution into `{roots, missing_points}`, DEDUPES the roots by
  normalized absolute path (first wins, order preserved) and returns the points
  that could not be resolved so they can be reported to the agent instead of
  being silently dropped.

  ## Totality

  Every read behind this module (`EvoGit.VCT.link_target/1`,
  `physical_path/1`) is TOTAL: an unreachable VCT degrades to `nil`/
  `{:error, _}`, so nothing here raises and no read invents data.
  """

  alias EvoGit.Platform
  alias EvoGit.VCT
  alias EvoGit.VCT.Link

  @enforce_keys [:id, :root, :kind]
  defstruct [:id, :root, :point, :description, :kind, writable: false]

  @typedoc "Where this root came from — only workspace members remain."
  @type kind :: :workspace_member

  @type t :: %__MODULE__{
          id: String.t(),
          root: String.t(),
          point: String.t() | nil,
          description: String.t() | nil,
          writable: boolean(),
          kind: kind()
        }

  @doc """
  Funnels a workspace resolution (the value returned by
  `EvoGit.VCT.workspace_members/1`) into linked roots.

  Returns `{roots, missing_points}`:

    * one `kind: :workspace_member`, `writable: false` root per RESOLVED member,
      its `point` the member's point and its `root` the member's absolute OS
      path — resolved through `EvoGit.VCT.link_target/1` (a linked project)
      falling back to `EvoGit.VCT.physical_path/1` (the materialized path), then
      to the member's own recorded path;
    * the points of every member that resolved to nothing — the resolution's
      `:missing` refs plus any member whose path could not be resolved — so a
      caller can report them instead of dropping them silently.

  Roots are DEDUPED by normalized absolute path (first wins, order preserved).
  Accepts the `{:ok, resolution}` tuple or the bare resolution map, plus a bare
  member list as a degenerate form. Anything else degrades to `{[], []}`.
  """
  @spec from_workspace_members(term()) :: {[t()], [String.t()]}
  def from_workspace_members(members) do
    resolution = resolution(members)

    {roots, unresolved} =
      resolution
      |> list_field(:members)
      |> Enum.reduce({[], []}, fn member, {roots, missing} ->
        case workspace_member(member) do
          {:ok, %__MODULE__{} = root} -> {[root | roots], missing}
          {:unresolved, point} -> {roots, [point | missing]}
        end
      end)

    missing = Enum.reverse(unresolved) ++ missing_points(resolution)

    {roots |> Enum.reverse() |> dedupe(), missing |> Enum.reject(&is_nil/1) |> Enum.uniq()}
  end

  # -- workspace members -----------------------------------------------------

  defp resolution({:ok, resolution}), do: resolution(resolution)
  defp resolution(%{} = resolution), do: resolution
  defp resolution(members) when is_list(members), do: %{members: members, missing: []}
  defp resolution(_other), do: %{members: [], missing: []}

  defp list_field(resolution, key) do
    case Map.get(resolution, key) || Map.get(resolution, Atom.to_string(key)) do
      list when is_list(list) -> list
      _other -> []
    end
  end

  defp workspace_member(member) do
    point = member_point(member)

    case member_root(point) || member_path(member) do
      nil ->
        {:unresolved, point}

      root ->
        {:ok,
         %__MODULE__{
           id: member_id(member, point),
           root: root,
           point: point,
           description: member_description(member),
           writable: false,
           kind: :workspace_member
         }}
    end
  end

  # A resolved member is a full link; the OS path a linked project names is the
  # link target, and the materialized path is the fallback for anything else.
  defp member_root(point) when is_binary(point) do
    case VCT.link_target(point) do
      {:ok, path} -> non_blank(path)
      _other -> physical_path(point)
    end
  end

  defp member_root(_point), do: nil

  defp physical_path(point) do
    case VCT.physical_path(point) do
      {:ok, path} -> non_blank(path)
      _other -> nil
    end
  end

  defp member_point(%Link{point: point}), do: non_blank(point)
  defp member_point(%{} = member), do: member |> map_field(:point) |> non_blank()
  defp member_point(_member), do: nil

  defp member_path(%Link{path: path}), do: non_blank(path)
  defp member_path(%{} = member), do: member |> map_field(:path) |> non_blank()
  defp member_path(_member), do: nil

  defp member_description(%Link{description: description}), do: non_blank(description)
  defp member_description(%{} = member), do: member |> map_field(:description) |> non_blank()
  defp member_description(_member), do: nil

  # The member's symlink name in the workspace IS the last segment of its point
  # (`docs/vct-links.md` §3), so the point segment is the stable id; a member
  # without a point falls back to its recorded name, then to its OS path.
  defp member_id(%Link{name: name}, point) do
    point_segment(point) || non_blank(name) || "workspace-member"
  end

  defp member_id(%{} = member, point) do
    point_segment(point) || non_blank(map_field(member, :name)) || "workspace-member"
  end

  defp member_id(_member, point), do: point_segment(point) || "workspace-member"

  defp point_segment(point) when is_binary(point) do
    case String.split(point, "/", trim: true) do
      [] -> nil
      segments -> List.last(segments)
    end
  end

  defp point_segment(_point), do: nil

  defp missing_points(resolution) do
    resolution
    |> list_field(:missing)
    |> Enum.map(&missing_ref_point/1)
  end

  # A missing member is the STORED ref (a string-keyed map with `"point"` and/or
  # `"path"`); only a point can be reported, and a path-only ref reports nothing.
  defp missing_ref_point(%{} = ref), do: ref |> map_field(:point) |> non_blank()
  defp missing_ref_point(_ref), do: nil

  defp map_field(%{} = map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  # -- shared ----------------------------------------------------------------

  # Dedupe by NORMALIZED absolute path (separator-insensitive, trailing
  # separators dropped), keeping the FIRST occurrence so the funnel's order is
  # preserved. A root with no usable path is always kept.
  defp dedupe(roots) do
    {kept, _seen} =
      Enum.reduce(roots, {[], MapSet.new()}, fn
        %__MODULE__{root: root} = linked, {kept, seen} when is_binary(root) ->
          key = root_key(root)

          if MapSet.member?(seen, key) do
            {kept, seen}
          else
            {[linked | kept], MapSet.put(seen, key)}
          end

        %__MODULE__{} = linked, {kept, seen} ->
          {[linked | kept], seen}
      end)

    Enum.reverse(kept)
  end

  defp root_key(root) do
    root
    |> Platform.safe_expand()
    |> Platform.normalize_separators()
    |> Platform.trim_trailing_separators()
  end

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil
end
