# runtime — Test Tree

## Intent

ExUnit suites for `EvoGit.Runtime.*` (Genesis, Evolution, SelfReflective, Assistant, Workspace, Helpers, PullRequest,
RootAgentHelpers/`Runtime.Helpers`, WorktreeInitScript).
Each file mirrors its source module path under `apps/evo_git/lib/evo_git/runtime/`.
Full per-file inventory lives one level up in `../CONTEXT.md` — do not duplicate it here.

## Async-Safety Map (audited)

Every `async: false` module carries an in-file `@moduledoc` naming the exact BEAM-global that
forces serialization — keep it accurate when the forcing state changes. Do NOT flip these to
`async: true`:

- **`evolution_test.exs`** — the live scheduler's `model_profiles`
  (`AgentScheduler.update_config/1`) and the global `Logger` level. Its config dir is isolated PER
  PROCESS via `EvoGit.TestSupport.ConfigDir.isolate!/1` (no `XDG_CONFIG_HOME` mutation).
- **`self_reflective_test.exs`** — the `:self_reflective_source_root` / `:self_reflective_source_dir`
  app env and the `GENESIS_SOURCE_ROOT` OS env var (read by production
  `EvoGit.Runtime.SelfReflective.source_root/0` / `EvoGit.SelfReflectiveSource.reference_path/0`),
  plus the live scheduler's `model_profiles`.
- **`workspace_test.exs`** — the `:workspace_run_fun` app env (2-arity), read at call time by
  `EvoGit.Runtime.Workspace.run/2` so task selection routes to the seam instead of the scheduler
  (no LLM); installed/removed per test. Everything else is temp git roots and per-test unique agent ids.
- **`workspace_e2e_test.exs`** — the scripted engine seam `:agent_exchange_llm_call` plus the live
  app-global scheduler's `model_profiles`/`llm_model` and the app-global `EvoGit.VCT`; each case uses
  per-test temp member repos, a per-test unique workspace slug and a per-test unique agent id.
- **`assistant_test.exs`** — the `:agent_exchange_llm_call` engine seam, the app-global
  `EvoGit.AgentScheduler` (`model_profiles`/`llm_model` set for a resolvable selection and restored in
  `on_exit`), the shared `:evogit_sched_meta`/`:evogit_agent_summary` ETS rows and the app-global
  `"tasks"` finalization broadcast its close case asserts on.
- **`workspace_child_merge_report_test.exs`** — one row in the app-global `:evogit_sched_meta` /
  `:evogit_agent_summary` ETS tables (per-test unique agent id, deleted in `on_exit`) so
  `EvoGit.Agent.Completion.complete/4` derives the real task-scoped branch name; all git work runs in
  per-test `System.tmp_dir!` member repositories.

Genuinely `async: true` (verified to mutate no BEAM-global state):

- **`pull_request_test.exs`** — only `generate_title/2`'s nil-model path and pure `format_body/2`;
  its config dir is isolated PER PROCESS via `EvoGit.TestSupport.ConfigDir.isolate!/1` (no
  `XDG_CONFIG_HOME` mutation, no app-env write).
- **`root_agent_helpers_test.exs`** — `EvoGit.CustomAgents`/`Runtime.Helpers` reads only; the config
  dir is isolated PER PROCESS via `EvoGit.TestSupport.ConfigDir.isolate!/1`.
- **`genesis_test.exs`** — pure `Helpers.new_codebase?/1` + `AgentSpec.new/5` + the UNC
  `Genesis.run/2` pre-I/O `ArgumentError` guard.
