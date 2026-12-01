# Test Directory — ReviewLive suites

## Intent

Contracts for the Review page suites: `../review_live_test.exs`, `../review_navigation_test.exs`, `../review_virtual_node_test.exs` (the workspace-run file; its name predates the workspace model) and the shared fixture module `../review_test_helper.exs`.
No test file lives in this directory — the suites sit at the parent node, which routes here, so the files themselves are edited there.
`../review_outcome_test.exs` holds the sibling pure `ReviewLive.Outcome` classification matrix (page + workspace-run variants) at the parent node.
App-wide wait, capture-log and mount-funnel rules: `apps/evo_dash/test/CONTEXT.md`; live-page cadences: `../CONTEXT.md`.

## Case modules and async ownership

`review_live_test.exs` owns the file-local `EvoDashWeb.ReviewLiveTest.CaseHelpers` module and TEN case modules: seven async (`ReviewLiveArchiveTest`, `ReviewLiveMergeCheckTest`, `ReviewLiveLoadTest`, `ReviewLiveMultiRepoTest`, `ReviewLiveChromeTest`, `ReviewLiveRemoteAutoResolveTest`, `ReviewLiveOutcomeTest`) and three sync (`ReviewLiveMergeTest`, `ReviewLiveAutoResolveTest`, `ReviewLiveSyncTest`).
`review_navigation_test.exs` adds one async case module (`ReviewNavigationTest`), and `review_virtual_node_test.exs` adds two (`ReviewLiveWorkspaceRunTest` async; `ReviewLiveWorkspaceActionsTest` sync because its clicks publish on `"tasks"`).
Every one of those files `Code.require_file/2`s `review_test_helper.exs` before defining any case module, which loads the helper once and waits for a concurrent require, so each file runs independently.
Placement follows two PROCESS-GLOBAL hazards, symmetric on both sides (writer and reader must not overlap): app env (`Application.put_env/3` seams) plus the `EvoDash.ActiveTasks` hub plus `PATH`, and the `"tasks"` topic — `EvoGit.TaskRegistry` broadcasts on every mutation, arming every mounted page's reload debounce, so a module that CLICKS a task-mutating review action is a publisher and stays sync.
Fixture SEEDS go through `EvoGit.Store.put_task` and cleanup through `delete_seeded_task!/1` (a direct Store delete, no broadcast) for that reason.
Only the local success and Resume actions in the two auto-resolve modules require synchronous execution: their real local `TaskRegistry` mutations publish on `"tasks"`.

## Every review action is OFF-PROCESS

