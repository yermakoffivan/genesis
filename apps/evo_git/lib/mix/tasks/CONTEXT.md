# Mix Tasks (`lib/mix/tasks/`)

## Intent

Mix tasks for the `:evo_git` app.
Release-time: `mix changelog` (AI-generated Keep-a-Changelog section from git history) and `mix bump.version` (bump the single-source-of-truth `VERSION` and sync it to the desktop manifests + README badge) — both interactive (shell `yes?` prompts), run git/file operations, and expose a call-time-resolved testability seam so their suites can run under `async: true`.
Operational: `mix migrate.store` (standalone manual `tasks.sqlite` upgrade), `mix store.maintenance` (on-demand `PRAGMA optimize` / `VACUUM`) and `mix vct.workspace` (create/inspect/edit VCT workspaces through the isolated store, never by editing rows).
Benchmark: `mix bench.io` (self-contained filesystem/git I/O measurement over a throw-away synthetic repo — runs with NO Genesis application and prints a human report or, with `--json`, only a JSON document).

## API Surface

| File | Module | Summary |
|---|---|---|
| `changelog.ex` | `Mix.Tasks.Changelog` | `mix changelog <version> [--from <ref>] [--to <ref>] [--model <id>] [--file <path>]`. PR/merge-aware first-parent collection, two-stage (map-reduce) LLM summarization via `ReqLLM.stream_object`, keeps `CHANGELOG.md`. `@requirements ["app.config"]` kept. |
| `bump.version.ex` | `Mix.Tasks.Bump.Version` | `mix bump.version <version>`. Rewrites `VERSION`, `desktop/src-tauri/{tauri.conf.json,Cargo.toml,Cargo.lock}`, `README.md`; interactively commits the touched files and optionally delegates to `Mix.Tasks.Changelog.run/1`. |
| `migrate.store.ex` | `Mix.Tasks.Migrate.Store` | `mix migrate.store [db_path]`. Thin `Ecto.Migrator` wrapper: boots a private UNNAMED dynamic `EvoGit.Repo` instance on the target DB and runs `EvoGit.Store.Boot.run_migrations/1` — the EXACT call the store boot uses — then reports the applied versions (or "already current") and stops the instance. The store auto-migrates at boot, so this is NORMALLY A NO-OP; it exists for manual verification (a copied DB, an interrupted upgrade) and works when the app cannot boot (never starts `:evo_git`; only `ensure_all_started(:ecto_sql)`). Its private instance is started with the app's SHARED DBConnection budget — `Keyword.merge(EvoGit.Repo.start_opts(), database: …, name: nil, pool_size: 1)`, the same shape as the private `Boot.start_opts/2` — because Ecto's own `@defaults` (`timeout: 15_000`) arrive as start opts and would otherwise win (see the `EvoGit.Repo` moduledoc). Idempotent. |
| `vct.workspace.ex` | `Mix.Tasks.Vct.Workspace` | `mix vct.workspace list \| show <name-or-point> \| create <name> --member <POINT_OR_PATH> [--member …] [--description <text>] [--slug <slug>] \| rename <name-or-point> <new-name> \| add-member <name-or-point> <POINT_OR_PATH> \| remove-member <name-or-point> <MEMBER_ID_OR_REF> \| reorder <name-or-point> <id,id,...> \| delete <name-or-point> [--data-dir <path>]`. Workspace CRUD over the workspace core (`create_workspace/4`, `rename_workspace/2`, `add_workspace_member/3`, `remove_workspace_member/2`, `reorder_workspace_members/2`, `delete_workspace/1`, `workspace_entries/1,2`): `<name-or-point>` is a `vct:///workspaces/<slug>` point or a bare name (slug or display name), `--member`/`add-member` take a `vct:///…` point or an OS path (`~`/relative expanded, stored verbatim — a path member resolves to its project link once that repo is registered, nothing must exist on disk), `--slug` pins the immutable point segment, `remove-member` takes a member id/point/path and `reorder` the complete comma-separated id permutation. Output contract: `list` prints `Workspaces: <n>` (newest first, `workspace_entries/1` order) then ONE block per workspace; `show` and every mutating command print ONE block of `slug:`, `name:`, `description:` (`(none)` when absent), `point:`, `physical path:` (`<unavailable>` when uncomputable) plus one `id: … \| role: … \| path: … \| point: …` line per resolved member and one `MISSING: <stored ref> (id: <id>)` / `NESTED: …` line per unresolved or nested ref (never dropped, ids stay addressable); `delete` prints one `Deleted workspace <point>` line. NEVER writes rows itself. `Mix.raise` on a missing/unknown subcommand, a wrong positional arity, a blank `<name-or-point>`/name, a `create` without `--member`, `--member`/`--description`/`--slug` on any other subcommand, a bad `--slug`, an empty `<id,id,...>` entry, a mistyped/nested member point — ALL before the private stack boots — and on any `EvoGit.VCT` `{:error, reason}` (human sentence + `inspect/1` of the reason). `@requirements ["app.config"]`. |
| `store.maintenance.ex` | `Mix.Tasks.Store.Maintenance` | `mix store.maintenance [--data-dir <path>] [--vacuum] [--optimize \| --no-optimize]`. On-demand SQLite maintenance only (boot already runs a best-effort `PRAGMA optimize`; the supervised `EvoGit.Store.Maintenance` repeats it hourly): `--vacuum` first flips `auto_vacuum` to INCREMENTAL when needed, then vacuums; prints file size + `page_size`/`page_count`/`freelist_count`/`auto_vacuum` before/after. Boots a private UNNAMED dynamic `EvoGit.Repo` (`pool_size: 1`) and never starts `:evo_git`, like `mix migrate.store`. `@requirements ["app.config"]`. |
| `bench.io.ex` | `Mix.Tasks.Bench.Io` | `mix bench.io [--dir PATH] [--iterations N] [--warmup N] [--files N] [--writes N] [--reads N] [--file-size BYTES] [--seed N] [--label STRING] [--fsync] [--keep] [--json] [--help]` (aliases `-n`, `-h`). Prints the human report from `EvoGit.Bench.Report.render_text/1`, or with `--json` ONLY `EvoGit.Bench.Report.render_json/1` on stdout; `--keep` retains the bench root. `parse_args/1` is PURE (`{:ok, opts} \| {:error, message} \| {:help}`, `--help` winning over every other token) and validates through `EvoGit.Bench.validate/1`, returning every setting merged over `EvoGit.Bench.defaults/0` with `:json` still present for `run/1` to consume; a bench failure raises `"bench.io failed in phase <phase>: <detail>"`. `@requirements ["app.config"]`. |

