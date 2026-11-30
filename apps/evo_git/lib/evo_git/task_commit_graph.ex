defmodule EvoGit.TaskCommitGraph do
  @moduledoc """
  App-layer bridge between a persisted task row (`%EvoGit.TaskInfo{}`) and the
  pure `EvoGit.CommitGraph` data API: resolves a task's DURABLE commit refs
  (the ones that outlive a recycled agent) and derives the repo-aware base
  commit, so the dashboard can draw the WHOLE task — from its base through
  every branch, including agents that have already completed and been recycled.

  Why this exists: the dashboard's live-agent ranges (`{base_commit,
  current_commit}` per agent) disappear once `EvoGit.AgentScheduler.Lifecycle`
  recycles an agent — recycling deletes both its ETS rows AND its
  `evogit-agent-*` branch. The commits survive on DURABLE refs recorded on the
  task row: `commit_sha` + `branch_name` (the `genesis/agent_<hex>` result
  branch created in `EvoGit.Runtime.Helpers.merge_and_report/4`) and the
  per-repo entries in the result's `"repos"` map.

  A WORKSPACE task (a `vct:///workspaces/<slug>` run) carries no single
  worktree/branch pair on its row: its commits live per member inside
  `result["repos"]`, keyed by the member's stable `id`. `member_entries/1` and
  `member_entry/2` project those facts ONE per member (in stored order), while
  `task_repo_path/1` names the ONE repository (the PRIMARY member) a task-level
  git action must use and `resolve_refs/1`/`for_task/4` project the task-level
  view onto that primary member.

  Every function is TOTAL — bad/absent data normalizes to empty rather than
  raising (a corrupt task row or a missing registry process degrades to an
  empty ref set).
  """

  require Logger

  alias EvoGit.Adapters.Git
  alias EvoGit.CommitGraph
  alias EvoGit.Core.ForeignRepo
  alias EvoGit.Core.Workspace
  alias EvoGit.Core.Workspace.Member
  alias EvoGit.TaskInfo
  alias EvoGit.TaskRegistry.PrevTaskRepos

  @typedoc """
  ONE workspace member's review/commit-graph facts.

  Every key is present on every entry: a member with no recorded changes
  answers `changed?: false` and a `nil` branch, while a member repository that
  no longer exists answers `repo_present?: false` and keeps whatever recorded
  facts the result held.
  """
  @type member_entry :: %{
          member_id: String.t(),
          role: String.t(),
          name: String.t(),
          point: String.t() | nil,
          repo_path: String.t() | nil,
          branch_name: String.t() | nil,
          commit_sha: String.t() | nil,
          base_sha: String.t() | nil,
          changed?: boolean(),
          repo_present?: boolean()
        }

  @spec resolve_refs(TaskInfo.t() | nil) :: %{
          base_sha: String.t() | nil,
          tips: [String.t()],
          project_path: String.t() | nil
        }
  @doc """
  Resolves the DURABLE commit refs recorded on a task row (pure, no I/O).

  Gathers the task's `commit_sha` and `branch_name` (when non-blank) plus every
  `commit_sha` / `branch_name` under the result's STRING-keyed
  `"repos" => %{repo_id => %{"commit_sha" => ..., "branch_name" => ...}}` map.
  The persisted `result` is the DECODED result — an `{:ok, data}` tuple for a
  successful task — so both that tuple shape and a bare data map are accepted;
  `result` may also be `nil` or a legacy shape with no `"repos"` (never
  crashes). Tips are deduplicated with blanks dropped. `base_sha` is the task's
  `base_sha` when a non-blank string, else `nil`; `project_path` is
  `task.project_path`.

  A `nil` (or non-`%TaskInfo{}`) input yields
  `%{base_sha: nil, tips: [], project_path: nil}`.

  A WORKSPACE task is projected onto its PRIMARY member and stays PURE (no git
  call): `project_path` is the primary member's repository path (falling back
  to `task.project_path`), `base_sha` is that member's `repos` entry
  `base_sha` (else the task's own `base_sha`, else `nil`) and `tips` are the
  member entry's `commit_sha`/`branch_name` plus the task row's own
  `commit_sha`/`branch_name`. `:foreign_repos` is never consulted for a
  workspace task.
  """
  def resolve_refs(%TaskInfo{} = task) do
    case workspace(task) do
      %Workspace{} = workspace -> workspace_refs(task, workspace)
      nil -> legacy_refs(task)
    end
  end

  def resolve_refs(_task), do: empty_refs()

  # The pre-workspace behaviour, byte-identical: every `repos` entry of the
  # result contributes its refs to one flat tip list.
  defp legacy_refs(%TaskInfo{} = task) do
    tips =
      [task.commit_sha, task.branch_name]
      |> Kernel.++(repo_refs(task.result))
      |> normalize_tips()

    %{
      base_sha: blank_to_nil(task.base_sha),
      tips: tips,
      project_path: task.project_path
    }
  end

  # A workspace task's task-level view: the PRIMARY member's facts, never the
  # per-member list (that is `member_entries/1`).
  defp workspace_refs(%TaskInfo{} = task, %Workspace{} = workspace) do
    primary = Workspace.primary(workspace)
    entry = if primary, do: repos_entry(repos_map(task.result), primary.id)

    tips =
      normalize_tips([
        entry_field(entry, :commit_sha),
        entry_field(entry, :branch_name),
        task.commit_sha,
        task.branch_name
      ])

    %{
      base_sha: blank_to_nil(entry_field(entry, :base_sha)) || blank_to_nil(task.base_sha),
      tips: tips,
      project_path: primary_repo_path(primary) || task.project_path
    }
  end

  @spec resolve(TaskInfo.t() | String.t() | nil) :: %{
          base_sha: String.t() | nil,
          tips: [String.t()],
          project_path: String.t() | nil
        }
  @doc """
  Loads the task row via `EvoGit.TaskRegistry.get_task/1` and delegates to
  `resolve_refs/1`.

  Defensive by contract: a corrupt row (the Store raises on corrupt rows) or a
  missing/unreachable registry process degrades to the empty ref map rather
  than propagating the failure to the dashboard.
  """
  def resolve(task_id) do
    task_id
    |> load_task()
    |> resolve_refs()
  end

  ## Workspace members

  @spec member_entries(TaskInfo.t() | String.t() | nil) :: [member_entry()]
  @doc """
  ONE `t:member_entry/0` per workspace member, in the workspace's stored order.

  A non-workspace task (no usable `:workspace` opt) answers `[]`. A binary
  `task_id` loads the row through `EvoGit.TaskRegistry.get_task/1`; a `nil` or
  unknown row, a corrupt row or an unreachable registry answers `[]` too.

  Per-member facts come from the result's `repos` map, matched by the member's
  stable `id` (the decoded STRING-keyed shape and a live atom-keyed map are both
  accepted; a missing entry means "no facts"): `branch_name` and `commit_sha`
  are the entry's non-blank values or `nil`, and `base_sha` is the entry's
  non-blank `base_sha`, else the member repository's current HEAD — read via
  `EvoGit.Adapters.Git.rev_parse/1` ONLY when the member path is an existing
  directory, so git is never spawned for a path that is not one — else `nil`.

  `changed?` is `not is_nil(branch_name)`: a blank or absent `branch_name` means
  the member recorded no changes, which is rendered as "no changes" rather than
  an error (an unchanged member reports `commit_sha == base_sha` and no
  branch).

  `repo_present?` is `File.dir?/1` of the member path. A member repository that
  no longer exists still yields an ENTRY — `repo_present?: false`, the recorded
  branch/commit facts kept as-is, and `base_sha` from the recorded entry or
  `nil` — so degradation stays per-entry DATA, never an error and never a
  raise.
  """
  def member_entries(task) do
    with %TaskInfo{} = task <- load_task(task),
         %Workspace{} = workspace <- workspace(task) do
      Enum.map(workspace.members, &build_member_entry(&1, task))
    else
      _no_workspace -> []
    end
  end

  @spec member_entry(TaskInfo.t() | String.t() | nil, String.t() | nil) :: member_entry() | nil
  @doc """
  The SAME derivation as `member_entries/1` for ONE member `id` (via
  `EvoGit.Core.Workspace.member/2`), doing NO git/HEAD work for the other
  members.

  Any unusable input — no task, no workspace, no member with that id, a
  non-binary id — answers `nil`.
  """
  def member_entry(task, member_id) do
    with %TaskInfo{} = task <- load_task(task),
         %Workspace{} = workspace <- workspace(task),
         %Member{} = member <- Workspace.member(workspace, member_id) do
      build_member_entry(member, task)
    else
      _unusable -> nil
    end
  end

  @spec task_repo_path(TaskInfo.t() | String.t() | nil) :: String.t() | nil
  @doc """
  The ONE repository a TASK-LEVEL git action (a PR, a skill, an export, a
  resume) must use.

  A workspace task answers `EvoGit.Core.Workspace.primary/1`'s member path when
  non-blank (else `task.project_path`), because a workspace is a grouping of
  repositories and its PRIMARY member stands in for the task; a non-workspace
  task answers `task.project_path`. A binary `task_id` loads the row, and a
  `nil`/unknown row or a corrupt one answers `nil`.
  """
  def task_repo_path(task) do
    case load_task(task) do
      %TaskInfo{} = task ->
        case workspace(task) do
          %Workspace{} = workspace ->
            primary_repo_path(Workspace.primary(workspace)) || task.project_path

          nil ->
            task.project_path
        end

      _no_task ->
        nil
    end
  end

  @spec for_task(TaskInfo.t() | String.t(), String.t(), [String.t() | nil], keyword()) ::
          {:ok, map()}
  @doc """
  Builds the task-scoped commit graph for `repo_path` (the orchestrator used by
  the RPC pass-through).

  `task_id` is a binary id or an already-loaded `%EvoGit.TaskInfo{}` (a caller
  that holds the row skips the registry read).

  Steps:

    1. `refs = resolve(task_id)` — the durable refs (never raises).
    2. Resolve the SINGLE base for `repo_path`, first non-blank wins:
       a. `opts[:base_sha]` — an optional explicit caller override;
       b. the repo-aware task base — `refs.base_sha` when `repo_path ==
          `refs.project_path`, else the `:base_sha` of a matching entry in
          `opts[:foreign_repos]` (each entry normalized via
          `EvoGit.Core.ForeignRepo.normalize/1`, nils dropped) whose `:root ==
          repo_path`;
       c. a merge-base fallback — for the first resolvable ref among
          `refs.tips ++ live_tips`, `Git.merge_base(repo_path, "HEAD", ref)`.
          During a live run HEAD sits at the task base, so the merge-base of
          HEAD and a live agent's tip IS the task base; after completion the
          merge-base of HEAD and the durable result commit is the task base.
       d. otherwise `nil` (⇒ empty graph).
    3. `tips = refs.tips ++ live_tips` (deduped, blanks dropped).
    4. `EvoGit.CommitGraph.for_task(repo_path, base, tips, opts)`.

  `opts` is passed through to `CommitGraph.for_task/4` (`:limit`);
  `:base_sha`/`:foreign_repos` are consumed here only. Always returns
  `{:ok, %{commits: [commit], refs: %{sha => [ref_name]}, truncated: boolean}}`
  (`truncated: true` when any tip range was cut at `opts[:limit]` — the flag
  from `CommitGraph.for_task/4`, carried verbatim).

  A WORKSPACE task is graphed PER MEMBER: `repo_path` must name one of the
  workspace's member repositories (compared after normalizing separators,
  trailing slashes and `Path.expand/1`). That member's `repos` entry supplies
  the durable tips (`commit_sha`, `branch_name`), `base_sha` is the first
  non-blank of `opts[:base_sha]` → the entry's `base_sha` → a merge-base
  fallback, and the base commit is resolved from the member's OWN repository.
  A `repo_path` matching no member answers the empty graph with NO git call,
  and `opts[:foreign_repos]` is never consulted for a workspace task (its
  `foreign_base_for/2` branch is unreachable whenever `opts[:workspace]` is
  present).
  """
  def for_task(task_id, repo_path, live_tips, opts \\ []) do
    task = load_task(task_id)

    case workspace(task) do
      %Workspace{} = workspace ->
        workspace_task_graph(workspace, task, repo_path, live_tips, opts)

      nil ->
        legacy_task_graph(task, repo_path, live_tips, opts)
    end
  end

  defp legacy_task_graph(task, repo_path, live_tips, opts) do
    refs = resolve_refs(task)
    foreign_repos = normalize_foreign_repos(keyword_get(opts, :foreign_repos) || [])
    base = resolve_base(repo_path, refs, foreign_repos, live_tips, opts)
    tips = normalize_tips(refs.tips ++ List.wrap(live_tips))

    CommitGraph.for_task(repo_path, base, tips, opts)
  end

  defp workspace_task_graph(
         %Workspace{} = workspace,
         %TaskInfo{} = task,
         repo_path,
         live_tips,
         opts
       ) do
    case member_for_repo(workspace, repo_path) do
      %Member{} = member ->
        entry = repos_entry(repos_map(task.result), member.id)

        tips =
          normalize_tips(
            [entry_field(entry, :commit_sha), entry_field(entry, :branch_name)] ++
              List.wrap(live_tips)
          )

        base =
          with nil <- blank_to_nil(keyword_get(opts, :base_sha)),
               nil <- blank_to_nil(entry_field(entry, :base_sha)),
               nil <- merge_base_fallback(repo_path, tips) do
            nil
          end

        CommitGraph.for_task(repo_path, base, tips, opts)

      nil ->
        empty_graph()
    end
  end

  ## Base resolution

  # First non-blank wins: explicit override → repo-aware task base → merge-base
  # fallback → nil.
  defp resolve_base(repo_path, refs, foreign_repos, live_tips, opts) do
    with nil <- blank_to_nil(keyword_get(opts, :base_sha)),
         nil <- task_base_for_repo(repo_path, refs, foreign_repos),
         nil <- merge_base_fallback(repo_path, refs.tips ++ List.wrap(live_tips)) do
      nil
    end
  end

  # The repo-aware task base: the primary repo's task base when `repo_path`
  # matches the task's project path, else a writable/read-only foreign repo
  # entry's own `:base_sha` when its root matches.
  defp task_base_for_repo(
         repo_path,
         %{base_sha: base_sha, project_path: project_path},
         foreign_repos
       ) do
    if is_binary(project_path) and project_path == repo_path and is_binary(base_sha) do
      base_sha
    else
      foreign_base_for(repo_path, foreign_repos)
    end
  end

  defp foreign_base_for(repo_path, foreign_repos) do
    Enum.find_value(foreign_repos, fn %ForeignRepo{root: root, base_sha: base_sha} ->
      if root == repo_path, do: base_sha
    end)
  end

  # Merge-base of HEAD and the first resolvable candidate ref. `merge_base`
  # returns `{:error, ...}` for an unresolvable ref (e.g. unrelated history), so
  # the search moves on to the next candidate.
  defp merge_base_fallback(repo_path, candidate_refs) do
    candidate_refs
    |> normalize_tips()
    |> Enum.find_value(fn ref ->
      case Git.merge_base(repo_path, "HEAD", ref) do
        {:ok, sha} -> blank_to_nil(sha)
        {:error, {_, _}} -> nil
      end
    end)
  end

  ## Ref extraction

  # Walks the result's `repos` map defensively (see `repos_map/1`); every entry
  # contributes its own commit/branch refs to one flat tip list.
  defp repo_refs(result) do
    result
    |> repos_map()
    |> Enum.flat_map(fn {_repo_id, entry} -> entry_refs(entry) end)
  end

  # The result's `repos` map, or an empty map. A persisted `%TaskInfo{}.result`
  # holds the DECODED result — an `{:ok, data}` tuple for a successful task (see
  # `EvoGit.Store.Codec.decode_result/1`) whose `data` may (or may not) carry a
  # `"repos"` map. A bare map is also accepted so a caller-supplied plain data
  # map works too; result may be nil or a legacy shape without `"repos"`.
  defp repos_map(result) do
    case result_data(result) do
      %{} = data ->
        case fetch_repos(data) do
          repos when is_map(repos) -> repos
          _absent -> %{}
        end

      _no_data ->
        %{}
    end
  end

  defp result_data({:ok, data}), do: data
  defp result_data(result), do: result

  defp fetch_repos(result) do
    Map.get(result, "repos") || Map.get(result, :repos)
  end

  # The `repos` entry of ONE workspace member, matched by the member's stable
  # id. The decoded shape is STRING-keyed; a hand-built live map may key the
  # entry by atom, which is compared by NAME (never interned).
  defp repos_entry(repos, member_id) when is_map(repos) and is_binary(member_id) do
    Map.get(repos, member_id) ||
      Enum.find_value(repos, fn {key, entry} ->
        if atom_key_name(key) == member_id, do: entry
      end)
  end

  defp repos_entry(_repos, _member_id), do: nil

  defp atom_key_name(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp atom_key_name(_key), do: nil

  # A repos entry field under either spelling (a decoded row is STRING-keyed, a
  # live map atom-keyed).
  defp entry_field(entry, key) when is_map(entry) do
    case Map.get(entry, key) do
      nil -> Map.get(entry, Atom.to_string(key))
      value -> value
    end
  end

  defp entry_field(_entry, _key), do: nil

  defp entry_refs(entry) when is_map(entry) do
    [entry_field(entry, :commit_sha), entry_field(entry, :branch_name)]
  end

  defp entry_refs(_entry), do: []

  ## Workspace members

  # The task's `%Workspace{}` facts, or nil for a non-workspace run. The opt is
  # read through `EvoGit.Core.Workspace.from_opts/1`, which is TOTAL.
  defp workspace(%TaskInfo{opts: opts}), do: Workspace.from_opts(opts_value(opts, :workspace))
  defp workspace(_task), do: nil

  # The value of a task opt under either spelling: a decoded row is a keyword
  # list with atomized known keys, a hand-built one may use string keys.
  defp opts_value(opts, key) when is_list(opts) do
    case Keyword.get(opts, key) do
      nil -> :proplists.get_value(Atom.to_string(key), opts, nil)
      value -> value
    end
  end

  defp opts_value(opts, key) when is_map(opts) do
    case Map.get(opts, key) do
      nil -> Map.get(opts, Atom.to_string(key))
      value -> value
    end
  end

  defp opts_value(_opts, _key), do: nil

  # ONE member's facts: the member's own fields plus whatever the result
  # recorded for its id. `base_sha` falls back to the repository's current HEAD
  # only when the member path is an existing directory (`head_sha/1`).
  defp build_member_entry(%Member{} = member, %TaskInfo{} = task) do
    repo_path = member.path
    entry = repos_entry(repos_map(task.result), member.id)
    branch_name = blank_to_nil(entry_field(entry, :branch_name))

    %{
      member_id: member.id,
      role: member.role,
      name: member.name,
      point: member.point,
      repo_path: repo_path,
      branch_name: branch_name,
      commit_sha: blank_to_nil(entry_field(entry, :commit_sha)),
      base_sha: blank_to_nil(entry_field(entry, :base_sha)) || head_sha(repo_path),
      changed?: not is_nil(branch_name),
      repo_present?: repo_present?(repo_path)
    }
  end

  defp primary_repo_path(%Member{path: path}), do: blank_to_nil(path)
  defp primary_repo_path(_member), do: nil

  defp repo_present?(path) when is_binary(path) and path != "", do: File.dir?(path)
  defp repo_present?(_path), do: false

  # HEAD of a member repository, read ONLY for a path that is an existing
  # directory, so git is never spawned for a member whose repository is gone.
  defp head_sha(path) when is_binary(path) and path != "" do
    if File.dir?(path) do
      case Git.rev_parse(path) do
        {:ok, sha} -> blank_to_nil(sha)
        {:error, _reason} -> nil
      end
    end
  end

  defp head_sha(_path), do: nil

  # The workspace member whose repository IS `repo_path` (compared after
  # normalizing separators, trailing slashes and `Path.expand/1`), or nil.
  defp member_for_repo(%Workspace{members: members}, repo_path) when is_binary(repo_path) do
    target = normalize_repo_path(repo_path)
    Enum.find(members, &(normalize_repo_path(&1.path) == target))
  end

  defp member_for_repo(_workspace, _repo_path), do: nil

  # One spelling for repository paths: forward slashes, no trailing separator,
  # expanded. A non-binary normalizes to nil and never matches a real path.
  defp normalize_repo_path(path) when is_binary(path) do
    path
    |> String.replace("\\", "/")
    |> String.trim_trailing("/")
    |> Path.expand()
  end

  defp normalize_repo_path(_path), do: nil

  ## Task loading

  # ONE defensive task load shared by every entry point: a `%TaskInfo{}` passes
  # through, a binary id is read from the registry, anything else is nil.
  defp load_task(%TaskInfo{} = task), do: task

  defp load_task(task_id) when is_binary(task_id) do
    EvoGit.TaskRegistry.get_task(task_id)
  rescue
    e ->
      # Justified rescue: the Store raises on a corrupt row and the registry
      # process may be absent or restarting, while every caller of this module
      # is a review surface that must degrade to "no task facts" instead of
      # crashing.
      Logger.debug("TaskCommitGraph.load_task/1 failed for #{task_id}: #{Exception.message(e)}")
      nil
  catch
    kind, reason ->
      # The same boundary as the rescue above: a registry call may also EXIT
      # (a timeout or a dead process), which is not an exception.
      Logger.debug(
        "TaskCommitGraph.load_task/1 failed for #{task_id}: #{inspect({kind, reason})}"
      )

      nil
  end

  defp load_task(_task), do: nil

  # Normalizes persisted/task-opt foreign-repo entries (%ForeignRepo{} structs or
  # STRING-keyed Codec round-trip maps) into structs, dropping unparseable ones.
  # Reuses the shared helper in `EvoGit.TaskRegistry.PrevTaskRepos`.
  defp normalize_foreign_repos(list) do
    PrevTaskRepos.normalize_foreign_repos(list)
  end

  ## Shared helpers

  defp normalize_tips(tips) when is_list(tips) do
    tips
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
  end

  defp normalize_tips(_tips), do: []

  # Coerces a value to a non-blank string or nil (blank/whitespace-only strings
  # and non-strings become nil).
  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp keyword_get(opts, key) do
    if is_list(opts) and Keyword.keyword?(opts), do: Keyword.get(opts, key), else: nil
  end

  defp empty_refs, do: %{base_sha: nil, tips: [], project_path: nil}

  defp empty_graph, do: {:ok, %{commits: [], refs: %{}, truncated: false}}
end
