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
`Runtime.Helpers.build_root_agent_spec/7` ALWAYS emits a boolean `spec.opts[:persistent_state]`: absent/`nil`/`true` → `true`, an explicit `false` → `false`, and the key is always PRESENT (asserted with `Keyword.fetch/2 == {:ok, _}`).
`SelfReflective.build_spec/2` forwards the key VERBATIM instead: an absent key stays OMITTED (`refute Keyword.has_key?/2`), `nil` stays present-as-`nil`, `true` stays `true`, and only an explicit `false` opts out.
Both are asserted through the dispatch-effective `Keyword.get(spec.opts, :persistent_state, true) != false`.

### Pause-Resume Facts (`root_agent_helpers_test.exs`)

`root_agent_helpers_test.exs` pins that `Runtime.Helpers.build_root_agent_spec/7` forwards the five durable ROOT-run facts — `:pause_commit`, `:resume_agent_id`, `:resume_current_commit`, `:resume_branch`, `:resume_anchor_ref` — for the default (simple-evolve) root AND the custom root (`agent: <id>` → `EvoGit.Agents.Custom`).
Forwarding is PRESENCE-based: a fact resolved to `nil` is still PRESENT (`Keyword.fetch/2` answers `{:ok, nil}`), while a spec built WITHOUT the keys has NONE of them (`Keyword.has_key?/2` false for every `RuntimeOpts.resume_fact_keys/0` entry), so a normal run's `spec.opts` stay byte-identical.

## Foreign-Repo Test Coverage (`helpers_test.exs`)

All writable-foreign-repo coverage in this node lives in `helpers_test.exs` (`async: true`).
`evolution_test.exs` never passes `:foreign_repos` (covers only `mode_atom/1`, custom-mode agent requirement, simple-mode error path, invalid starting commit); `genesis_test.exs` only touches the empty `foreign_repos: []` default (line 100).
Helper `make_git_repo!/1` (lines 31–48) makes a fresh git repo with one commit at HEAD; `setup_primary_with_changes!/1` (lines 53–68) makes a primary whose HEAD is reset one commit back.

- `describe "load_foreign_repos/2"` (lines 695–929, 10 tests): task-opt-only (696) / TOML-only (705) / merge-no-conflict (728) / task-opt precedence (755) / string-keyed-map normalization (780) / missing-path raise (805) / non-git-dir raise (827) / UNC-root raise (852) / unresolvable-base_sha raise (868) / writable+base_sha struct round-trip (895) + TOML parse (912).
- `describe "resolve_foreign_repo_starting_commit/2"` (lines 934–965, 3 tests): base_sha set → base_sha (935); base_sha nil → foreign HEAD (944); non-resolving base_sha → `{:error, {:invalid_starting_commit, ref, root, output}}` (953).
- `describe "merge_and_report/3"` (lines 331–413, 3 tests): nil commit_sha → `no_changes: true` + nil branch (332); commit_sha == base → `no_changes: true` (352); commit_sha != base → `genesis/agent_*` branch (374).
- `describe "merge_and_report/4"` (lines 418–647, 6 tests): ONE shared branch across primary + ONE writable foreign repo, `repos` map asserted exactly (419); foreign branch create does not move the foreign main working-copy HEAD (459); read-only foreign repo → no entry/no branch (526); primary-no-changes-but-foreign-commit → foreign branch + primary `branch_name: nil` (554); 3-arity reports primary only (594); `repos` survives `Store.Codec` round-trip with string keys (613).
- `describe "merge_foreign_repos/2"` (lines 970–1040, 6 tests): struct/atom-map/string-map/mixed shapes, dedupe by id with task-opt precedence, unparseable-entry drop.

### Known coverage gaps (writable foreign repos)