- **`helpers_test.exs`** — pure helpers + real git ops on unique temp repos.
  Every scratch repo is an absolute `System.tmp_dir!()` path named `<prefix>_<os-pid>_<positive monotonic integer>` and removed in `on_exit` with a tolerant `File.rm_rf/1`, so concurrent `mix test` BEAMs never share a path and teardown cannot raise `:eexist` (a plain `System.unique_integer/0` suffix is unique only WITHIN one BEAM, so it can collide across the concurrently running suites of a shared host).
  It does NOT subscribe
  to any PubSub topic; its `notify_finalizing/1` tests only BROADCAST on the shared `"tasks"`
  topic (no assertion on it). Emitting there is safe because ExUnit runs sync modules in isolation
  after all async modules finish (confirmed by the additive "X s async, Y s sync" timing), so no
  sync subscriber (e.g. `task_registry/persistence_test.exs`'s wildcard `refute_receive`) can be
  polluted by them.
- **`worktree_init_script_test.exs`** — pure data/script-string assertions.

<!-- genesis:local -->

## Notes for Agents

- **No test-side seam for the agent LLM path** (see `../../CONTEXT.md` → "No fake-LLM harness"): the custom-evolve and self-reflective `run/2` tests deliberately empty `model_profiles` to exercise scheduler errors rather than successful agent execution.
  Their intended accepted outcomes are an error tuple or a scheduler exit, but `quiet_error_result/1` also returns a truthy `{:unexpected_result, other}` for unexpected results, so `assert quiet_error_result(result)` does not actually reject any result shape. The
  `without_model_profiles/1` + `guarded_run/1` + `quiet_error_result/1` helpers are duplicated in
  `evolution_test.exs` and `self_reflective_test.exs`; a shared `test/support/` module is the
  natural home if they grow, but that directory is owned elsewhere.
- Full-suite parallel-run flakiness is documented one level up in `../../CONTEXT.md` →
  "Known Issues & Test Env Notes". The runtime directory itself is stable across seeds.

## Self-Reflective Runtime Coverage
`self_reflective_test.exs` pins the repo-less spec (`opts[:repo_less] == true`, nil phylogenetic node, `Agents.SelfReflective` module), positional objective precedence, task/model option forwarding, and stripping `:objective`/`:source_root`/`:node_path` from forwarded opts.
It checks the root context path `"./"`, real-source-directory loading, nonexistent explicit source fallback, and app-env → `GENESIS_SOURCE_ROOT` → cwd precedence while forcing the managed source directory to a nonexistent path.
The only `run/2` case clears live scheduler model profiles and calls the runtime without a repository path; it does not execute a successful agent or assert a successful result's nil commit/branch/tag fields.
This directory contains no tests for self-reflective tool-schema exposure, tool write restrictions, command approval, direct Elixir evaluation, MFA allowlisting, or sudo-style confirmation; those contracts cannot be inferred from this runtime suite.
The source-root tests do not exercise selection of a valid managed clone, a non-root `:node_path`, or model-lock propagation in a self-reflective spec.
The `guarded_run/2` helper catches every exit rather than specifically matching scheduler `:noproc`, and both runtime files' `quiet_error_result/1` fallback makes unexpected return values pass their truthiness assertion.

### `:persistent_state` Threading
Pinned by `root_agent_helpers_test.exs` (the root path) and `self_reflective_test.exs` (the repo-less path).
`Runtime.Helpers.build_root_agent_spec/6` ALWAYS emits a boolean `spec.opts[:persistent_state]`: absent/`nil`/`true` → `true`, an explicit `false` → `false`, and the key is always PRESENT (asserted with `Keyword.fetch/2 == {:ok, _}`).
`SelfReflective.build_spec/2` forwards the key VERBATIM instead: an absent key stays OMITTED (`refute Keyword.has_key?/2`), `nil` stays present-as-`nil`, `true` stays `true`, and only an explicit `false` opts out.
Both are asserted through the dispatch-effective `Keyword.get(spec.opts, :persistent_state, true) != false`.

### Pause-Resume Facts (`root_agent_helpers_test.exs`)

`root_agent_helpers_test.exs` pins that `Runtime.Helpers.build_root_agent_spec/6` forwards the five durable ROOT-run facts — `:pause_commit`, `:resume_agent_id`, `:resume_current_commit`, `:resume_branch`, `:resume_anchor_ref` — for the default (simple-evolve) root AND the custom root (`agent: <id>` → `EvoGit.Agents.Custom`).
Forwarding is PRESENCE-based: a fact resolved to `nil` is still PRESENT (`Keyword.fetch/2` answers `{:ok, nil}`), while a spec built WITHOUT the keys has NONE of them (`Keyword.has_key?/2` false for every `RuntimeOpts.resume_fact_keys/0` entry), so a normal run's `spec.opts` stay byte-identical.

## `merge_and_report` Coverage (`helpers_test.exs`)
`helpers_test.exs` (`async: true`) is the home of the ONE report builder, `Runtime.Helpers.merge_and_report/3`.
`describe "merge_and_report/3"` (5 tests) pins: a nil `commit_sha` answers `no_changes: true` with a nil `branch_name`; a `commit_sha` equal to the base answers `no_changes: true`; a differing commit yields a `genesis/agent_*` branch name; the report's `repos` map carries exactly the `"primary"` entry; and that `repos` survives the `Store.Codec` round-trip with string keys.
A sibling `describe` pins the repo-less (nil repo path) report shape and that it performs no git call.
Helpers `make_git_repo!/1` and `setup_primary_with_changes!/1` build the fresh repo and the one-commit-back primary the merge cases run on.
`evolution_test.exs` and `genesis_test.exs` never build a multi-repo run: evolution covers `mode_atom/1`, the custom-mode agent requirement, the simple-mode error path, an invalid starting commit, the UNC repo-path guard, genesis custom-mode rejection and the `deliver_agent_result/4` task-pause pass-through; genesis covers `new_codebase?/1` detection, the pre-I/O UNC `ArgumentError` guard and `model_id` threading through `AgentSpec.new/5`.
## Workspace Runtime Coverage (`workspace_test.exs`, `workspace_e2e_test.exs`)
`workspace_test.exs` (`async: false`) never runs an LLM: workspace TASK SELECTION is proved through the
`:workspace_run_fun` app-env seam, which `EvoGit.Runtime.Workspace.run/2` consults before the scheduler.
It pins `build_spec/2` (`phylo_node == nil`, `EvoGit.Agents.Manager` root, context node `repo` = the
workspace's physical directory, `:workspace`/`:workspace_point`/`:vct_point` in the spec opts, and that
`:repo_path`/the raw workspace opt never leak into them), `WorkspaceWorktrees.worker_name/2`/`paths/3`
and `ensure_all/5` (one ordinary worktree per required member at
`<member>/.genesis/workers/<worker_T<n>_A<m>>` on ONE shared branch name based on the spec's
`:workspace_bases` seed when that commit RESOLVES in the member repo, else that member's HEAD
(`WorkspaceWorktrees.member_base/3`, an unresolvable seed warns and falls back), rollback on failure,
`{:error, {:agent_state_missing, agent_id}}` without a row), the seeded-base capture
(`member_bases/2` and the seed re-attached to the spec opts — this runtime provisions NO worktree and
reclaims no agent directory; the session owns that lifecycle), the
report (`Workspace.complete/3` → `repos` with one entry per member id incl. an unchanged member, the
PRIMARY's `commit_sha`/`branch_name` on top level, the `vct` key read from the root `%Result{}`), a
direct `Helpers.workspace_report/4` unit describe (a 40-hex `workspace_commit` + `workspace_branch`
answer the same sha abbreviated to its first 12 characters and the branch; an absent field answers
`nil` while `:point` is still the workspace point; the `vct` key set is exactly
`[:branch_name, :commit_sha, :point]`; only `""`/`nil` normalize to `nil` — a non-empty binary,
whitespace included, is reported as-is),
`run/1,2` (seam routing, `{:error, :workspace_missing}` without facts) and `RuntimeOpts.admit_task_path/1`
on a workspace point (`:path` = the physical directory, `:workspace`/`:workspace_point`/`:vct_point`,
`persistent_state: false`, `{:error, :vct_link_unresolvable}` for an unknown or empty-member workspace).
Member worktrees never write the members' REAL working trees: a member repo shows at most a `?? .genesis/`
entry afterwards.
`workspace_e2e_test.exs` runs the same runtime for REAL (real git repos, real worktrees, a scripted engine
seam, no network and no LLM): ONE worktree per member under each member repo, the SAME branch name in
every member repo, a commit in each CHANGED member repo, and the expected `repos` map (one entry per
member id, the primary mirroring top-level `commit_sha`/`branch_name`).
The agent's cwd — observed INSIDE the scripted seam — is
`<vct_root>/.genesis/workers/worker_T<n>_A<m>/workspaces/<slug>` in a REAL worktree of the VCT root
repository (`EvoGit.AgentScheduler.WorkspaceWorktree`), holding one id-named DIRECTORY SYMLINK per
member worktree plus the workspace's own `CONTEXT.md` as a regular file; after the run (and after the
interactive `close_session/1`) that VCT worktree is gone while its branch survives in the VCT root, and
the report's `vct` entry is `%{point: <point>, commit_sha: nil | <12-byte binary>, branch_name: nil | binary}`
sourced from the root `%Result{}`'s `workspace_commit`/`workspace_branch`.
A live-worktree fact must be captured inside the seam: `EvoGit.Agent.Session.terminate/3` destroys the
VCT worktree before `Runtime.Workspace.run/2` returns, so `Git.current_branch/1` on that path cannot be
read afterwards.
It also pins the member-scoped prepare (`Worktrees.assign_and_prepare_worktree/4` takes the member spec) and the teardown rule: a FINISHED run keeps its member worktrees and their shared branch (`Session.Setup` registers them through `WorktreeManager.register_worktrees` with `keep_on_exit: true`, so a normal exit only drops the registration) while an ABNORMAL exit still salvages and reclaims them.
`workspace_child_merge_report_test.exs` (`async: false`) pins the CHILD-MERGE REPORT PATH end to end with real git: a child commit in member A → `WorkspaceMerge.merge_children/3` + `record_member_commits/1` into the parent's member-A worktree → `WorkspaceDispatch.commit_pending_members/0` → `Completion.complete/4` → `Runtime.Workspace.complete/3` yields `repos["a"]` naming THAT merged commit (branch `evogit-agent-T1-A1`, base `base_sha`, reachable in member A) while member B stays `commit_sha == base_sha` / `branch_name nil`; a second case gives the parent its own member-A commit so the merge is a true merge commit and the report names that HEAD with the child's commit as an ancestor.
`TaskCommitGraph.member_entry/2` is asserted on the same report (`changed?: true` for A, `false` for B) — a test-pinned projection with no production, RPC or dashboard caller.
