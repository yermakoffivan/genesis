# evo_git/store — Test Tree

## Intent
Tests for the Ecto persistence layer use real unnamed dynamic `EvoGit.Repo` instances on isolated synthetic SQLite files.
The shipped migration chain is twelve files: `20260815000001`–`20260815000009`, `20260815000011`, `20260815000012` and `20260815000013` (version 10 is RETIRED and never reused).
Boot runs ordinary pending migrations with `all: true`, with no development-ledger collision reconciliation or abandoned compression repair.
Migrations 7 (`20260815000007_vct_mounts`) and 11 (`20260815000011_vct_workspace_mounts`) are FROZEN history: they create and rebuild the table under its historical `vct_mounts` name and are never rewritten.
Migration 13 (`20260815000013_task_workspace_linkage`, `EvoGit.Repo.Migrations.TaskWorkspaceLinkage`) appends the nullable `tasks.linked_workspace_point TEXT` (the 22nd column) plus the non-unique `idx_tasks_linked_workspace_point`, probe-guarded and never backfilled.
Migration 12 (`20260815000012_vct_links`, `EvoGit.Repo.Migrations.VctLinks`) is the ONE place the chain reaches the current name: `ALTER TABLE vct_mounts RENAME TO vct_links`, probe-guarded through `sqlite_master` + `PRAGMA table_info`, so a fresh database, every full chain and every upgraded file end with `vct_links` and no `vct_mounts`.
The link table keeps its seven columns — `point` TEXT PRIMARY KEY NOT NULL, `path` TEXT UNIQUE and nullable, `name`/`kind` TEXT NOT NULL, nullable `last_opened_at`/`members`/`description` — served by `EvoGit.Store.Schemas.VctLinkRow`, `EvoGit.Store.Operations.VctLinks`, `EvoGit.Store.list_vct_links/1` and `save_vct_links/2`.
Clean and tagged-release upgrades retain migration 5's archive fan-out, result-duplicate stripping and source-column drop, and migration 7's project import, invalid-path skip, 100-newest cap and source-table drop.
Interrupted preservation objects fail closed before migrations rather than being restored or interpreted.