`ReviewLive.spawn_action/4` starts an `EvoDash.TaskSupervisor` child behind `EvoDash.SafeCall.run/1` that always reports `{:review_action_result, task_id, node, action, action_ref, result}`, applied by `apply_action_result/4` after the marker (`@review_action` = nil | `%{kind:, repo_id:, seq:}`) clears — so `render_click`/`render_submit` prove DISPATCH only (await-the-settle rule: `apps/evo_dash/test/CONTEXT.md` → "Async review actions").
Any assertion on action-derived state (`local_repo_resolutions` / a repo's `resolution`, `review_status`, the completion banner, the hub snapshot, an action flash) or on an injected runner-seam message calls `CaseHelpers.await_review_action_settled/1` (polls `review_action == nil`, returns a fresh render; a stopped view settles with `""`, hence its `:noproc` tolerance).
`settle_debounced_task_reload/1,2` is still required before the NEXT mutation click and before durable reads: it syncs on `TaskRegistry.list_tasks/0`, drains the debounce via `assigns/1`, waits `:tasks_reload_pending → false`, then flushes a landing async review load.
Transient post-action state (`branch_exists == false`) is read BEFORE settling, durable state (`:resolution`, banner, `review_status`, hub snapshot, card DOM) AFTER.
A banner assertion after the multi-repo aggregate settle waits for the persisted status, then `settle_debounced_task_reload/1` + a FRESH `render(view)`; the suite does NOT depend on a wide `:node_aware_reload_debounce_ms` window.

## Per-repo card contract

One card per repo (`RepoCards.repo_cards/1`); the primary-scoped Continue-task and "…" overflow menu live in `Actions.task_actions/1`.
Merge/reject are per-repo and never navigate — `render_submit` on `#merge-form-<repo_id>` (hidden `name="repo_id"` + its own `<select name="target_branch">`) or `render_click(view, "reject", %{"repo_id" => id})`; the runner seam runs ONCE per call.
Ids: `#review-repo-cards`, `#review-completion-banner` / `#review-completion-back` (only when completion != nil), `#repo-card-<repo_id>`, `#repo-resolution-<repo_id>` (ALWAYS present, empty when unresolved), `#merge-form-<repo_id>`, plus the unchanged `#diff-repo-switch-form` / `#commits-repo-switch-form` (each `<select phx-change="switch_repo">` must live inside its OWN form).
Resolution states: `nil` (actions rendered iff `branch_exists`), TERMINAL `:merged`(`target`) / `:rejected` / `:handled` (load-time seed: non-blank `branch_name` ∧ NOT `branch_exists`), and non-terminal `:error` / `:conflict`(`detail`) keeping the page.
Merge targets travel in `:review_merge_runner` / `:review_reject_runner`; the async merge check in `:merge_check_runner` (results injected as a 6-tuple `:merge_check_result`).
Archive seams: `:review_archive_runner` (3-arity `(node, task_id, opts) -> %{entries: [map()], total: non_neg_integer()}`) and `:review_archive_agent_runner` (3-arity `(node, task_id, agent_id) -> map() | nil`), resolved INSIDE the spawned child at CALL time.
Result messages: `{:review_archive_loaded, task_id, node, seq, offset, result}` (`offset == 0` REPLACES, a larger offset APPENDS deduped by `agent_id`) and `{:review_archive_agent_loaded, task_id, node, agent_id, seq, result}`; both stale-dropped on a task/node mismatch or older `seq`.
`NodeContext.get_task_lite/2` is the page load (LITE, no archive key); `ArchiveLoad.sync_context/1` is unit-tested on a hand-built `%Phoenix.LiveView.Socket{}` (`archive_socket/1` carries `__changed__: nil` because `force_assign/3` reads it).

## Workspace-run Review contract

`LoadData.load/3` returns ONE entry per roster member in ROSTER order with the primary projected flat, `WorkspaceFacts.repo_entries/1` feeds `ReviewLive.LoadData.build_review_repos/6` to build `@review_repos`, an unchanged member keeps its card entry with a nil branch, and an unresolved member keeps its entry.
The header carries the workspace point + context commit with each member's own Commits history, the `:commit` route of the workspace-context commit renders as a no-diff page, and a legacy repo-scoped task still yields exactly ONE `"primary"` entry.
Per-member merge/reject settles on ONE card and leaves siblings untouched, while PR / Extract-Skills / auto-resolve stay PRIMARY-scoped and a workspace run is never resumable.
`ReviewLiveAutoResolveTest` uses synthetic persisted multi-repo rows with distinguishable paths and SHAs for primary-scoped Resume and runtime-only local-resolution carry, pins that auto-resolve reaches the primary member with no retired `:foreign_repos` key, and stops the real submitted task before Git/LLM dispatch with a regular file at its configured primary repo path.
`ReviewNavigationTest` uses real task rows and Git commits to pin stable task/primary-project metadata across Review, member commit detail and Back, exercises exact node-switch URLs, pending/unavailable scope and stale local results through the mounted page, and covers the workspace-context commit's honest no-member-diff view; its two commit-linked tests build minimal independent Git repos per test with stored base/head SHAs and no live task branch, so the merge-check seam is unnecessary.

<!-- genesis:local -->

## Helper inventory

`CaseHelpers` holds the action-specific helpers; `Helpers` (in `review_test_helper.exs`) holds the cross-file fixtures and mount funnel — verify before naming anything new (`target_branch_selection/1` never existed; it is `target_branch_select/1` + `selected_option_value/1`).
`await_review_action_settled/1`, `settle_debounced_task_reload/1,2`, `flush_review_load/2` (`EvoDashWeb.TestHelpers.flush_loading/4` after `await_mount_async_loads/1`), `await_mount_async_loads/1`, `mount_async_task_pids/1`, `wait_hub_warm/1`, `assert_hub_excludes_task/1`, `wait_until/2`, `repo_resolution/2`, `mount_with_repos/3` (injects `{:review_data_loaded, …}` at the CURRENT `load_generation`), `repo_card_html/2`, `overflow_menu/1`, `repo_select_state/1`, `repo_target_selection/2`, `completion_back_href/1`, `target_branch_select/1`, `selected_option_value/1`, `merge_submit_state/2`, `reject_button_state/2`, `task_action_state/2`, `control_state/2`, `install_blocking_merge_runner/2`, `install_blocking_reject_runner/1`, `install_failing_gh_cli/0`, `install_blocking_failing_gh_cli/0` (a `gh` stub touching a `started` marker then blocking until `release.()` — the in-flight window for `create_pr`).
Blocking runners signal `{tag, runner_pid, repo_path}` and block on `receive :release` (deterministic in-flight, no sleeps); tests are FOLDED into multi-scenario blocks (one mount drives a whole state machine).

## Workspace fixture

`review_test_helper.exs`'s `seed_workspace_task!/3` takes the members and a STRING-keyed result `repos` map: the `:workspace` opt carries the ORDERED roster built with `workspace_member/4` (first member = primary, ids deliberately non-alphabetical), each member's entry carries its commit/branch/base (`nil` branch = no changes), the primary's entry is mirrored into the top-level `commit_sha`/`branch_name`, and `vct: %{"point", "commit_sha"}` carries the workspace-context commit.
A member with no `repos` entry keeps its card entry.
`review_live_test.exs`'s `create_multi_repo_review_task!/2` wraps it for a primary copy plus a second real writable repo.
`review_virtual_node_test.exs`'s `EvoDashWeb.ReviewLiveWorkspaceTest.Fixtures` module (defined ABOVE both case modules, because an `async: true` case could otherwise run while it compiles) builds the canonical four-member roster: a primary with a `task-branch` change, a second real repo with a commit of its own, a member whose result entry carries a nil branch, and an unresolved member with no `repos` entry at all.

## Test setup

The production Store/TaskRegistry pair is asserted per test with `EvoDash.Test.IsolatedTaskStore.assert_production!/0`; `ConnCase` clears the local `{nil, node()}` `ActiveTasks` context before and after each test (the three sync review suites may clear the whole table).
Git-backed case modules and `ReviewLiveMergeCheckTest` install the same `Helpers.canonical_merge_check_runner/4` app-env value; do not temporarily replace or delete it while other review cases can mount.
`ReviewLiveMergeCheckTest` installs it per test, mounts an orphaned persisted task and supplies the current-generation mergeable repo data over empty directories; real supervised workers announce each check to their owning test and return its reference-matched verdict (or stop waiting when the owner exits).
Only those per-test fixture paths are registered in the helper's `:persistent_term` map; all other paths resolve immediately to `:clean`.
`ReviewLiveRemoteAutoResolveTest` shares one mounted unreachable-node fixture for both the real load error and the real auto-resolve refusal after injecting the review/check data.
The two nav-away cases (`ignore`, `auto_resolve`) synchronize with `render_click` → `assert_redirect`, then a synchronous `EvoGit.TaskRegistry.get_task/1` proving the queued cast landed, so the hub `== :empty` assertion is non-vacuous.

## Git fixtures

Build real repos only for behavior that needs Git objects, refs or mutations; the mounted navigation tests need two stored commits per repo but no task branch or merge-target discovery.
Templates are PER module: `setup_all` pre-builds ONE repo per required `{primary, secondary}` shape via `build_templates!/1` → `build_repo_with_task_branch!/3`, and each test stores the template map with `Process.put(:review_templates, templates)` for `review_template!/2`.
Each per-test copy from `copy_review_template!/3` is a recursive byte copy, never a hard link or `git clone --shared`, so real branch mutations cannot affect the template or a sibling test.
`review_tmp_path/1` generates a cross-VM-unique path; whoever builds or copies a Git fixture registers its one cleanup before writes, including partial builds.
`build_repo_with_task_branch!/3` uses `git init --template= -b <primary>` and local identity, signing and hook settings so the fixture does not depend on the host's default branch, signing key or Git hooks.
`review_template!/2` raises for shapes not pre-built by the module using it.

## Constraints

No suite lives in this directory and none is added without a sibling test file at the parent node; this directory exists only to own these contracts.
A new review case module goes into the existing file that matches its hazard class (async synthetic/unit case vs a sync task-mutating click case), never into a new file without a stated forcing global.

## Routing Table

No child directories.