### `mix vct.workspace` isolation model

The task never starts `:evo_git` (no scheduler, no dashboard, no watcher); it starts only `:ecto_sql` + `:phoenix_pubsub` and then one throw-away supervisor holding an isolated `Phoenix.PubSub`, ONE uniquely-named `EvoGit.Store` (`pool_size: 1`, auto-migrating, bound to `<data-dir>/tasks.sqlite`) and ONE uniquely-named `EvoGit.VCT` bound to that store, torn down in `try/after` (best-effort `Supervisor.stop/1` so a command's original error survives).
Every VCT call reaches that private instance through the `:evogit_vct_server` process-dictionary seam (`EvoGit.VCT.server/0`), so nothing addresses the `EvoGit.VCT`/`EvoGit.Store` singletons of a concurrently running Genesis instance.
`--data-dir` (default `Application.get_env(:evo_git, :data_dir, EvoGit.Platform.data_dir())`) selects the directory holding `tasks.sqlite`; a fresh one is created and migrated on demand, which is why every argument is validated BEFORE the stack boots.

### Injectable seams (call-time resolved, defaults byte-for-byte unchanged)

- `opts[:root]` — anchors every git call (`System.cmd("git", args, cd: root, …)`) and resolves every relative path under it (`Path.join(root, rel)`); default `File.cwd!()` (default reproduces today's bare relative calls exactly). Removes the need for a VM-wide `File.cd!` in tests.
- `opts[:shell]` — the `Mix.Shell` used for all `info`/`error`/`yes?`; precedence `opts[:shell]` → app env `:mix_shell` → `Mix.shell()`. Removes the need for a global `Mix.shell(Mix.Shell.Process)` swap.
- Changelog summarizer seams (changelog.ex only) — precedence `opts[key]` → app env `:evo_git, key` → real impl: `:changelog_summarizer` (whole pipeline, default `Mix.Tasks.Changelog.summarize_pipeline/3`), `:changelog_pr_summarizer` (stage 1), `:changelog_aggregator` (stage 2). `bump.version.ex` forwards `root`, `shell`, and any of the three seam keys present in its own opts into the nested `Mix.Tasks.Changelog.run/1`.

### Test call shapes (for the test-side `async: true` flip)

- `Mix.Tasks.Changelog.run(["1.2.3", root: tmp, shell: shell, changelog_summarizer: fun])`
- `Mix.Tasks.Bump.Version.run(["1.2.3", root: tmp, shell: shell])`
- Keyword-tuple entries are split out of `args` BEFORE `OptionParser.parse` (CLI argv is plain strings, so this is a no-op on the CLI path); `run/1`'s public CLI contract is unchanged and no CLI flags were added.

## Constraints

- Production behavior MUST stay byte-for-byte identical when the new opts / app env values are ABSENT — every seam is read at CALL time. Do not change any user-facing output string, prompt, or message.
- Per-call `opts` overrides are the async-safe path; the `Application.get_env(:evo_git, …)` values remain the backward-compatible fallback.
- `mix format --check-formatted` and `mix compile --warnings-as-errors` must stay clean.
- `mix bench.io` keeps `@requirements ["app.config"]` (NEVER `"app.start"`): the benchmark must run with no Genesis application (no Store, TaskRegistry or scheduler), and it renders through `EvoGit.Bench.Report`.
- Do NOT run `mix changelog` / `mix bump.version` against the real repo casually — they mutate files and commit.
- All VCT vocabulary in this node lives in `vct.workspace.ex` alone (module `Mix.Tasks.Vct.Workspace`, task name `mix vct.workspace`, its help/usage/`@shortdoc`/`@moduledoc` text, and the `EvoGit.VCT.Link` / `EvoGit.VCT.Path` struct aliases); no other task here touches VCT links, projects or workspaces — the `bench.io` phrase "results are comparable only on the same mount" is a filesystem, not a VCT link.
- `mix vct.workspace` validates its whole command line (member refs, `--slug`, `<id,id,...>` entries, blanket `--member`/`--description`/`--slug` misuse) BEFORE it boots the private stack, so a mistyped argument can never create or migrate a database.
- `mix vct.workspace` creates NO rows the workspace core would not: a path member is stored as a path ref (never auto-registered as a project link), so members are resolved by the core's own point-then-path rule.

## Routing Table

- `migrate.store.ex` (`Mix.Tasks.Migrate.Store`) → same directory, OUT of this seam's scope (not covered above); its migrations live in `lib/evo_git/priv/repo/migrations/` — detail `lib/evo_git/store/CONTEXT.md` (Boot & Migrations).
- `vct.workspace.ex` (`Mix.Tasks.Vct.Workspace`) → the workspace rules it exposes (`create_workspace/4`, `rename_workspace/2`, `set_workspace_description/2`, `add_workspace_member/3`, `remove_workspace_member/2`, `reorder_workspace_members/2`, `delete_workspace/1`, `workspace_entries/1,2`, the flat `workspace_entry` shape with `missing`/`nested`, no nesting, uncapped) live in `lib/evo_git/vct/CONTEXT.md`; its suite is `apps/evo_git/test/evo_git/vct_workspace_task_test.exs`.
- `mix changelog`/`Mix.Tasks.Changelog` design + CI workflow usage → root `./CONTEXT.md` ("AI changelog generation") and `.github/workflows/CONTEXT.md`.
- Versioning (`VERSION` single source of truth, `mix bump.version` sync targets) → root `./CONTEXT.md` ("Versioning").
- Existing suites that exercise these tasks → `apps/evo_git/test/mix/tasks/` (owned by the test-side workstream; not documented here).