- `resolve_foreign_repo_starting_commit/2` base_sha-precedence test (935) sets `base_sha` to the repo's OWN HEAD, so it cannot distinguish base_sha from HEAD — no test with a base_sha ≠ HEAD (older/off-tip commit) proving precedence.
- `load_foreign_repos/2` "validates and returns structs" (895) also uses `Git.rev_parse(root)` (= HEAD) as base_sha — no valid-but-off-tip base_sha fixture, and no test that a FULL 40-hex nonexistent base_sha passes load validation while failing the later `^{commit}` peel at resolve time (that asymmetry is only noted in a comment at lines 873–875).
- `merge_and_report/4` is exercised with at most ONE writable foreign repo — no multi-foreign-repo (2+) case despite the plural `repos` contract.
- No test of a writable foreign repo present in `foreign_repos` but ABSENT from `foreign_repo_commits` (should yield no `repos` entry), nor of a tracked commit for an id NOT in the `foreign_repos` list (should be ignored).
- No test of branch-creation-failure tolerance (`create_foreign_branch` / primary `Git.create_branch` error → entry kept with `branch_name: nil`, helpers.ex:162–181).
- No test of the rev_parse-error outer arm of `merge_and_report/4` (`helpers.ex:87–96`).
- No test of a writable-foreign-repo RUNTIME path (simple/custom evolve advancing a foreign repo's commit and rolling it into `repos`) — the roll-up is covered only in sibling nodes (`agent_scheduler/lifecycle_test.exs`), not end-to-end here.

## Workspace Runtime Coverage (`workspace_test.exs`, `workspace_e2e_test.exs`)
`workspace_test.exs` (`async: false`) never runs an LLM: workspace TASK SELECTION is proved through the
`:workspace_run_fun` app-env seam, which `EvoGit.Runtime.Workspace.run/2` consults before the scheduler.
It pins `build_spec/2` (`phylo_node == nil`, `EvoGit.Agents.Manager` root, context node `repo` = the
workspace's physical directory, `:workspace`/`:workspace_point`/`:vct_point` in the spec opts, and that
`:repo_path`/the raw workspace opt never leak into them), `WorkspaceWorktrees.worker_name/2`/`paths/3`
and `ensure_all/5` (one ordinary worktree per required member at
`<member>/.genesis/workers/<worker_T<n>_A<m>>` on ONE shared branch name based on that member's HEAD,
rollback on failure, `{:error, {:agent_state_missing, agent_id}}` without a row), the VIEW directory
(`Workspace.View.path/3` under `<data_dir>/workspace_views/<task_id>/<agent_local_id>`, one DIRECTORY
SYMLINK per member named by member `id`, the workspace's own `CONTEXT.md`, never a git repository), the
report (`Workspace.complete/3` → `repos` with one entry per member id incl. an unchanged member, the
PRIMARY's `commit_sha`/`branch_name` on top level, the `vct` key), `ContextCommit.commit/3` (12-char
short sha, `nil` for an unchanged or non-git root, nothing when the workspace is outside the VCT root),
`run/1,2` (seam routing, `{:error, :workspace_missing}` without facts) and `RuntimeOpts.admit_task_path/1`
on a workspace point (`:path` = the physical directory, `:workspace`/`:workspace_point`/`:vct_point`,
`persistent_state: false`, `{:error, :vct_link_unresolvable}` for an unknown or empty-member workspace).
Member worktrees never write the members' REAL working trees: a member repo shows at most a `?? .genesis/`
entry afterwards.
`workspace_e2e_test.exs` runs the same runtime for REAL (real git repos, real worktrees, a scripted engine
seam, no network and no LLM): ONE worktree per member under each member repo, the SAME branch name in
every member repo, a commit in each CHANGED member repo, and the expected `repos` map (one entry per
member id, the primary mirroring top-level `commit_sha`/`branch_name`).
It also pins the member-scoped prepare (`Worktrees.assign_and_prepare_worktree/4` takes the member spec) and the teardown rule: a FINISHED run keeps its member worktrees and their shared branch (`Session.Setup` registers them through `WorktreeManager.register_worktrees` with `keep_on_exit: true`, so a normal exit only drops the registration) while an ABNORMAL exit still salvages and reclaims them.
