defmodule EvoGit.TaskRegistry.PrevTaskRepos do
  @moduledoc """
  Defensive reading of the per-repo `repos` map embedded in a previous task's
  result, for continued tasks.

  The runtime streams a `repos` map into the task report — one entry per
  workspace MEMBER (`docs/workspace-model.md` §3) — each entry shaped
  `%{"commit_sha" => sha, "branch_name" => branch, "base_sha" => sha}`. After
  the SQLite Codec JSON round trip (`EvoGit.Store.Codec`) the top-level `repos`
  key stays a STRING key (`@result_data_fields` does not include `repos`) and
  its entries are string-keyed maps — so every read here is defensive
  (`case`/`Map.get` with atom fallbacks, no try/rescue).

  Used by `EvoGit.TaskRegistry.MergeContext` and
  `EvoGit.TaskRegistry.ResumeContext` to seed `:workspace_bases`
  (`workspace_bases/2`) from that per-member `repos` map. All functions are
  pure — no I/O, no GenServer.
  """

  alias EvoGit.Core.Workspace
  alias EvoGit.TaskInfo

  @doc """
  Returns the (string-keyed) `repos` map from a previous task's result, or
  `%{}` when there is none (result nil, `{:ok, non-map-data}`, missing/blank
  `repos`, or a non-map `repos` value).
  """
  @spec prev_repos_map(%TaskInfo{} | nil) :: map()
  def prev_repos_map(%TaskInfo{result: {:ok, data}}) when is_map(data) do
    case Map.get(data, "repos") || Map.get(data, :repos, %{}) do
      repos when is_map(repos) -> repos
      _ -> %{}
    end
  end

  def prev_repos_map(_), do: %{}

  @doc """
  Returns the commit sha recorded for `repo_id` in a previous task's `repos`
  map, or nil when the repo has no entry / no usable commit sha. Reads the
  entry's `"commit_sha"` (string key first, atom fallback) and only returns
  non-empty binaries.
  """
  @spec repo_commit_sha(map(), String.t()) :: String.t() | nil
  def repo_commit_sha(repos, repo_id) when is_map(repos) and is_binary(repo_id) do
    case Map.get(repos, repo_id) do
      repo_map when is_map(repo_map) ->
        case Map.get(repo_map, "commit_sha") || Map.get(repo_map, :commit_sha) do
          sha when is_binary(sha) and sha != "" -> sha
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def repo_commit_sha(_repos, _repo_id), do: nil

  @doc """
  Returns the per-member starting-commit map seeded from a previous task's
  `repos` map for a NEW workspace run: `%{member_id => base_sha}`, restricted to
  the members the CURRENT workspace actually has (intersection of the previous
  result's `repos` keys and `workspace`'s ordered member ids). Each value is the
  previous task's `repos[member_id]["commit_sha"]` when it is a non-empty binary;
  a member with no usable commit is OMITTED (the runtime then falls back to that
  member repository's HEAD). TOTAL and PURE: a nil/garbage previous task or
  workspace answers `%{}`.
  """
  @spec workspace_bases(%TaskInfo{} | nil, Workspace.t() | map() | nil) ::
          %{optional(String.t()) => String.t()}
  def workspace_bases(prev_task, workspace) do
    workspace = Workspace.from_opts(workspace)
    repos = prev_repos_map(prev_task)

    workspace
    |> Workspace.member_ids()
    |> Enum.reduce(%{}, fn member_id, acc ->
      case repo_commit_sha(repos, member_id) do
        nil -> acc
        sha -> Map.put(acc, member_id, sha)
      end
    end)
  end

  @doc """
  Reads the CURRENT task opt that marks a WORKSPACE run (`:workspace`, either key
  spelling), or `nil` when the task is not a workspace run. Any non-nil,
  non-`false` value counts (a malformed map still marks a workspace run),
  matching `EvoGit.TaskRegistry.RuntimeOpts` admission. PURE/TOTAL.
  """
  @spec workspace_opt(keyword() | term()) :: term() | nil
  def workspace_opt(opts) when is_list(opts) do
    case Keyword.fetch(opts, :workspace) do
      {:ok, value} when not is_nil(value) and value != false -> value
      _ -> string_workspace_opt(opts)
    end
  end

  def workspace_opt(_opts), do: nil

  defp string_workspace_opt(opts) do
    case List.keyfind(opts, "workspace", 0) do
      {"workspace", value} when not is_nil(value) and value != false -> value
      _ -> nil
    end
  end
end
