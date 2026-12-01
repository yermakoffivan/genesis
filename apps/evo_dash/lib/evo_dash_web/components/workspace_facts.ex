defmodule EvoDashWeb.WorkspaceFacts do
  @moduledoc """
  Pure, TOTAL readers for the WORKSPACE facts a task row carries.

  A workspace is the project unit (`docs/workspace-model.md` §1): one immutable
  `vct:///workspaces/<slug>` point, an editable display name and an ORDERED
  member list of real git repositories. A task admitted on a workspace point is
  a WORKSPACE RUN: its opts carry `:workspace` (the
  `%EvoGit.Core.Workspace{}` / STRING-keyed `EvoGit.Core.Workspace.to_map/1`
  value, i.e. `"point"`, `"slug"`, `"name"`, `"path"`, `"members"`) plus
  `:workspace_point` / `:vct_point`, and its result carries
  `repos: %{member_id => %{"commit_sha" => sha, "branch_name" => branch | nil,
  "base_sha" => sha}}` (the PRIMARY member mirrored into the top-level
  `commit_sha`/`branch_name`) plus `vct: %{"point" => point, "commit_sha" =>
  sha}` for the workspace-context commit in the VCT root repository.

  Every reader accepts the shapes the dashboard hands around — a task SUMMARY
  map, a `%EvoGit.TaskInfo{}` struct, a decoded opts keyword list or opts map,
  a result envelope and `nil` — and is total: a LEGACY task (no `:workspace`
  opt, old result shape) reads as "not a workspace run" and every member
  reader answers `[]`, so it renders exactly as before.

  This is the ONE spelling of these facts shared by the task card, the tasks
  page, the review page, the agents page and the export controller.
  """

  alias EvoGit.Core.Workspace

  @roles ["primary", "member"]

  @typedoc """
  ONE workspace member: the stable `id`, its `role` (`"primary"` for the first
  member), display `name`, absolute `path` (`nil` when the member ref no longer
  resolves) and VCT `point` (when the member repository is linked).
  """
  @type member :: %{
          id: String.t(),
          role: String.t(),
          name: String.t(),
          path: String.t() | nil,
          point: String.t() | nil
        }

  @typedoc """
  ONE member's repo facts — the roster entry joined with the result's `repos`
  entry. `changed?` is `branch_name != nil`: an unchanged member keeps an entry
  with a nil branch ("no changes").
  """
  @type repo_entry :: %{
          id: String.t(),
          role: String.t(),
          name: String.t(),
          path: String.t() | nil,
          point: String.t() | nil,
          commit_sha: String.t() | nil,
          branch_name: String.t() | nil,
          base_sha: String.t() | nil,
          changed?: boolean()
        }

  # ---------------------------------------------------------------------------
  # opts / result containers
  # ---------------------------------------------------------------------------

  @doc """
  Extracts the opts container from a task summary map, a `%EvoGit.TaskInfo{}`
  struct, a decoded opts keyword list or an opts map. `nil` for anything else.
  """
  @spec opts(term()) :: keyword() | map() | nil
  def opts(subject) when is_list(subject), do: subject
  def opts(%Workspace{}), do: nil
  def opts(%{opts: opts}) when is_list(opts) or is_map(opts), do: opts
  def opts(%{"opts" => opts}) when is_list(opts) or is_map(opts), do: opts
  def opts(_subject), do: nil

  @doc """
  The task's result, normalized to the stored shape: the `{:ok, data}` /
  `{:error, reason}` envelope, a bare result data map, or `nil`.

  Accepts a summary/`%TaskInfo{}` subject (its `:result` / `"result"` field) as
  well as an already-unwrapped result.
  """
  @spec result_of(term()) :: term()
  def result_of({:ok, _data} = envelope), do: envelope
  def result_of({:error, _reason} = envelope), do: envelope
  def result_of(%{result: result}), do: result
  def result_of(%{"result" => result}), do: result

  def result_of(%{} = data) do
    if Map.has_key?(data, :repos) or Map.has_key?(data, "repos") or
         Map.has_key?(data, :vct) or Map.has_key?(data, "vct") do
      data
    end
  end

  def result_of(_subject), do: nil

  # ---------------------------------------------------------------------------
  # workspace / point / name
  # ---------------------------------------------------------------------------

  @doc """
  The task's workspace as a `%EvoGit.Core.Workspace{}`, built from the
  `:workspace` opt through `EvoGit.Core.Workspace.from_opts/1`.

  `nil` means "not a workspace run" — a legacy task, a garbage opt value or a
  map without a usable point.
  """
  @spec workspace(term()) :: Workspace.t() | nil
  def workspace(subject) do
    subject
    |> fetch_opt(:workspace)
    |> Workspace.from_opts()
  end

  @doc """
  `true` when the task is a WORKSPACE RUN: it carries usable workspace facts,
  or its point is a `vct:///workspaces/<slug>` point.

  Total: a legacy task answers `false`.
  """
  @spec workspace?(term()) :: boolean()
  def workspace?(subject) do
    workspace(subject) != nil or Workspace.point?(point(subject))
  end

  @doc """
  The workspace point of the task, or `nil`.

  Sources, first non-blank wins: the `:workspace` facts' `"point"`, the
  `:workspace_point` opt, the `:vct_point` opt, the result's `vct` entry point.
  """
  @spec point(term()) :: String.t() | nil
  def point(subject) do
    workspace_point(subject) || blank_to_nil(fetch_opt(subject, :workspace_point)) ||
      blank_to_nil(fetch_opt(subject, :vct_point)) || context_point(result_of(subject))
  end

  @doc """
  The workspace's editable display name, or `nil` for a legacy task.
  """
  @spec name(term()) :: String.t() | nil
  def name(subject) do
    case workspace(subject) do
      %Workspace{name: name} -> blank_to_nil(name)
      nil -> nil
    end
  end

  @doc """
  `true` when the persisted opts carry the HISTORICAL `:virtual_node == true`
  flag (a task created by an older build on a workspace point).

  Existing tasks keep rendering safely; new code branches on `workspace?/1`.
  """
  @spec legacy_virtual_node?(term()) :: boolean()
  def legacy_virtual_node?(subject), do: fetch_opt(subject, :virtual_node) == true

  @doc """
  `false` for a workspace run (a workspace run is never pausable) and for a
  legacy virtual-node task; `true` for every ordinary task.
  """
  @spec pausable?(term()) :: boolean()
  def pausable?(subject), do: not (workspace?(subject) or legacy_virtual_node?(subject))

  @doc """
  The canonical VCT point of the task (alias of `point/1`) — kept for the
  older call sites that read a "virtual node point".
  """
  @spec vct_point(term()) :: String.t() | nil
  def vct_point(subject), do: point(subject)

  # ---------------------------------------------------------------------------
  # member roster
  # ---------------------------------------------------------------------------

  @doc """
  The workspace member ROSTER in stored order (primary first), read from the
  `:workspace` opt.

  Unlike `EvoGit.Core.Workspace.from_opts/1` — which drops a member without a
  path because it cannot be executed in — this reader KEEPS an unresolved
  member (`path: nil`) so the review surface can show it as missing. A member
  without an id falls back to its name, then to its path's basename.

  `[]` for a legacy task or an empty/garbage roster.
  """
  @spec members(term()) :: [member()]
  def members(subject) do
    subject
    |> workspace_map()
    |> raw_members()
    |> Enum.with_index()
    |> Enum.flat_map(fn {member, index} ->
      case normalize_member(member, index) do
        nil -> []
        member -> [member]
      end
    end)
  end

  @doc "Every member id, in stored order (`[]` for a legacy task)."
  @spec member_ids(term()) :: [String.t()]
  def member_ids(subject), do: Enum.map(members(subject), & &1.id)

  @doc """
  The PRIMARY member id (the first member, `role: "primary"`), or `nil`.
  """
  @spec primary_id(term()) :: String.t() | nil
  def primary_id(subject) do
    case members(subject) do
      [] -> nil
      [%{id: id} | _rest] -> id
    end
  end

  @doc "The number of workspace members (`0` for a legacy task)."
  @spec member_count(term()) :: non_neg_integer()
  def member_count(subject), do: length(members(subject))

  @doc """
  `true` when the task is a MULTI-REPO task: a workspace run with more than
  one member.
  """
  @spec multi_repo?(term()) :: boolean()
  def multi_repo?(subject), do: member_count(subject) > 1

  @doc """
  The member with the given stable `id`, or `nil`.
  """
  @spec member(term(), term()) :: member() | nil
  def member(subject, id) when is_binary(id) do
    Enum.find(members(subject), &(&1.id == id))
  end

  def member(_subject, _id), do: nil

  # ---------------------------------------------------------------------------
  # result repos → per-member entries
  # ---------------------------------------------------------------------------

  @doc """
  The result's `repos` map normalized to `%{member_id => %{commit_sha,
  branch_name, base_sha}}` with STRING ids and blank values as `nil`.

  Both atom- and string-keyed entries are read defensively; non-map entries are
  dropped; `%{}` for a legacy result (no `repos` key) or any unusable input.
  """
  @spec result_repos(term()) :: %{String.t() => map()}
  def result_repos(result) do
    case unwrap(result) do
      %{} = data ->
        case Map.get(data, :repos) || Map.get(data, "repos") do
          %{} = repos ->
            Enum.reduce(repos, %{}, fn
              {id, entry}, acc when is_map(entry) ->
                Map.put(acc, to_string(id), %{
                  commit_sha: entry_value(entry, :commit_sha),
                  branch_name: entry_value(entry, :branch_name),
                  base_sha: entry_value(entry, :base_sha)
                })

              _other, acc ->
                acc
            end)

          _absent ->
            %{}
        end

      _no_result ->
        %{}
    end
  end

  @doc """
  ONE `t:repo_entry/0` per workspace member, in MEMBER ORDER (primary first),
  joining the roster with the result's `repos` map.

  A member with no changes keeps its entry with `changed?: false` and a nil
  branch; a member whose repository no longer resolves keeps its entry with a
  nil `path`. `[]` for a legacy task.
  """
  @spec repo_entries(term()) :: [repo_entry()]
  def repo_entries(subject), do: repo_entries(subject, result_of(subject))

  @doc """
  Same as `repo_entries/1` but with an EXPLICIT result (the card passes the
  lazily-fetched detail result while its summary stays the source of the
  roster).
  """
  @spec repo_entries(term(), term()) :: [repo_entry()]
  def repo_entries(subject, result) do
    repos = result_repos(result)

    subject
    |> members()
    |> Enum.map(fn member ->
      repos_entry = Map.get(repos, member.id) || %{}

      branch_name = entry_value(repos_entry, :branch_name)

      Map.merge(member, %{
        commit_sha: entry_value(repos_entry, :commit_sha),
        branch_name: branch_name,
        base_sha: entry_value(repos_entry, :base_sha),
        changed?: not is_nil(branch_name)
      })
    end)
  end

  @doc """
  `true` when at least one member recorded changes; `false` for a legacy task.
  """
  @spec any_changes?(term()) :: boolean()
  def any_changes?(subject), do: Enum.any?(repo_entries(subject), & &1.changed?)

  # ---------------------------------------------------------------------------
  # workspace-context commit (result `vct` entry)
  # ---------------------------------------------------------------------------

  @typedoc "The workspace-context commit facts a result records."
  @type context_facts :: %{point: String.t() | nil, commit_sha: String.t() | nil}

  @doc """
  The result's `vct` entry as `%{point: point | nil, commit_sha: sha | nil}`, or
  `nil` when the result carries no usable `vct` map.

  That commit lives in the VCT ROOT repository (the workspace's own
  `CONTEXT.md` commit), never on a member branch.
  """
  @spec vct_root_result(term()) :: context_facts() | nil
  def vct_root_result(result) do
    with %{} = data <- unwrap(result),
         vct when is_map(vct) <- Map.get(data, :vct) || Map.get(data, "vct") do
      point = blank_to_nil(Map.get(vct, :point) || Map.get(vct, "point"))
      sha = blank_to_nil(Map.get(vct, :commit_sha) || Map.get(vct, "commit_sha"))

      if point || sha, do: %{point: point, commit_sha: sha}
    else
      _absent -> nil
    end
  end

  @doc "The workspace-context commit sha carried by a task result, or `nil`."
  @spec vct_root_commit(term()) :: String.t() | nil
  def vct_root_commit(result) do
    case vct_root_result(result) do
      %{commit_sha: sha} -> sha
      nil -> nil
    end
  end

  @doc "The workspace point carried by a task result, or `nil`."
  @spec vct_root_point(term()) :: String.t() | nil
  def vct_root_point(result) do
    case vct_root_result(result) do
      %{point: point} -> point
      nil -> nil
    end
  end

  @doc "Alias of `vct_root_commit/1` — the workspace-context commit."
  @spec context_commit(term()) :: String.t() | nil
  def context_commit(result), do: vct_root_commit(result)

  @doc "Alias of `vct_root_point/1` — the workspace point recorded by the run."
  @spec context_point(term()) :: String.t() | nil
  def context_point(result), do: vct_root_point(result)

  # ---------------------------------------------------------------------------
  # internals
  # ---------------------------------------------------------------------------

  # The `:workspace` opt as a STRING-keyed map (what `to_map/1` produces), so
  # one reader handles a live struct, an atom-keyed map and a decoded opt.
  defp workspace_map(subject) do
    case fetch_opt(subject, :workspace) do
      %Workspace{} = workspace -> Workspace.to_map(workspace)
      %{} = map -> map
      _absent -> nil
    end
  end

  defp workspace_point(subject) do
    case workspace_map(subject) do
      %{} = map -> map |> raw_field(:point) |> blank_to_nil()
      _absent -> nil
    end
  end

  defp raw_members(%{} = map) do
    case map |> raw_field(:members) do
      members when is_list(members) -> members
      _absent -> []
    end
  end

  defp raw_members(_map), do: []

  # A roster entry keeps an unresolved member (nil path) and derives the id from
  # the name then the path basename, mirroring `Workspace`'s normalization. A
  # member with no id, name or path at all is not a member.
  defp normalize_member(%{} = member, index) do
    path = member |> raw_field(:path) |> blank_to_nil()
    name = member |> raw_field(:name) |> blank_to_nil()
    id = member |> raw_field(:id) |> blank_to_nil() || name || basename(path)

    if is_binary(id) do
      %{
        id: id,
        role: role(member |> raw_field(:role), index),
        name: name || id,
        path: path,
        point: member |> raw_field(:point) |> blank_to_nil()
      }
    end
  end

  defp normalize_member(_member, _index), do: nil

  defp role(role, _index) when role in @roles, do: role
  defp role(_role, 0), do: "primary"
  defp role(_role, _index), do: "member"

  defp basename(path) when is_binary(path) do
    path
    |> String.replace("\\", "/")
    |> String.split("/", trim: true)
    |> List.last()
  end

  defp basename(_path), do: nil

  # Reads one field under EITHER spelling (a live caller hands atoms, a decoded
  # persisted opt and `to_map/1` hand strings).
  defp raw_field(%{} = map, key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key))
      value -> value
    end
  end

  defp entry_value(%{} = entry, key) do
    blank_to_nil(Map.get(entry, key)) || blank_to_nil(Map.get(entry, Atom.to_string(key)))
  end

  # Reads one opt by atom or string key from a keyword list or a map.
  defp fetch_opt(subject, key) do
    case opts(subject) do
      opts when is_list(opts) ->
        case List.keyfind(opts, key, 0) do
          {^key, value} -> value
          nil -> keyword_string_value(opts, Atom.to_string(key))
        end

      opts when is_map(opts) ->
        cond do
          Map.has_key?(opts, key) -> Map.get(opts, key)
          Map.has_key?(opts, Atom.to_string(key)) -> Map.get(opts, Atom.to_string(key))
          true -> nil
        end

      _absent ->
        nil
    end
  end

  defp keyword_string_value(opts, key) do
    case List.keyfind(opts, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp unwrap({:ok, data}) when is_map(data), do: data
  defp unwrap({:error, _reason}), do: nil
  defp unwrap(data) when is_map(data), do: data
  defp unwrap(_other), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