## Routing Table
- `operations/` → typed-schema operation tests for tasks, lightweight reads, summaries (including the `select_tasks_summary_by_path` VCT-point `project_path` arm), pages, safety, archives and VCT links.
- `operations/workspace_links_test.exs` → `EvoGit.Store.Operations.WorkspaceLinks`: annotation-only links (`opts`/`project_path`/`updated_at` byte-identical), the already-workspace-scoped guard, malformed-pair and zero-argument totality, the `vct:` filter arm reaching a linked legacy task in the page/full-page/summary-by-path reads, `relink_workspace_point/3` rewriting the column plus exactly the three stored JSON point references (no invented keys, zeros on a second run), the 19th summary key, `put_task/2` preserving the annotation across a status change and a `finished_at` write, and the facade handlers.
- `task_workspace_linkage_migration_test.exs` → migration 13's fresh shape (nullable TEXT at the tail, non-unique index on exactly that column), a ledger-12 → 13 upgrade driven through the real migration source (the pre-existing row survives byte-identically with a NULL annotation and only version 13 is pending) and an `up/0` re-run no-op.
- `operations/vct_links_test.exs` → `EvoGit.Store.Operations.VctLinks`: NEWEST-FIRST `list/1` with `nil` `last_opened_at` last, the transactional whole-state `save/2` reconcile (vanished points deleted, survivors upserted in ONE immediate transaction, a freed UNIQUE `path` reusable), the JSON `members` boundary (`NULL`/corrupt → `[]` with one warning per row), nullable `path`, plain `description` and the disk-full arm.
`operations/safety_test.exs` also pins the LOAD-failure fallback of `safe_select_all_tasks/1`: 133 rows with 3 wrong-typed cells (`agent_count` TEXT via a side `Xqlite` connection, straddling both 100-id chunks) return the 130 good rows in insertion order with ONE skip warning per poisoned row plus the single batch-load warning.
- `historical_sources_test.exs` → empty and unknown-shape `__genesis_historical_sources` markers, hidden `tasks.__genesis_preserved_archive_metadata`, hidden `__genesis_preserved_projects`, and combined remnants refuse `Boot.run_migrations/1` before ledger bootstrap or migration.
Repeated attempts preserve exact schema, ledger and source bytes both without a ledger and with versions 1–9 stamped.
- `boot_migration_test.exs` → fresh schema and raw pre-Ecto 15/17/19/20-column adoption, exact physical column order, nullable tail appends, healthy data preservation, the seven-column `vct_links` inventory with `vct_mounts` ABSENT after the full chain, and the final indexes.
- `boot_normalization_test.exs` → raw pre-boot values exercising timestamp, result and opts normalization, backfills and quarantine.
- `boot_migration_source_test.exs` → exactly twelve preloaded ascending `{version, module}` pairs matching filenames (ending at `20260815000013_task_workspace_linkage`), memoization, loaded modules and repeated boot without migration-module redefinition warnings.
- `boot_migration_lock_test.exs` → the `:aborted` migration-lock arm through the `:store_boot_lock_fun` seam: `start_dynamic/2` answers `{:error, :migration_lock_unavailable}` with no pid and no migration stamped, `run_migrations/1` raises the ONE lock message, the seam is consulted with the production lock id, and an unset seam still boots and lists the source (default-inert control).
- `archive_migration_test.exs` → migration 5 creates the 23-column archive table, fans out one row per agent, strips duplicated result archives and drops `archive_metadata`.
It pins partial fan-out idempotency, corrupt-source skip/log/dump behavior and unchanged `updated_at`.
- `vct_mounts_migration_test.exs` → migration 7's FROZEN creation of the historical five-column `vct_mounts` table: ordinary legacy and tagged v0.14.1 upgrade paths, link naming/deduplication, invalid-path skip, newest-100 cap and the `projects` drop.
Unreadable project sources roll migration 7 back atomically with the source and pending ledger preserved.
- `vct_workspace_mounts_migration_test.exs` → migration 11's FROZEN additive rebuild of `vct_mounts` into the seven-column shape (nullable `path`, `members`/`description` at the tail): applied, re-run no-op, partially-new and missing-table arms, byte-identical carried-over columns and coexisting NULL paths.
- `vct_links_migration_test.exs` → migration 12's in-place rename to `vct_links`: both tables present raises `Ecto.MigrationError`, an already-renamed file is a no-op that still asserts the post-shape, the `vct_mounts` path asserts the pre-shape, renames and asserts the post-shape plus the UNIQUE `path` index (located by its columns, never its name), and neither table raises the error naming migration 7.
- `v0138_upgrade_path_test.exs` → independent raw tagged v0.13.8 fixture stamped 1/2/3, pending migrations 4–9, 11, 12 and 13, exact final schema/indexes, archive fan-out/strip/drop, project import into `vct_links` and the `projects` drop, healthy rows and idempotent rerun.
- `canonical_schema_test.exs` → fresh twelve-version chain, exact 22-column tasks and 23-column archive schemas, the seven-column `vct_links` schema with neither `vct_mounts` nor `projects` in `sqlite_master`, final indexes and executed-SQL proof of no create-then-drop legacy objects.
A second boot emits only the migrator's own schema_migrations bootstrap DDL and changes no persisted schema or rows.
- `composite_index_test.exs` → migration 3 shapes, postconditions, filter/pagination correctness and generated-SQL query plans without temporary sorting.
- `covering_index_test.exs` → migration 4 shapes/postconditions and generated-SQL covering plans, with dropped-index non-vacuity checked on fresh connections.
- `repo_test.exs` → dynamic repo lifecycle, the twelve-version ledger, exact table/index inventory, idempotency, multi-instance isolation and connection PRAGMAs.
- `repo_scope_test.exs` → dynamic binding, nesting and restore-on-raise/throw/exit.
- `pool_size_test.exs` → default six-reader pool, explicit pool size, invalid-size rejection, checkout concurrency and migrated schema on every pooled connection.
- `task_page_api_test.exs` → facade arities, exact page/lite return shapes on isolated stores, and the VCT-point `project_path` page filter (a `vct:///…` filter matches the point persisted in `opts.vct_point`, a plain path keeps exact-equality matching, an unclaimed point matches nothing).
- `store_invariants_test.exs` → closed status/opt whitelists, atom/string data-plane key shapes, canonical model identity and unknown-status lease handling.
- `types_test.exs` and `errors_test.exs` → database-free codec/type and disk-full classifier matrices.
- `read_fault_isolation_test.exs` → read crash/deadline/spawn-failure documented degraded values, store survival and single facade log without OTP crash reports.
- `store_write_offload_test.exs` → linked per-store writer, reply-after-commit, strict arrival ordering, facade availability and unchanged disk-full/crash contracts.
- `maintenance_test.exs` → effective live connection budgets, one boot optimize, on-demand maintenance and maintenance task behavior.
- `awaiting_input_roundtrip_test.exs` → status and session-mode persistence through full/lite/page/summary/lease reads.
- `VALIDATION.md` → current validation commands and dependency blockers, not a normal-suite success claim.

