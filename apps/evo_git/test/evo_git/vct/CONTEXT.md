# VCT Test Tree

## Intent

Pure and stack-backed suites for the Virtual Context Tree: the link value object, the canonical point math, the pure table rules, the materialized tree under `<data_dir>/vct`, the VCT root repository and its `.gitignore`, workspace membership administration, slug repair, boot backfill and point resolution.

Every suite is `async: true` because each case drives its OWN isolated stack (`EvoGit.VCTTest.Helpers.start_stack/2`: a uniquely-named `EvoGit.Store` on a per-test SQLite copy, a `:store`-bound `EvoGit.VCT` and its own `Phoenix.PubSub`), reached through the test-process `:evogit_vct_server` seam, so the app-global singletons and the host's real `<data_dir>/vct` are never touched.

Materialized-tree assertions are POSIX-host assertions: they use `File.read_link!/1` (never `File.exists?/1`, which follows the target), and `EvoGit.VCT.Materialize` degrades to metadata-only where `File.ln_s/2` fails.

## Routing Table

- `./link_test.exs` → `EvoGit.VCT.Link` value object: `new/3`, `member/1`, `normalize_members/1`, `workspace?/1`, `from_map/1`, `to_map/1`.
- `./path_test.exs` → canonical VCT URL math plus `EvoGit.VCT.Path.physical_path/2`.
- `./table_workspace_test.exs` → the pure `EvoGit.VCT.Table` list rules for workspaces (`workspace_point?/1`, `workspace_links/1`, `member_link/2`, `upsert_workspace/6`, `workspaces_containing/3`).
- `./workspace_api_test.exs` → the workspace ADMINISTRATION surface over a live stack (`create_workspace`, rename, description, add/remove/reorder members, delete, `workspace_for_path`).
- `./backfill_test.exs` → `EvoGit.VCT.Backfill` (`plan/1` / `apply/1` / `apply_safe/1` on hand-built `%EvoGit.VCT.Link{}` structs, plus one stack case where `EvoGit.VCT.init/1` itself backfills a table that already holds project links); the ONE identity rule (a point and an OS path that disagree derive both slug AND name from the basename), the `-2`/`-3` slug dedupe, the carried `last_opened_at` and the path-coverage idempotence are pinned, and two manual passes over the real stored rows report `false` and change nothing.
- `./links_persist_test.exs` → the two link-table DATA-LOSS rules through the real `EvoGit.VCT.init/1`: an undecodable persisted row survives a boot that merges a system link and backfills a project (and every later mutation), and a FAILED link read leaves the state unknown — no merge, no backfill, no persist, the derived tree untouched by boot and by an explicit `reconcile/0`, and every mutation answering `{:error, :store_unavailable}` (a store name that was never started is the seam).
- `./materialize_test.exs` → the derived tree: a project link is a symlink to its OS path, a workspace is a REAL directory of member symlinks named by each member's STABLE `id` (unchanged by a display-name rename or a re-point), `reconcile/0` repairs deleted and PRUNES stale member symlinks while keeping hand-written real files and the workspace's own `CONTEXT.md`, and nothing but a symlink this module owns is deleted.
- `./root_test.exs` → `EvoGit.VCT.Root`: `<data_dir>/vct` is a git repository whose `.gitignore` lists every required entry exactly once — `projects/`, `genesis-source`, `workspaces/*/*`, the `!workspaces/*/CONTEXT.md` negation AFTER `workspaces/*/*`, `*.tmp`, `*.tmp.*` and `.genesis/` LAST — with `.genesis/` already present on a FRESH root from `ensure/1` and no entry appended twice on a second pass.
  `ensure/1` is total and idempotent: an existing repository is REUSED (a `.git` GITFILE accepted silently, a `.git` SYMLINK logging one warning, an uncreatable root logging one warning) and it still answers `:ok`; `ensure_gitignore/1` preserves a user file byte-for-byte (a hand-written `.genesis/` line included) and appends ONLY the missing entries IN ORDER, with no joined line when the user file lacks a trailing newline.
- `./slug_repair_test.exs` → `EvoGit.VCT.change_workspace_slug/2` (→ `EvoGit.VCT.SlugRepair`, the repair path behind `mix vct.workspace set-slug`) on an isolated stack, addressed by the point OR a bare slug: the repaired flat entry keeps `name`/`description`/members ids+order+roles/`last_opened_at` and moves ONLY the point and `path`, persisted task references are repointed (`linked_workspace_point` plus the `vct_point`/`workspace_point`/`workspace.point` opts keys of an already-annotated task, a legacy task's `opts` left byte-identical), the old `<vct_dir>/workspaces/<old_slug>` directory is removed and the new one materialized, and a backfill-derived slug is repairable without touching its project link.
  Refusals leave the table untouched: `:slug_taken` for an occupied slug, `:not_a_workspace` for a project point, `:not_found` for an unknown/reserved point and `:invalid_slug` for any non-canonical segment (whitespace, blank, `a/b`, `..`, non-binary); the SAME slug is a NO-OP with no write, no `{:vct_updated, …}` broadcast and no timestamp churn.
- `./executable_location_test.exs` → `EvoGit.VCT.executable_location/1`: a workspace point resolves to its physical directory as a WORKSPACE RUN (`%{point, path, workspace?: true}`, the tree reconciled into a real directory holding one member symlink), a project/reserved point to its bound OS path (`workspace?: false`), and every refusal arm answers exactly `{:error, :vct_link_unresolvable}`.

## Constraints

- `EvoGit.VCT.workspace_entries/1,2` answers FLAT entries: the entry map carries `slug`, `name`, `description`, `point`, `path`, `members`, `missing` and `nested`, and each `:members` element is a FLAT map of `id`, `role`, `name`, `path` and `point` — never a nested link struct (`workspace_members/1` is the link-struct form).
- A workspace member's `id` comes from `EvoGit.VCT.WorkspaceEntry.normalize_members/2` (a stored id is kept VERBATIM, a legacy ref mints one from the resolved repository basename), so the materialized symlink name and the entry `id` always agree.
- Broadcast assertions subscribe to the STACK's `pubsub`, never to `EvoGit.PubSub`.
- Process-backed VCT suites live one level up (`../vct_test.exs`, `../vct_workspace_test.exs`, `../vct_workspace_rpc_test.exs`, `../vct_workspace_task_test.exs`).
