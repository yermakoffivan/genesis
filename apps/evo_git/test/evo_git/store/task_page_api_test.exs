defmodule EvoGit.Store.TaskPageApiTest do
  @moduledoc """
  Facade-level coverage for the LIGHTWEIGHT task read API added to
  `EvoGit.Store` (`select_tasks_page/2`, `get_task_lite/2`) plus the
  per-agent archive surface (`put_task_archive/2`, `list_task_archives/3`,
  `get_agent_archive/3`, `delete_task_archives/2`).

  The pages_test.exs suite pins the operations' semantics; this file pins the
  FACADE: the public client functions exist with the documented arities
  (including the `select_tasks_page(opts)` single-argument form that targets the
  default store), dispatch through the store GenServer, and keep their return
  shapes. Each test starts its OWN uniquely-named store GenServer so it never
  touches the shared application store; its database file is a byte copy of the
  module's schema-complete template (`EvoGit.TestSupport.StoreTemplate`), so the
  seven migrations' DDL is paid once per module instead of once per test.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Store
  alias EvoGit.TaskInfo
  alias EvoGit.TaskRegistry
  alias EvoGit.TestSupport.StoreTemplate

  # ONE schema-complete template per module; each test copies it and boots its
  # OWN database file from the copy.
  setup_all do
    {:ok, %{copy_db: StoreTemplate.new!()}}
  end

  setup %{copy_db: copy_db} do
    Process.put(:store_template_copy, copy_db)
    :ok
  end

  defp start_store! do
    unique =
      "#{System.pid()}_#{System.system_time(:millisecond)}_" <>
        "#{System.unique_integer([:positive, :monotonic])}_#{inspect(self())}"

    data_dir = Path.join(System.tmp_dir!(), "evogit_page_api_#{unique}.sqlite")
    name = :"page_api_store_#{unique}"

    # The module's template copy function, put in the test's process dictionary
    # by `setup/1` (a `setup_all` value cannot reach a helper called from a
    # test body). Boot then only has to run the probe-guarded no-op migrations.
    Process.get(:store_template_copy).(data_dir)

    {:ok, pid} = Store.start_link(data_dir: data_dir, name: name, pool_size: 1)
    Process.unlink(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000), else: :ok

      File.rm(data_dir)
      File.rm(data_dir <> "-wal")
      File.rm(data_dir <> "-shm")
    end)

    name
  end

  # A uniquely-named TaskRegistry bound to `store`, so the registry mirror
  # (`TaskRegistry.list_tasks_page/1`) can be driven without touching the
  # app-global singleton. `server/0` resolves the `:evogit_task_registry_server`
  # process-dictionary key in the test process, so every call routes here.
  defp start_registry!(store) do
    unique =
      "#{System.pid()}_#{System.system_time(:millisecond)}_" <>
        "#{System.unique_integer([:positive, :monotonic])}_#{inspect(self())}"

    data_dir = Path.join(System.tmp_dir!(), "evogit_page_api_registry_#{unique}")
    name = :"page_api_registry_#{unique}"

    {:ok, pid} = TaskRegistry.start_link(name: name, task_store: store, data_dir: data_dir)
    Process.unlink(pid)
    Process.put(:evogit_task_registry_server, name)

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid, :normal, 5_000), else: :ok
      File.rm_rf(data_dir)
    end)

    name
  end

  defp task(id, started_at, overrides \\ []) do
    struct!(
      TaskInfo,
      Keyword.merge(
        [
          id: id,
          type: :evolve,
          status: :completed,
          opts: [path: "/facade/proj", objective: "facade #{id}"],
          started_at: started_at,
          finished_at: started_at,
          logs: ["line"],
          result: {:ok, %{commit_sha: "sha-#{id}", branch_name: "genesis/agent_#{id}"}},
          agent_count: 1
        ],
        overrides
      )
    )
  end

  test "select_tasks_page/2 dispatches to the store and keeps its shape" do
    store = start_store!()
    base = ~U[2026-02-01 00:00:00.000Z]

    :ok = Store.put_task(store, task("t-old", base))
    :ok = Store.put_task(store, task("t-new", DateTime.add(base, 10, :second)))

    assert %{rows: rows, total: 2} = Store.select_tasks_page(store, limit: 10)
    assert Enum.map(rows, & &1.id) == ["t-new", "t-old"]

    # A summary row never carries a blob key (and there is no archive column
    # on the task row any more — it lives in `task_agent_archives`).
    for absent <- [:result, :logs, :usage] do
      refute Map.has_key?(hd(rows), absent)
    end

    # Filters + the last-page refetch go through the facade unchanged.
    assert %{rows: [only], total: 1} = Store.select_tasks_page(store, search: "t-old")
    assert only.id == "t-old"

    assert %{rows: [last], total: 2} = Store.select_tasks_page(store, limit: 1, offset: 9999)
    assert last.id == "t-old"
  end

  test "get_task_lite/2 is field-identical to get_task/2 (the archive lives in its own table)" do
    store = start_store!()
    :ok = Store.put_task(store, task("t-detail", ~U[2026-02-01 00:00:00.000Z]))
    :ok = Store.put_task_archive(store, %{task_id: "t-detail", agent_id: 1, objective: "detail"})

    lite = Store.get_task_lite(store, "t-detail")
    assert %TaskInfo{id: "t-detail"} = lite
    # Nothing is dropped from the task row: the lite read equals the full read.
    assert lite == Store.get_task(store, "t-detail")
    assert {:ok, data} = lite.result
    assert data.commit_sha == "sha-t-detail"

    # The task struct has NO archive field at all; a task's archived agents are
    # reachable only through the relational `task_agent_archives` reads.
    refute Map.has_key?(%TaskInfo{}, :archive_metadata)

    assert %{entries: [%{"agent_id" => 1}], total: 1} =
             Store.list_task_archives(store, "t-detail")

    assert %{"agent_id" => 1} = Store.get_agent_archive(store, "t-detail", 1)

    # Missing rows keep each read's documented empty shape.
    assert Store.get_task_lite(store, "nope") == nil
  end

  test "select_tasks_page/2 total agrees with the rows its filters actually yield" do
    store = start_store!()
    base = ~U[2026-02-01 00:00:00.000Z]

    for i <- 0..3 do
      :ok = Store.put_task(store, task("c-#{i}", DateTime.add(base, i, :second)))
    end

    for i <- 4..5 do
      :ok =
        Store.put_task(
          store,
          task("r-#{i}", DateTime.add(base, i, :second), status: :running, result: nil)
        )
    end

    for filters <- [
          [],
          [status: "completed"],
          [status: "running"],
          [project_path: "/facade/proj"],
          [search: "c-2"]
        ] do
      %{total: total} = Store.select_tasks_page(store, filters: filters, limit: 50)

      # Walking the WHOLE paged set in pages of 2 yields exactly `total` rows,
      # with no row repeated and no empty page in the middle of the range.
      pages =
        for offset <- Enum.take_every(0..(total - 1), 2) do
          %{rows: rows} = Store.select_tasks_page(store, filters ++ [limit: 2, offset: offset])
          refute rows == [], "page at offset #{offset} came back empty for #{inspect(filters)}"
          Enum.map(rows, & &1.id)
        end

      walked = List.flatten(pages)

      assert length(walked) == total,
             "total #{total} disagrees with the #{length(walked)} rows for #{inspect(filters)}"

      assert walked == Enum.uniq(walked),
             "a row was rendered on two pages for #{inspect(filters)}"
    end
  end

  # The ONE project-path predicate (`EvoGit.Store.Operations.Filters.where_project_path/2`)
  # matches a task row two ways: exact `project_path` equality, PLUS — for a
  # `vct:`-prefixed filter only — the point persisted in the JSON `opts` column
  # (`$.vct_point`). A virtual-node task stores its RESOLVED OS path in
  # `project_path` while the point it was started on lives in `opts`, so a plain
  # equality-only filter would match nothing for the spelling the caller used.
  test "the project_path filter matches a persisted VCT point; the plain path is unchanged" do
    store = start_store!()
    _registry = start_registry!(store)

    uid = System.unique_integer([:positive, :monotonic])
    vct_id = "vct-point-#{uid}-node"
    ordinary_id = "vct-point-#{uid}-plain"

    physical = "/workspaces/projects/virtual-x"
    point = "vct:///workspaces/x"
    ordinary_dir = "/workspaces/projects/ordinary"
    base = ~U[2026-02-01 00:00:00.000Z]

    # A WORKSPACE row: the resolved physical directory is the maintained
    # `project_path` column, while `opts` carries the point it was started on.
    :ok =
      Store.put_task(
        store,
        task(vct_id, base,
          project_path: physical,
          opts: [
            path: physical,
            objective: "workspace task",
            vct_point: point,
            workspace_point: point
          ]
        )
      )

    # An ORDINARY row in a different directory with no point at all.
    :ok =
      Store.put_task(
        store,
        task(ordinary_id, DateTime.add(base, 1, :second),
          opts: [path: ordinary_dir, objective: "ordinary task"]
        )
      )

    # 1. The POINT spelling finds exactly the workspace row (through
    #    `opts.vct_point`), and the filtered total agrees.
    assert %{rows: [vct_row], total: 1} =
             TaskRegistry.list_tasks_page(project_path: point, limit: 50)

    assert vct_row.id == vct_id
    assert vct_row.project_path == physical
    assert vct_row.opts[:vct_point] == point

    # The same page read straight off the Store facade (the registry delegates
    # to it) pins the STORE-level predicate.
    assert %{rows: [%{id: ^vct_id}], total: 1} =
             Store.select_tasks_page(store, project_path: point, limit: 50)

    # 2. The ordinary path filter is unchanged: exact `project_path` equality
    #    finds the workspace row by its resolved physical directory…
    assert %{rows: [by_physical], total: 1} =
             TaskRegistry.list_tasks_page(project_path: physical, limit: 50)

    assert by_physical.id == vct_id

    # …and the ordinary task's own directory finds exactly that task.
    assert %{rows: [ordinary], total: 1} =
             TaskRegistry.list_tasks_page(project_path: ordinary_dir, limit: 50)

    assert ordinary.id == ordinary_id

    # 4. A point no row names matches nothing — the `json_valid`/`json_extract`
    #    arm does not over-match.
    assert %{rows: [], total: 0} =
             TaskRegistry.list_tasks_page(
               project_path: "vct:///workspaces/unclaimed",
               limit: 50
             )
  end

  test "the archive roster's total agrees with its pages; include_total/include_settings pass through" do
    store = start_store!()

    for agent_id <- 1..5 do
      :ok =
        Store.put_task_archive(store, %{
          task_id: "t-roster",
          agent_id: agent_id,
          depth: rem(agent_id, 2),
          usage: %{"input_tokens" => agent_id},
          llm_settings: %{"model_id" => "deepseek-chat"}
        })
    end

    assert %{entries: entries, total: 5} = Store.list_task_archives(store, "t-roster", limit: 2)
    assert length(entries) == 2

    pages =
      for offset <- [0, 2, 4] do
        %{entries: page, total: 5} =
          Store.list_task_archives(store, "t-roster", limit: 2, offset: offset)

        Enum.map(page, & &1["agent_id"])
      end

    # `depth ASC, agent_id ASC` — the spawn tree, root (depth 0) first: agents
    # 2 and 4 sit at depth 0, agents 1, 3 and 5 at depth 1. The pages tile that
    # order exactly, with no gap and no repeat.
    assert List.flatten(pages) == [2, 4, 1, 3, 5]

    # `include_total: false` reaches the operation: no count, `nil` (not 0).
    assert %{entries: [_], total: nil} =
             Store.list_task_archives(store, "t-roster", limit: 1, include_total: false)

    # `include_settings: true` reaches the operation: the export-only columns
    # are selected and decoded.
    assert %{entries: [with_settings]} =
             Store.list_task_archives(store, "t-roster", limit: 1, include_settings: true)

    assert with_settings["llm_settings"] == %{"model_id" => "deepseek-chat"}
    assert with_settings["usage"] == %{"input_tokens" => 2}
    # The RETIRED `foreign_repos` column is unmapped: not even the widest
    # projection carries the key (nothing selects, writes or reads it).
    refute Map.has_key?(with_settings, "foreign_repos")

    # …and the default roster carries neither settings key.
    assert %{entries: [lean]} = Store.list_task_archives(store, "t-roster", limit: 1)
    refute Map.has_key?(lean, "llm_settings")
    refute Map.has_key?(lean, "agent_settings")
    refute Map.has_key?(lean, "foreign_repos")
    assert lean["usage"] == %{"input_tokens" => 2}
  end

  # The `store \\ __MODULE__` defaults generate arity-1 forms, so a caller can
  # write `Store.select_tasks_page(opts)` / `Store.get_task_lite(id)` against the
  # default store exactly like the neighbouring reads.
  test "the documented default-store arities exist" do
    # `function_exported?/3` does NOT load the module, so load it explicitly
    # (this module is `async: true`: nothing else guarantees the load happened).
    Code.ensure_loaded!(Store)

    assert function_exported?(Store, :select_tasks_page, 1)
    assert function_exported?(Store, :select_tasks_page, 2)
    assert function_exported?(Store, :get_task_lite, 1)
    assert function_exported?(Store, :get_task_lite, 2)
    assert function_exported?(Store, :put_task_archive, 1)
    assert function_exported?(Store, :put_task_archive, 2)
    assert function_exported?(Store, :list_task_archives, 1)
    assert function_exported?(Store, :list_task_archives, 2)
    assert function_exported?(Store, :list_task_archives, 3)
    assert function_exported?(Store, :get_agent_archive, 2)
    assert function_exported?(Store, :get_agent_archive, 3)
    assert function_exported?(Store, :delete_task_archives, 1)
    assert function_exported?(Store, :delete_task_archives, 2)
  end
end