## API Surface
Tests drive `Boot.start_dynamic/1,2`, `Boot.run_migrations/1`, `RepoScope.with_repo/2`, `Repo.query!/3`, Store facade calls and typed operation modules.
`PRAGMA table_info` assertions pin `[cid, name, type, notnull, default, pk]` exactly, for `tasks`, `task_agent_archives` and `vct_links`.
Summary/page rows have exactly 19 keys including `session_mode`, `pause_kind` and `linked_workspace_point`, without heavy result blobs.
Archive rows are plain JSON-backed relational records keyed by `(task_id, agent_id)`, with TEXT `repo_id` and roster index `(task_id, depth, agent_id)`.

## Constraints
All modules are `async: true` except `maintenance_test.exs` (global app-env maintenance seams), `archive_migration_test.exs` (shared platform migration-dump path) and `boot_migration_lock_test.exs` (the `:evo_git, :store_boot_lock_fun` app env injected into the migration lock, which a concurrently booting store would observe), whose in-file documentation names their forcing globals.
No mocks or user-database copies are used; historical fixtures are independent raw SQL literals.
Migration/schema suites deliberately boot fresh databases because migration is their subject; ordinary operation/facade suites use immutable checkpointed `EvoGit.TestSupport.StoreTemplate` copies.
Do not introduce test-side migration locks: production owns the global migration-source lock and preloaded source memo.
Assertions stay exact, including raw bytes, schema order, key sets and non-vacuous query plans.
Tmp filenames must be unique across BEAM restarts and cleaned with their WAL/SHM sidecars.
Unlink dynamic repos and guard cleanup with `Process.alive?/1` because `on_exit` runs after the test process exits.
Use events or pool checkout metrics rather than fixed observation windows; construct in-flight writes with an external `BEGIN IMMEDIATE` lock.
Connection-scoped `PRAGMA query_only` fault injection requires an explicitly one-connection pool, never the default six-reader pool.
`insert_all` bypasses Ecto defaults, so VCT link fixtures supply `kind: "git"` explicitly.
Captured stderr is shared across async modules, so redefinition refutes must name the suite's migration modules rather than match all compiler warnings.
Normalization fixtures must seed raw before first boot, because already stamped migrations do not rerun.
xqlite 0.16 reports SQL `PRAGMA busy_timeout` as zero; `Xqlite.get_busy_timeout/1` pins the configured wait separately, and stale-driver harness results never justify weakening that assertion.
