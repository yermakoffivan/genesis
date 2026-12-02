defmodule EvoGit.VCT.UpgradeFromLedger11Test do
  @moduledoc """
  THE v0.15.0 → HEAD upgrade path, end to end, for a LEGACY database.

  A released v0.15.0 install ships migrations 1–9 and 11 (version 10 is
  RETIRED and never reused), so its ledger stops at 11, its VCT link table is
  still called `vct_mounts` (seven physical columns; the five LEGACY ones are
  `point`/`path`/`name`/`kind`/`last_opened_at`, `path` UNIQUE) and its `tasks`
  table has no `linked_workspace_point`. This suite builds exactly that file
  through the REAL pre-loaded migration source, seeds the legacy data a user
  actually has on disk, and then drives the production path to the current
  state:

    1. `EvoGit.Store` boots over the file → migrations 12 (the `vct_links`
       rename) and 13 (the annotation column) apply;
    2. the legacy project tasks are seeded through `EvoGit.Store.put_task/2`
       (the annotation column only exists after that boot, so a pre-13 row
       cannot be written through the facade);
    3. `EvoGit.VCT.init/1` runs the boot backfill (one single-member workspace
       per uncovered project link, slug AND name from the repo basename) and
       `EvoGit.VCT.TaskLinkage.link_all_safe/2` (the annotation), exactly as
       production does;
    4. a SECOND boot over the same store/data dir changes nothing.

  ## Why the point/path divergence is load-bearing

  Two of the seeded project points deliberately DISAGREE with their OS path
  basenames (`vct:///projects/foobar` bound to `<tmp>/genesis`), so the
  workspace must be named after the REPOSITORY (`genesis`), never the point
  segment. This is the user's real legacy shape.

  ## What is pinned

    * the ledger moves from the v0.15.0 set to the HEAD set, `vct_links`
      exists and `vct_mounts` is gone;
    * every project link survives byte-identically (point/path/name/opened);
    * one single-member workspace per project, slug AND name = repo basename,
      `last_opened_at` copied from the source project mount;
    * the matching task is annotated while `opts`/`project_path`/`status`/
      `updated_at` stay byte-identical and `opts` gains NO workspace key;
    * an unrelated task and an already-workspace-scoped task stay NULL;
    * the legacy task still decodes with the same type/status/result and no
      execution-mode opt;
    * a second boot writes no link row (no `{:vct_updated, _}` broadcast),
      adds no workspace and leaves every task cell and annotation identical.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Repo
  alias EvoGit.Store
  alias EvoGit.Store.Boot
  alias EvoGit.Store.RepoScope
  alias EvoGit.TaskInfo
  alias EvoGit.VCT

  @moduletag :tmp_dir

  # Every version a released v0.15.0 install shipped (10 is RETIRED).
  @v015_ledger [
    20_260_815_000_001,
    20_260_815_000_002,
    20_260_815_000_003,
    20_260_815_000_004,
    20_260_815_000_005,
    20_260_815_000_006,
    20_260_815_000_007,
    20_260_815_000_008,
    20_260_815_000_009,
    20_260_815_000_011
  ]

  # The two migrations HEAD appends on top of that ledger.
  @pending_versions [20_260_815_000_012, 20_260_815_000_013]
  @head_ledger @v015_ledger ++ @pending_versions
  @first_pending hd(@pending_versions)

  @genesis_opened "2025-11-02T09:42:12.001Z"
  @gamma_opened "2025-11-01T00:00:00.500Z"

  @linked_id "upgrade-linked-task"
  @unrelated_id "upgrade-unrelated-task"
  @scoped_id "upgrade-scoped-task"
  @scoped_point "vct:///workspaces/already"

  test "a v0.15.0 ledger-11 database upgrades, backfills, links and re-boots idempotently",
       %{tmp_dir: tmp_dir} do
    genesis = init_repo!(Path.join(tmp_dir, "repos/genesis"))
    alpha = init_repo!(Path.join(tmp_dir, "repos/alpha"))
    # A link's OS path need not exist, so the third project is never created.
    gamma = Path.join(tmp_dir, "repos/gamma")

    db_path = Path.join(tmp_dir, "legacy/tasks.sqlite")

    build_legacy_db!(db_path, [
      {"vct:///projects/foobar", genesis, "foobar", @genesis_opened},
      {"vct:///projects/alpha", alpha, "Alpha", nil},
      {"vct:///projects/gamma", gamma, "Gamma", @gamma_opened}
    ])

    # The fixture really is a v0.15.0 store: ledger 11, historical table name.
    # Migration 11 already rebuilt `vct_mounts` (so `path` is nullable and the
    # two workspace columns exist at the tail), but the FIVE LEGACY columns a
    # v0.15.0 install carries are `point, path, name, kind, last_opened_at` with
    # `path` UNIQUE.
    legacy_pid = start_repo!(db_path)
    assert migration_versions(legacy_pid) == @v015_ledger
    assert "vct_mounts" in table_names(legacy_pid)
    refute "vct_links" in table_names(legacy_pid)

    assert legacy_pid |> link_table_columns() |> Enum.take(5) ==
             ["point", "path", "name", "kind", "last_opened_at"]

    assert path_unique?(legacy_pid)
    stop_quietly(legacy_pid)

    stack = start_stack!(db_path, Path.join(tmp_dir, "server-data"))

    # (1) The store boot applied exactly the two pending migrations.
    repo_pid = Store.__repo_pid__(stack.store)
    assert migration_versions(repo_pid) == @head_ledger
    assert "vct_links" in table_names(repo_pid)
    refute "vct_mounts" in table_names(repo_pid)

    # …and every project link survived with its point/path/name unchanged.
    links_before_vct = Store.list_vct_links(stack.store)

    assert project_points(links_before_vct) |> Enum.sort() ==
             ["vct:///projects/alpha", "vct:///projects/foobar", "vct:///projects/gamma"]

    assert %{"path" => ^genesis, "name" => "foobar", "last_opened_at" => genesis_opened} =
             project_entry(links_before_vct, "vct:///projects/foobar")

    # (2) Seed the legacy tasks THROUGH the real store facade. The annotation
    # column only exists after the boot above, so this is the production writer
    # available for a pre-workspace task shape.
    for task <- [
          legacy_task(@linked_id, genesis, path: genesis, objective: "legacy genesis task"),
          legacy_task(@unrelated_id, Path.join(tmp_dir, "repos/elsewhere"),
            path: Path.join(tmp_dir, "repos/elsewhere"),
            objective: "unrelated task"
          ),
          legacy_task(@scoped_id, genesis,
            path: genesis,
            objective: "already-scoped task",
            workspace_point: @scoped_point
          )
        ] do
      assert :ok = Store.put_task(stack.store, task)
    end

    ids = [@linked_id, @unrelated_id, @scoped_id]
    before_vct = raw_task_snapshot(stack.store, ids)
    decoded_before = Store.get_task(stack.store, @linked_id)

    for {_id, row} <- before_vct do
      assert row.linked == nil
    end

    # (3) Boot the REAL VCT: the backfill creates the workspaces and the
    # linkage annotates the legacy tasks.
    stack = boot_vct!(stack)
    point = "vct:///workspaces/genesis"

    entries = VCT.workspace_entries()
    assert entries |> Enum.map(& &1.slug) |> Enum.sort() == ["alpha", "gamma", "genesis"]

    by_slug = Map.new(entries, &{&1.slug, &1})
    # The slug AND name come from the REPOSITORY basename, never the diverging
    # point segment `foobar`.
    assert by_slug["genesis"].point == point
    assert by_slug["genesis"].name == "genesis"
    assert by_slug["alpha"].name == "alpha"
    assert by_slug["gamma"].name == "gamma"

    links_after_first_boot = Store.list_vct_links(stack.store)
    workspace_rows = workspace_entries(links_after_first_boot)
    assert length(workspace_rows) == 3

    workspace_by_point = Map.new(workspace_rows, &{&1["point"], &1})
    genesis_source = project_entry(links_after_first_boot, "vct:///projects/foobar")
    gamma_source = project_entry(links_after_first_boot, "vct:///projects/gamma")

    assert workspace_by_point[point]["name"] == "genesis"
    assert workspace_by_point[point]["last_opened_at"] == genesis_source["last_opened_at"]
    assert workspace_by_point["vct:///workspaces/alpha"]["last_opened_at"] == nil

    assert workspace_by_point["vct:///workspaces/gamma"]["last_opened_at"] ==
             gamma_source["last_opened_at"]

    # The matching legacy task is annotated; the other two stay NULL.
    assert Store.count_tasks_linked_to(stack.store, point) == 1

    after_vct = raw_task_snapshot(stack.store, ids)
    linked_before = before_vct[@linked_id]
    linked_after = after_vct[@linked_id]

    assert linked_after.linked == point
    # `opts`, `project_path`, `status` and `updated_at` are BYTE-IDENTICAL.
    assert linked_after.opts == linked_before.opts
    assert linked_after.project_path == linked_before.project_path
    assert linked_after.status == linked_before.status
    assert linked_after.updated_at == linked_before.updated_at
    assert linked_after.project_path == genesis

    # `opts` gained NO workspace key: the task stays an ordinary repo task.
    linked_opts = Jason.decode!(linked_after.opts)

    for key <- ["workspace", "workspace_point", "vct_point"] do
      refute Map.has_key?(linked_opts, key), "opts unexpectedly carries #{inspect(key)}"
    end

    assert after_vct[@unrelated_id].linked == nil
    assert after_vct[@scoped_id].linked == nil
    # The already-scoped row keeps the facts it was written with.
    assert after_vct[@scoped_id].opts == before_vct[@scoped_id].opts

    # The legacy task still decodes with the same type/status/result and no
    # execution-mode opt.
    decoded = Store.get_task(stack.store, @linked_id)

    assert {decoded.type, decoded.status, decoded.result} ==
             {decoded_before.type, decoded_before.status, decoded_before.result}

    assert decoded.project_path == genesis
    assert Map.new(decoded.opts)[:path] == genesis

    for key <- [:workspace, :workspace_point, :vct_point] do
      refute Map.has_key?(Map.new(decoded.opts), key)
    end

    # (4) A SECOND boot over the same store + data dir changes NOTHING.
    first_projection = link_projection(links_after_first_boot)
    :ok = Phoenix.PubSub.subscribe(stack.pubsub, "vct")

    second = boot_vct!(stack)

    # No persist on the second boot: `boot_sync/2` only broadcasts when the
    # table actually changed.
    refute_receive {:vct_updated, _node}, 100

    assert Store.list_vct_links(second.store) == links_after_first_boot
    assert link_projection(Store.list_vct_links(second.store)) == first_projection
    assert length(workspace_entries(Store.list_vct_links(second.store))) == 3
    assert Store.count_tasks_linked_to(second.store, point) == 1
    assert raw_task_snapshot(second.store, ids) == after_vct
    assert migration_versions(Store.__repo_pid__(second.store)) == @head_ledger
  end

  ## ── Fixture: a released v0.15.0 database ─────────────────────────────────

  defp build_legacy_db!(path, mounts) do
    File.mkdir_p!(Path.dirname(path))
    pid = start_repo!(path)

    applied =
      for {version, module} <- Boot.migration_source(), version < @first_pending do
        assert Ecto.Migrator.up(Repo, version, module, dynamic_repo: pid) == :ok
        version
      end

    # The source is ascending, so this is the exact v0.15.0 ledger.
    assert applied == @v015_ledger

    for {point, mount_path, name, opened_at} <- mounts do
      assert :ok =
               exec!(
                 pid,
                 "INSERT INTO vct_mounts (point, path, name, kind, last_opened_at) " <>
                   "VALUES (?, ?, ?, 'git', ?)",
                 [point, mount_path, name, opened_at]
               )
    end

    stop_quietly(pid)
    :ok
  end

  defp init_repo!(path) do
    File.mkdir_p!(path)
    {:ok, _output} = EvoGit.Adapters.Git.init(path)
    path
  end

  defp legacy_task(id, project_path, opts) do
    %TaskInfo{
      id: id,
      type: :evolve,
      status: :completed,
      opts: opts,
      project_path: project_path,
      started_at: ~U[2026-01-01 00:00:00Z],
      finished_at: ~U[2026-01-01 00:05:00Z]
    }
  end

  ## ── Stack lifecycle ──────────────────────────────────────────────────────

  defp start_stack!(db_path, data_dir) do
    unique = System.unique_integer([:positive])
    store = :"evogit_upgrade_store_#{unique}"
    pubsub = :"evogit_upgrade_pubsub_#{unique}"

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({Phoenix.PubSub, name: pubsub}, id: pubsub)
    )

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({EvoGit.Store, data_dir: db_path, name: store}, id: store)
    )

    %{store: store, pubsub: pubsub, data_dir: data_dir}
  end

  defp boot_vct!(stack) do
    name = :"evogit_upgrade_vct_#{System.unique_integer([:positive])}"

    pid =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {VCT, [name: name, data_dir: stack.data_dir, store: stack.store, pubsub: stack.pubsub]},
          id: name
        )
      )

    Process.put(:evogit_vct_server, name)
    Map.merge(stack, %{vct: name, pid: pid})
  end

  # The unnamed dynamic repo `mix migrate.store` uses, so applied versions stay
  # observable.
  defp start_repo!(path) do
    {:ok, pid} = Repo.start_link(database: Path.expand(path), name: nil, pool_size: 1)
    Process.unlink(pid)
    on_exit(fn -> stop_quietly(pid) end)
    pid
  end

  defp stop_quietly(pid) do
    if Process.alive?(pid), do: :ok = Boot.stop(pid), else: :ok
  end

  ## ── Raw reads ────────────────────────────────────────────────────────────

  # The RAW stored cells: "byte-identical" is asserted on these, not on a
  # decoded round trip.
  defp raw_task_snapshot(store, ids) do
    repo = Store.__repo_pid__(store)

    rows =
      RepoScope.with_repo(repo, fn ->
        Repo.query!(
          "SELECT id, opts, project_path, status, updated_at, linked_workspace_point " <>
            "FROM tasks ORDER BY id"
        ).rows
      end)

    Map.new(rows, fn [id, opts, path, status, updated_at, linked] ->
      {id,
       %{
         opts: opts,
         project_path: path,
         status: status,
         updated_at: updated_at,
         linked: linked
       }}
    end)
    |> Map.take(ids)
  end

  defp migration_versions(pid) do
    pid
    |> query_rows("SELECT version FROM schema_migrations ORDER BY version")
    |> List.flatten()
  end

  defp table_names(pid) do
    pid
    |> query_rows("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
    |> List.flatten()
  end

  # The physical columns of the historical `vct_mounts` table, in order.
  defp link_table_columns(pid) do
    pid
    |> query_rows("PRAGMA table_info(vct_mounts)")
    |> Enum.map(fn [_cid, name | _rest] -> name end)
  end

  # `path` is UNIQUE when some UNIQUE index covers exactly it (the rebuilt
  # table's autoindex has a re-derived name, so locate it by its COLUMNS).
  defp path_unique?(pid) do
    pid
    |> query_rows("PRAGMA index_list(vct_mounts)")
    |> Enum.any?(fn
      [_seq, name, 1, _origin, _partial] ->
        pid |> query_rows("PRAGMA index_info('#{name}')") == [[0, 1, "path"]]

      _other ->
        false
    end)
  end

  defp query_rows(pid, sql, params \\ []) do
    RepoScope.with_repo(pid, fn -> Repo.query!(sql, params).rows end)
  end

  defp exec!(pid, sql, params) do
    RepoScope.with_repo(pid, fn -> {:ok, _result} = Repo.query(sql, params) end)
    :ok
  end

  ## ── Link projections ─────────────────────────────────────────────────────

  defp project_entry(links, point) do
    Enum.find(links, &(&1["point"] == point and &1["kind"] != "workspace"))
  end

  defp project_points(links) do
    links
    |> Enum.reject(&(&1["kind"] == "workspace"))
    |> Enum.map(& &1["point"])
  end

  defp workspace_entries(links), do: Enum.filter(links, &(&1["kind"] == "workspace"))

  # The stable projection a second boot must not change.
  defp link_projection(links) do
    links
    |> Enum.sort_by(& &1["point"])
    |> Enum.map(&{&1["point"], &1["name"], &1["kind"], &1["path"], &1["last_opened_at"]})
  end
end
