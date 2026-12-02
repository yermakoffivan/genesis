defmodule EvoDashWeb.ReviewLive.LoadData do
  @moduledoc """
  Async review-data load for `EvoDashWeb.ReviewLive`.

  Runs the whole review-page load sequence (task, merge targets, review
  metadata, commits, and — on the `:commit` route — the commit-inspection
  data) OUTSIDE the LiveView process, in a supervised task. `LoadRequest`
  starts the task and stamps the workbench scope on its result; the LiveView
  applies the result from `{:review_data_loaded, ...}` messages.

  The task row itself comes from the LITE read (`get_task_lite/2`): result,
  opts, SHAs, timestamps, usage and agent_count — but NOT the archive, which
  is fetched separately, on demand, by
  `EvoDashWeb.ReviewLive.ArchiveLoad` (the load-result map carries no archive
  key at all, so applying a load can never wipe an archive already on screen).

  `load/3` returns a plain assigns map (no socket) so it can run in any
  process. All review operations run on the node being viewed: local →
  direct call, remote → RPC to the remote daemon (its own TaskRegistry + its
  own filesystem). RemoteNode returns the verbatim underlying value in both
  paths, so the pattern matches are identical for local and remote.
  """

  use Gettext, backend: EvoDashWeb.Gettext

  # The render-body derivations (aggregate stats, the PRIMARY lookup and the
  # aggregate completion status) are computed ONCE here, at load time, and
  # cached as assigns — the page's render reads them instead of re-walking
  # `@review_repos` on every tab switch / keystroke / broadcast.
  alias EvoDashWeb.ReviewLive.Aggregates

  # The terminal-outcome matrix (how much of the review machinery an outcome
  # may use) — pure and total, computed from the already-fetched task below.
  alias EvoDashWeb.ReviewLive.Outcome

  # The ONE spelling of the WORKSPACE facts a task carries (the `:workspace`
  # opt, its ordered member roster, the result `repos` map and the `vct`
  # workspace-context commit) — shared with the task card, tasks page, agents
  # page and export controller.
  alias EvoDashWeb.WorkspaceFacts

  @doc """
  Loads all review-page data for `task_id` on `node`.

  Options:
    * `:live_action` — `:show` or `:commit`. The `:commit` route additionally
      loads the commit-inspection data (header + file list).
    * `:inspect_commit_sha` — the commit being inspected (commit route only).

  Returns `{:ok, assigns_map} | {:error, reason_string}` — the error string
  is already gettext-wrapped for display.
  """
  def load(node, task_id, opts \\ []) do
    live_action = Keyword.get(opts, :live_action)
    inspect_commit_sha = Keyword.get(opts, :inspect_commit_sha)
    repo_id = Keyword.get(opts, :repo_id, "primary")

    # LITE task read: the heavy `archive_metadata` blob is NOT transferred (its
    # result data carries no `:archive_records` either). The archive is a
    # separate, on-demand load — see `EvoDashWeb.ReviewLive.ArchiveLoad`.
    case EvoDash.NodeContext.get_task_lite(node, task_id) do
      nil ->
        {:error, gettext("Task not found. It may have been deleted.")}

      task ->
        assigns = build_assigns(node, task_id, task)

        assigns =
          if live_action == :commit do
            Map.merge(
              assigns,
              commit_inspection(
                node,
                assigns.review_repos,
                repo_id,
                inspect_commit_sha,
                assigns.vct_commit_sha
              )
            )
          else
            # The route's `repo_id` may name a member that the roster no longer
            # carries (or none at all): fall back to the FIRST entry, which is
            # the primary member for a workspace and the sole legacy entry.
            active_repo =
              Enum.find(assigns.review_repos, &(&1.repo_id == repo_id)) ||
                List.first(assigns.review_repos)

            %{assigns | active_repo_id: (active_repo && active_repo.repo_id) || "primary"}
          end

        {:ok, assigns}
    end
  end

  @doc """
  Whether the reviewed repo at `repo_path` is accessible on `node`.

  Mirrors `MergeCheck.repo_available?/2`'s gate: on the local node the path
  must be an existing directory; on remote nodes availability is derived from
  RPC results (a bare path is enough to attempt the check). The spawned load
  task runs in the same VM as the LiveView, so the `node == node()`
  comparison is still correct.
  """
  def repo_available?(node, repo_path) do
    if node == node() do
      repo_path != nil && File.dir?(repo_path)
    else
      repo_path != nil
    end
  end

  # Builds the full review-page assigns map (the ~30 keys the template reads)
  # from a fetched task. The per-repo data (branch existence, review metadata,
  # commits, merge targets) lives in the `@review_repos` list — one entry per
  # reviewable repo, PRIMARY FIRST — and the flat assigns are projected from
  # the primary entry. A WORKSPACE run gets one entry per workspace member
  # (unchanged and unresolved members included); a legacy task gets exactly one
  # `"primary"` entry.
  defp build_assigns(node, task_id, task) do
    result = task.result
    repo_path = task.opts[:path]

    {commit_sha, branch_name, agent_summary, pr_url, pr_title} =
      case result do
        {:ok,
         %{
           commit_sha: sha,
           branch_name: branch,
           result: summary,
           pr_url: url,
           pr_title: title
         }} ->
          {sha, branch, summary, url, title}

        _ ->
          {nil, nil, nil, nil, nil}
      end

    objective = (task.opts[:prompt] || task.opts[:objective]) |> to_string() |> String.trim()

    commit_sha = commit_sha || task.commit_sha

    # A WORKSPACE run (`docs/workspace-model.md` §1/§3) covers one or more
    # member projects: its
    # roster is the source of `@review_repos`, so every member — the primary,
    # a member without changes (nil branch) and a member whose repository no
    # longer resolves (nil path) — keeps its own card. A legacy task has no
    # roster and renders exactly as before.
    workspace? = WorkspaceFacts.workspace?(task)

    review_repos = build_review_repos(node, task, repo_path, commit_sha, branch_name)

    # The primary entry is always first (LEGACY tasks have exactly one entry) —
    # the flat assigns below are projected from it, so every read is nil-safe
    # (`@review_repos` can be empty).
    primary = Aggregates.primary(review_repos)

    title =
      Enum.find([pr_title, objective, primary && primary.branch_name, task_id], &present_text?/1)

    # A workspace run owns no single repo/branch to resume from, so it is never
    # resumable (`docs/workspace-model.md` §3); a legacy task resumes when its
    # primary repo is reachable and has a commit to start from.
    can_resume =
      primary != nil and not workspace? and repo_available?(node, primary.repo_path) and
        (primary.commit_sha != nil or primary.branch_name == nil)

    rs = task.review_status

    # The persisted review_status wins; otherwise the review is simply :open.
    # NO forcing to :no_changes merely because the primary produced no branch —
    # a task whose primary made no changes but whose OTHER members DID gets a
    # NORMAL/OPEN review state (and the fully-no-change task is dismissed via
    # "Mark as read" — see `is_no_changes`).
    review_status =
      if rs != nil do
        rs
      else
        :open
      end

    # "No changes anywhere": NO repo in @review_repos produced a branch. This is
    # the single predicate driving the page's no-change dismissal (the "Mark as
    # read" primary action in task_actions). Uses the shared component helper so
    # the "has changes?" definition never diverges.
    is_no_changes =
      review_repos != [] and
        not Enum.any?(review_repos, &EvoDashWeb.ReviewComponents.RepoCards.repo_has_changes?/1)

    # Persist SHAs when loading from branch (for future post-merge access).
    # PRIMARY-scoped by design: task.base_sha/commit_sha are the primary's;
    # every other member's SHAs already live in the persisted `repos` result map.
    if (primary && primary.branch_exists && primary.review_data && is_nil(task.base_sha)) and
         primary.base_sha do
      EvoDash.NodeContext.set_review_metadata(node, task_id, primary.base_sha, primary.commit_sha)
    end

    # The workbench scope is the task's OWN stored project path: a WORKSPACE
    # run stores the workspace directory (`<vct_dir>/workspaces/<slug>`), never
    # the primary member's checkout, and the shell's right-dock History filters
    # tasks by comparing that scope with the stored `project_path` — scoping it
    # to the primary member would list no task at all (and point the shell's
    # "open in workbench" links at the member). A legacy task keeps the primary
    # repo's path; `repo_path` below stays the primary member either way.
    workbench_project =
      if workspace? do
        Map.get(task, :project_path) || (primary && primary.repo_path)
      else
        primary && primary.repo_path
      end

    # The workspace point (opts `:workspace`/`:workspace_point`/`:vct_point`
    # first, the result's `vct` entry as the fallback) and the workspace-context
    # commit the result recorded in the VCT ROOT repository.
    vct_point = WorkspaceFacts.point(task)

    %{
      loading: false,
      error: nil,
      title: title,
      task_type: task.type,
      branch_name: primary && primary.branch_name,
      commit_sha: primary && primary.commit_sha,
      base_sha: primary && primary.base_sha,
      agent_summary: agent_summary,
      review_status: review_status,
      branch_exists: (primary && primary.branch_exists) || false,
      can_resume: can_resume || false,
      is_no_changes: is_no_changes,
      has_pr: pr_url != nil,
      pr_url: pr_url,
      review_data: primary && primary.review_data,
      expanded_files: %{},
      file_context_levels: %{},
      selected_file: nil,
      repo_path: primary && primary.repo_path,
      workbench_project: workbench_project,
      objective: objective,
      commits: (primary && primary.commits) || [],
      task_usage: task.usage,
      agent_count: task.agent_count,
      task_status: task.status,
      model_id: task.model_id,
      started_at: task.started_at,
      finished_at: task.finished_at,
      merge_targets: (primary && primary.merge_targets) || [],
      default_merge_target: primary && primary.default_merge_target,
      merge_status: primary && primary.merge_status,
      review_repos: review_repos,
      active_repo_id: active_repo_id(review_repos),
      # Derived ONCE here (never in the render — see ReviewLive.put_derived/1
      # for the in-page mutation counterpart).
      stats: Aggregates.stats(review_repos),
      primary_repo: primary,
      completion_status: Aggregates.completion_status(review_repos, review_status),
      # The single opt-in signal for the archive: a task started WITHOUT
      # `archive: true` has no per-agent archive at all, so the Review page's
      # Archive tab is disabled and `ArchiveLoad` never issues a fetch.
      archive_opt_in?: EvoDashWeb.ArchiveHelpers.archive_opt?(task.opts),
      # The terminal-outcome facts, read from the task row already fetched (no
      # extra RPC): the outcome class, the structured failure record (nil unless
      # the task failed) and whether the agent recorded a final report. The page
      # uses them to render its outcome banner and to gate the action surface.
      outcome: Outcome.classify(task.status),
      task_error: normalize_task_error(task.error),
      has_report: present_text?(agent_summary),
      # WORKSPACE presentation facts: the workspace point (opts first, then the
      # result's `vct` entry) and the workspace-context commit the run recorded
      # in the VCT root repository.
      vct_point: vct_point,
      workspace_name: WorkspaceFacts.name(task),
      vct_commit_sha: WorkspaceFacts.vct_root_commit(task.result)
    }
  end

  # The FIRST entry's repo id — a workspace member id for a workspace run,
  # `"primary"` for a legacy task (and for an empty list, the defensive
  # neutral).
  defp active_repo_id([%{repo_id: repo_id} | _rest]) when is_binary(repo_id), do: repo_id
  defp active_repo_id(_review_repos), do: "primary"

  # The failure record is whatever the store decoded: a map (atom- or
  # string-keyed) passes through untouched, anything else (including nil)
  # reads as "no failure record".
  defp normalize_task_error(error) when is_map(error), do: error
  defp normalize_task_error(_error), do: nil

  # Builds the `@review_repos` list — one entry per reviewable repo, PRIMARY
  # FIRST.
  #
  # A WORKSPACE run gets ONE entry per member of its roster, in member order:
  # an unchanged member (nil branch) and a member whose repository no longer
  # resolves (nil path) keep their card, so review shows "no changes" / the
  # missing path per repo instead of hiding it. A LEGACY task has no roster and
  # yields exactly one `"primary"` entry built from `task.opts[:path]`, the
  # result's primary `repos` entry and `task.base_sha`, so it renders identical
  # to before.
  defp build_review_repos(node, task, repo_path, primary_commit_sha, primary_branch_name) do
    case WorkspaceFacts.repo_entries(task) do
      [] ->
        [legacy_repo_ctx(task, repo_path, primary_commit_sha, primary_branch_name)]
        |> Enum.map(&build_repo_entry(node, &1))

      entries ->
        Enum.map(entries, &build_repo_entry(node, workspace_repo_ctx(&1, task)))
    end
  end

  # The single `"primary"` entry of a LEGACY task (no workspace roster): the
  # repo path from the task opts, the branch/commit from the result's primary
  # `repos` entry when present (BOTH key spellings, read through the shared
  # reader) and the top-level result facts as the fallback, and `task.base_sha`
  # as the per-repo base.
  defp legacy_repo_ctx(task, repo_path, primary_commit_sha, primary_branch_name) do
    entry = Map.get(WorkspaceFacts.result_repos(task.result), "primary")

    {branch_name, commit_sha} =
      case entry do
        %{} ->
          sha =
            case entry[:commit_sha] do
              sha when is_binary(sha) -> sha
              _ -> primary_commit_sha
            end

          {entry[:branch_name], sha}

        _absent ->
          {primary_branch_name, primary_commit_sha}
      end

    %{
      repo_id: "primary",
      member_id: nil,
      member_name: nil,
      member_role: nil,
      member_point: nil,
      repo_path: repo_path,
      branch_name: branch_name,
      commit_sha: commit_sha,
      base_sha: task.base_sha
    }
  end

  # ONE workspace member's repo ctx: the roster entry's identity metadata plus
  # its result `repos` facts. The PRIMARY member's per-repo base falls back to
  # the task-level `base_sha` (that column is the primary's, mirroring the
  # top-level `commit_sha`/`branch_name`); every other member uses the base the
  # result recorded for it.
  defp workspace_repo_ctx(entry, task) do
    base_sha =
      if entry.role == "primary" do
        entry.base_sha || task.base_sha
      else
        entry.base_sha
      end

    %{
      repo_id: entry.id,
      member_id: entry.id,
      member_name: entry.name,
      member_role: entry.role,
      member_point: entry.point,
      repo_path: entry.path,
      branch_name: entry.branch_name,
      commit_sha: entry.commit_sha,
      base_sha: base_sha
    }
  end

  # Loads the per-repo review data for one review-repo entry: branch existence,
  # review metadata, base SHA, commits, and merge targets. Mirrors the original
  # single-repo logic exactly, parameterized by the entry's repo path, branch,
  # and SHAs. `ctx.base_sha` is the per-repo fallback base (the primary's
  # `task.base_sha`, a workspace member's recorded base; may be nil — then the
  # from_shas fallback is skipped and review_data/commits degrade to nil/[]).
  defp build_repo_entry(node, ctx) do
    repo_id = ctx.repo_id
    repo_path = ctx.repo_path
    branch_name = ctx.branch_name
    commit_sha = ctx.commit_sha
    fallback_base_sha = ctx.base_sha

    repo_available = repo_available?(node, repo_path)

    # Merge-target branch selector: list local branches and resolve the
    # default merge target. Degrades gracefully to [] / nil when branches
    # cannot be listed (e.g. missing repo or unreachable remote node) —
    # plain case on the tuple returns, no try/rescue. The raw listing is kept
    # so the branch-exists answer below comes from it instead of a second call.
    {branch_listing, merge_targets, default_merge_target} =
      if repo_available do
        listing = EvoDash.NodeContext.list_branches(node, repo_path)

        targets =
          case listing do
            {:ok, names} -> Enum.filter(names, &(is_binary(&1) and String.trim(&1) != ""))
            _ -> []
          end

        default =
          case EvoDash.NodeContext.default_merge_target(node, repo_path) do
            {:ok, name} -> name
            _ -> nil
          end

        {listing, targets, default}
      else
        {nil, [], nil}
      end

    # The listing is `git for-each-ref refs/heads` SHORTNAMES, so for a plain
    # local-branch name membership is exactly the existence check that
    # `branch_exists_on_node?/3` shells out for (`git show-ref --verify`). A
    # listing that failed or is unavailable, or a non-plain ref spelling, falls
    # back to that call — so unavailable repos, unreachable remote nodes, nil
    # branch names and full `refs/...` spellings all answer as before.
    branch_exists =
      !!(branch_name && repo_available &&
           branch_exists_from_listing(branch_listing, node, repo_path, branch_name))

    # Load-time resolution seeding: a repo that HAD a branch but whose branch no
    # longer exists (a merge/reject already deleted it on a previous visit)
    # renders as already-`:handled`, so reopening a PARTIALLY resolved review is
    # coherent — the deleted-branch repos show their neutral terminal state and
    # the still-open ones keep their actions. The `branch_name == nil`
    # "no changes" case has no branch to resolve and stays `nil` (unresolved);
    # an unresolved member path keeps its entry and is refused at action time by
    # `RepoActions`' own per-repo path gate.
    resolution =
      if is_binary(branch_name) and String.trim(branch_name) != "" and not branch_exists do
        %{state: :handled}
      else
        nil
      end

    # The from-SHAs fallback is the DELETED-BRANCH snapshot reader, so it only
    # applies to a change-bearing member. TRAP: `git diff <sha> <sha>` answers
    # an all-zero but NON-NIL metadata map (0 files, 0 additions, 0 deletions),
    # and a workspace run reports an UNCHANGED member as `commit_sha ==
    # base_sha` with a nil branch — so an unchanged member must never reach
    # these branches, or it renders a `+0 −0 0 files` row beside the "No code
    # changes" body. A merged/rejected branch keeps its recorded non-blank
    # `branch_name`, so it still gets its preserved read-only snapshot.
    from_shas? =
      not branch_exists && is_binary(branch_name) && String.trim(branch_name) != "" &&
        repo_path && fallback_base_sha && commit_sha && commit_sha != fallback_base_sha

    review_data =
      cond do
        # Normal case: branch still exists
        branch_exists && repo_path ->
          case EvoDash.NodeContext.load_review_metadata(node, repo_path, branch_name) do
            {:ok, data} -> data
            _ -> nil
          end

        # Post-merge/reject case: branch gone, SHAs persisted. Primary uses
        # task.base_sha (existing behavior); the other members use their per-repo
        # base_sha (skipped when nil — no starting commit was persisted).
        from_shas? ->
          case EvoDash.NodeContext.load_review_metadata_from_shas(
                 node,
                 repo_path,
                 fallback_base_sha,
                 commit_sha
               ) do
            {:ok, data} -> data
            _ -> nil
          end

        true ->
          nil
      end

    base_sha = if review_data, do: review_data.base_sha, else: fallback_base_sha

    commits =
      cond do
        # `review_data` already resolved exactly these two SHAs (`rev-parse` of
        # the branch and `merge-base HEAD <tip>`), and
        # `list_commits_from_shas/4` runs the very same
        # `git log --format=... base..commit` — so the commit list is read from
        # the resolved SHAs instead of resolving them a second time.
        branch_exists && repo_path && review_data ->
          case EvoDash.NodeContext.list_commits_from_shas(
                 node,
                 repo_path,
                 review_data.base_sha,
                 review_data.commit_sha
               ) do
            {:ok, commits} -> commits
            # Graceful degradation (missing repo, unreachable remote
            # node): render an empty commit list instead of crashing.
            _ -> []
          end

        # Metadata load failed, so there are no resolved SHAs to reuse: keep the
        # branch-based read unchanged.
        branch_exists && repo_path ->
          case EvoDash.NodeContext.list_commits(node, repo_path, branch_name) do
            {:ok, commits} -> commits
            _ -> []
          end

        # Same deleted-branch snapshot as `review_data` above, and the same
        # change signal: `list_commits_from_shas` on a pair of equal SHAs can
        # only answer an empty log, so an unchanged member never asks.
        from_shas? ->
          case EvoDash.NodeContext.list_commits_from_shas(
                 node,
                 repo_path,
                 fallback_base_sha,
                 commit_sha
               ) do
            {:ok, commits} -> commits
            _ -> []
          end

        true ->
          []
      end

    # The final entry shape the review surface codes against: the member
    # IDENTITY metadata (nil for a legacy `"primary"` entry) plus the git facts.
    # `changed?` is `branch_name != nil` — an unchanged workspace member keeps
    # its entry with a nil branch ("no changes"), it never disappears.
    %{
      repo_id: repo_id,
      member_id: Map.get(ctx, :member_id),
      member_name: Map.get(ctx, :member_name),
      member_role: Map.get(ctx, :member_role),
      member_point: Map.get(ctx, :member_point),
      repo_path: repo_path,
      branch_name: branch_name,
      commit_sha: commit_sha,
      base_sha: base_sha,
      changed?: branch_name != nil,
      branch_exists: branch_exists,
      review_data: review_data,
      commits: commits,
      merge_targets: merge_targets,
      default_merge_target: default_merge_target,
      merge_status: nil,
      resolution: resolution
    }
  end

  # Branch existence answered from the SAME `for-each-ref refs/heads` listing
  # the merge-target selector already fetched. Only a successful listing of a
  # plain local-branch name (no `refs/` prefix) is decidable from it; every
  # other shape defers to the dedicated call so the answer never changes.
  defp branch_exists_from_listing({:ok, names}, node, repo_path, branch_name)
       when is_list(names) and is_binary(branch_name) do
    if String.starts_with?(branch_name, "refs/") do
      branch_exists_on_node?(node, repo_path, branch_name)
    else
      branch_name in names
    end
  end

  defp branch_exists_from_listing(_listing, node, repo_path, branch_name) do
    branch_exists_on_node?(node, repo_path, branch_name)
  end

  # Branch existence on the current node. For the local node this is
  # `EvoGit.Review.branch_exists?/2` (a raw boolean). For remote nodes it is
  # the RPC result, which may be `{:error, {kind, reason}}` on transport
  # failure — treated as branch-not-determinable (false) so the page degrades
  # to the existing post-merge/reject state instead of crashing.
  defp branch_exists_on_node?(node, repo_path, branch_name) do
    EvoDash.NodeContext.branch_exists?(node, repo_path, branch_name) == true
  end

  defp present_text?(value), do: is_binary(value) and String.trim(value) != ""

  # The `:commit` route of ANY repo entry: the header is the matching commit of
  # that repo (or a synthesized one) and the file list is read from that repo.
  #
  # The workspace-CONTEXT commit lives in the VCT ROOT repository, never on a
  # member branch, and an unresolved member has no path at all — so neither
  # issues a pointless git read (`commit_data: nil` renders the honest
  # "no diff" state). `workspace_context_commit` tells the page WHY that diff is
  # missing: a deliberately diff-less workspace-context commit is NOT an
  # unavailable commit, so the header must not claim it could not be loaded.
  defp commit_inspection(node, repos, repo_id, commit_sha, vct_commit_sha) do
    repo = Enum.find(repos, &(&1.repo_id == repo_id)) || Aggregates.primary(repos)

    workspace_context_commit? =
      is_binary(commit_sha) and is_binary(vct_commit_sha) and commit_sha == vct_commit_sha

    commit_header =
      (repo && Enum.find(repo.commits || [], &(&1.sha == commit_sha))) ||
        %EvoGit.Review.CommitInfo{
          sha: commit_sha,
          message: commit_message(commit_sha, vct_commit_sha)
        }

    commit_data =
      if ((not workspace_context_commit? and repo) && is_binary(repo.repo_path)) and
           is_binary(commit_sha) do
        case EvoDash.NodeContext.load_commit_files(node, repo.repo_path, commit_sha) do
          {:ok, data} -> data
          _ -> nil
        end
      end

    %{
      inspect_commit_sha: commit_sha,
      repo_path: if(workspace_context_commit?, do: nil, else: repo && repo.repo_path),
      commit_header: commit_header,
      commit_data: commit_data,
      workspace_context_commit: workspace_context_commit?
    }
  end

  defp commit_message(commit_sha, vct_commit_sha)
       when is_binary(commit_sha) and commit_sha == vct_commit_sha,
       do: gettext("Workspace context commit")

  defp commit_message(_commit_sha, _vct_commit_sha), do: gettext("Commit details")
end
