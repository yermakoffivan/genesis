defmodule EvoGit.Store.Operations.WorkspaceLinksTest do
  @moduledoc """
  Tests for `EvoGit.Store.Operations.WorkspaceLinks` — the ONLY writer of
  `tasks.linked_workspace_point` (migration 13), the purely ANNOTATIVE
  task → workspace link.

  Pinned contracts:

    * `link_tasks_to_workspaces/2` annotates every task of an OS
      `project_path` whose annotation is still NULL and that is NOT already
      workspace-scoped (`opts` carries no `$.workspace_point` and no
      `$.vct_point` under `vct:///workspaces/%`); it never touches `opts`,
      `project_path` or `updated_at`, and a re-run reports `0`;
    * totality — a non-`{binary, binary}` pair is SKIPPED (never an error), and
      an empty or non-list argument answers `{:ok, 0}`;
    * the annotation is the THIRD arm of the `vct:` project-path filter
      (`EvoGit.Store.Operations.Filters.where_project_path/2`), so a linked
      LEGACY task appears in `select_tasks_page/2`,
      `safe_select_paginated_tasks/2` and `select_tasks_summary_by_path/5` for
      its workspace point — and not before it is linked;
    * `relink_workspace_point/3` re-annotates the column and rewrites the three
      stored JSON point references ONLY where the stored value is exactly the
      old point (no key is invented, no other value changes), reporting
      `%{linked: n, rewritten: m}` and zeros on a second run;
    * `count_tasks_linked_to/2` is a `COUNT(*)` on the annotation column;
    * the 19-key summary projection carries the RAW annotation for a linked row
      and `nil` for an unlinked one;
    * `put_task/2` — the reason the column is excluded from its conflict
      replacement — preserves an existing annotation across consecutive puts
      INCLUDING a status change and a `finished_at` write, while a genuinely
      NEW row still starts NULL.

  Every test boots its own UNNAMED dynamic repo on a unique tmp SQLite file
  seeded from `EvoGit.TestSupport.StoreTemplate` (the `operations/` suite
  pattern), so `async: true` is safe and the migration DDL is paid once per
  BEAM.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Repo
  alias EvoGit.Store
  alias EvoGit.Store.Boot
  alias EvoGit.Store.Operations.Pages
  alias EvoGit.Store.Operations.Summaries
  alias EvoGit.Store.Operations.Tasks
  alias EvoGit.Store.Operations.WorkspaceLinks, as: Ops
  alias EvoGit.Store.RepoScope
  alias EvoGit.TaskInfo
  alias EvoGit.TestSupport.StoreTemplate

  @base_started ~U[2026-01-01 00:00:00.000Z]
  @workspace_point "vct:///workspaces/first"
  @other_point "vct:///workspaces/other"

  # ONE schema-complete template per BEAM; each test copies it and boots its
  # OWN database file from the copy.
  setup_all do
    {:ok, %{copy_db: StoreTemplate.new!()}}
  end

  setup %{copy_db: copy_db} do
    Process.put(:store_template_copy, copy_db)
    :ok
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  # A unique-per-call database file, then an unnamed dynamic repo. The name
  # embeds the OS pid + wall-clock ms on top of the per-BEAM counter so a
  # PREVIOUS run's stale tmp file can never be adopted.
  defp start_repo!(tag) do
    path =
      Path.join(
        System.tmp_dir!(),
        "evogit_workspace_links_#{tag}_#{System.pid()}_#{System.system_time(:millisecond)}_" <>
          "#{System.unique_integer([:positive, :monotonic])}_#{inspect(self())}.sqlite"
      )

    Process.get(:store_template_copy).(path)
    {:ok, pid} = Boot.start_dynamic(path)
    Process.unlink(pid)

    on_exit(fn ->
      if Process.alive?(pid), do: :ok = Boot.stop(pid), else: :ok
      File.rm(path)
      File.rm(path <> "-wal")
      File.rm(path <> "-shm")
    end)

    pid
  end

  # A completed task whose `project_path` is DERIVED from `opts[:path]` (the
  # Codec denormalization), so `opts` and the column agree exactly like a real
  # legacy row.
  defp new_task(id, opts, overrides \\ []) do
    base = [
      id: id,
      type: :evolve,
      status: :completed,
      opts: opts,
      started_at: @base_started,
      finished_at: DateTime.add(@base_started, 60, :second),
      logs: [],
      result: nil,
      agent_count: 1,
      model_id: "test-model"
    ]

    struct!(TaskInfo, Keyword.merge(base, overrides))
  end

  defp put_task!(repo, %TaskInfo{} = task) do
    :ok = Tasks.put_task(repo, task)
    task
  end

  # The raw stored row — no Codec, no TaskInfo, so the assertion is about the
  # BYTES on disk.
  defp raw_task(repo, id) do
    [row] =
      RepoScope.with_repo(repo, fn ->
        Repo.query!(
          "SELECT linked_workspace_point, opts, project_path, updated_at, status, finished_at " <>
            "FROM tasks WHERE id = ?",
          [id]
        ).rows
      end)

    # A tuple, so callers can pattern-match the SIX stored values positionally.
    List.to_tuple(row)
  end

  defp raw_opts(repo, id) do
    {_point, opts, _path, _updated_at, _status, _finished_at} = raw_task(repo, id)
    opts
  end

  defp decoded_opts(repo, id), do: Jason.decode!(raw_opts(repo, id))

  # Writes the annotation DIRECTLY (the operation's own statement) for fixtures
  # whose `opts` already carry a workspace key — `link_tasks_to_workspaces/2`
  # deliberately refuses to annotate those.
  defp set_annotation!(repo, id, point) do
    RepoScope.with_repo(repo, fn ->
      {:ok, _result} =
        Repo.query("UPDATE tasks SET linked_workspace_point = ? WHERE id = ?", [point, id])
    end)

    :ok
  end

  # The ids a lightweight page answers, in page order.
  defp page_ids(repo, filters) do
    %{rows: rows} = Pages.select_tasks_page(repo, filters: filters, limit: 50, offset: 0)
    Enum.map(rows, & &1.id)
  end

  # ── link_tasks_to_workspaces/2 — annotation only ──────────────────────────

  describe "link_tasks_to_workspaces/2" do
    test "annotates a legacy project task without touching opts/path/updated_at" do
      repo = start_repo!(:annotate)
      put_task!(repo, new_task("legacy-1", path: "/os/legacy", objective: "legacy objective"))

      before_ = raw_task(repo, "legacy-1")
      assert {nil, _opts, "/os/legacy", _updated_at, "completed", _finished_at} = before_

      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, [{"/os/legacy", @workspace_point}])

      assert {@workspace_point, _opts, "/os/legacy", _updated_at, "completed", _finished_at} =
               after_ = raw_task(repo, "legacy-1")

      # `opts`, `project_path` and `updated_at` are BYTE-identical: a link is an
      # annotation, not a task update.
      assert {elem(after_, 1), elem(after_, 2), elem(after_, 3), elem(after_, 4), elem(after_, 5)} ==
               {elem(before_, 1), elem(before_, 2), elem(before_, 3), elem(before_, 4),
                elem(before_, 5)}

      # A re-run fills nothing and reports 0 (idempotent).
      assert {:ok, 0} = Ops.link_tasks_to_workspaces(repo, [{"/os/legacy", @workspace_point}])
      assert elem(raw_task(repo, "legacy-1"), 0) == @workspace_point
    end

    test "never links a task that is ALREADY workspace-scoped, but links a project point" do
      repo = start_repo!(:already_scoped)

      put_task!(
        repo,
        new_task("already-workspace-point",
          path: "/os/already-a",
          workspace_point: @other_point,
          objective: "workspace task"
        )
      )

      put_task!(
        repo,
        new_task("already-vct-point",
          path: "/os/already-b",
          vct_point: @other_point,
          objective: "admitting task"
        )
      )

      # A PROJECT point is not workspace-scoped: the guard only excludes
      # `vct:///workspaces/%`, so this legacy task IS linked.
      put_task!(
        repo,
        new_task("project-point",
          path: "/os/project",
          vct_point: "vct:///projects/alpha",
          objective: "project task"
        )
      )

      pairs = [
        {"/os/already-a", @workspace_point},
        {"/os/already-b", @workspace_point},
        {"/os/project", @workspace_point}
      ]

      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, pairs)

      # The two workspace-scoped rows keep a NULL annotation (a second,
      # contradictory source of truth is never created)…
      assert {nil, _, _, _, _, _} = raw_task(repo, "already-workspace-point")
      assert {nil, _, _, _, _, _} = raw_task(repo, "already-vct-point")

      # …and their `opts` are untouched.
      assert Jason.decode!(elem(raw_task(repo, "already-workspace-point"), 1))["workspace_point"] ==
               @other_point

      assert Jason.decode!(elem(raw_task(repo, "already-vct-point"), 1))["vct_point"] ==
               @other_point

      # The project-point task WAS linked.
      assert {point, _, _, _, _, _} = raw_task(repo, "project-point")
      assert point == @workspace_point
      assert Ops.count_tasks_linked_to(repo, @workspace_point) == 1
    end

    test "every task of the SAME OS path is annotated, and nothing else is" do
      repo = start_repo!(:same_path)

      for i <- 1..3 do
        put_task!(repo, new_task("same-#{i}", path: "/os/same", objective: "task #{i}"))
      end

      put_task!(repo, new_task("different", path: "/os/different", objective: "other"))

      assert {:ok, 3} = Ops.link_tasks_to_workspaces(repo, [{"/os/same", @workspace_point}])
      assert Ops.count_tasks_linked_to(repo, @workspace_point) == 3

      for i <- 1..3 do
        assert elem(raw_task(repo, "same-#{i}"), 0) == @workspace_point
      end

      assert {nil, _, _, _, _, _} = raw_task(repo, "different")
    end

    test "totality: malformed pairs are skipped and an empty/non-list input answers {:ok, 0}" do
      repo = start_repo!(:totality)
      put_task!(repo, new_task("totality-1", path: "/os/totality", objective: "obj"))

      # Not a `{binary, binary}` pair — skipped, never raised.
      dirty = [
        {"/os/totality", @workspace_point},
        nil,
        "not a pair",
        {:atom_path, @workspace_point},
        {"/os/totality", :atom_point},
        {"/os/totality", nil},
        ["/os/totality", @workspace_point]
      ]

      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, dirty)
      assert elem(raw_task(repo, "totality-1"), 0) == @workspace_point

      assert {:ok, 0} = Ops.link_tasks_to_workspaces(repo, [])
      assert {:ok, 0} = Ops.link_tasks_to_workspaces(repo, nil)
      assert {:ok, 0} = Ops.link_tasks_to_workspaces(repo, %{"path" => @workspace_point})

      # Nothing was annotated by the zero-reporting calls.
      assert Ops.count_tasks_linked_to(repo, @workspace_point) == 1
    end
  end

  # ── The filter arm: a linked legacy task joins its workspace point ────────

  describe "the vct: project-path filter" do
    setup do
      repo = start_repo!(:filter)
      put_task!(repo, new_task("legacy", path: "/os/legacy", objective: "legacy"))
      put_task!(repo, new_task("scoped", path: "/os/scoped", vct_point: @workspace_point))
      {:ok, %{repo: repo}}
    end

    test "does NOT match a legacy task before it is linked, and does after", %{repo: repo} do
      # BEFORE: the workspace point names only the task whose `opts` carries it.
      assert %{rows: [%{id: "scoped"}], total: 1} =
               Pages.select_tasks_page(repo, filters: [project_path: @workspace_point])

      assert {[scoped], 1} =
               Tasks.safe_select_paginated_tasks(repo,
                 filters: [project_path: @workspace_point],
                 limit: 50,
                 offset: 0
               )

      assert scoped.id == "scoped"

      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, [{"/os/legacy", @workspace_point}])

      # AFTER: both reads return the linked legacy task too, and the page's
      # window COUNT(*) agrees with the rows it serves.
      %{rows: rows, total: total} =
        Pages.select_tasks_page(repo, filters: [project_path: @workspace_point])

      assert Enum.sort(Enum.map(rows, & &1.id)) == ["legacy", "scoped"]
      assert total == length(rows)
      assert total == 2

      {legacy_rows, legacy_total} =
        Tasks.safe_select_paginated_tasks(repo,
          filters: [project_path: @workspace_point],
          limit: 50,
          offset: 0
        )

      assert Enum.sort(Enum.map(legacy_rows, & &1.id)) == ["legacy", "scoped"]
      assert legacy_total == 2

      # The summary read shares the SAME predicate.
      summaries =
        Summaries.select_tasks_summary_by_path(repo, @workspace_point, [], nil)

      assert Enum.sort(Enum.map(summaries, & &1.id)) == ["legacy", "scoped"]
    end

    test "an ordinary OS path filter is unchanged by the annotation", %{repo: repo} do
      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, [{"/os/legacy", @workspace_point}])

      # "/os/scoped" is the OS path of the OTHER task; the annotated row shares
      # no byte with it, so exact equality stays exact.
      assert page_ids(repo, project_path: "/os/scoped") == ["scoped"]
      assert page_ids(repo, project_path: "/os/legacy") == ["legacy"]
      assert page_ids(repo, project_path: @other_point) == []
    end
  end

  # ── relink_workspace_point/3 ─────────────────────────────────────────────

  describe "relink_workspace_point/3" do
    setup do
      repo = start_repo!(:relink)

      # Three stored spellings of the SAME point (the admission-written
      # `$.vct_point`, the workspace-run `$.workspace_point` and `$.workspace.point`
      # inside the workspace map) plus unrelated keys that must survive.
      put_task!(
        repo,
        new_task("all-keys",
          objective: "all keys",
          vct_point: @workspace_point,
          workspace_point: @workspace_point,
          workspace: %{"point" => @workspace_point, "slug" => "first"},
          model_selection: %{"provider" => "p", "model" => "m"}
        )
      )

      put_task!(repo, new_task("no-keys", objective: "no keys"))

      put_task!(
        repo,
        new_task("mixed",
          objective: "mixed",
          vct_point: @workspace_point,
          workspace_point: @other_point
        )
      )

      # The annotation is written DIRECTLY: `link_tasks_to_workspaces/2`
      # deliberately refuses a row whose `opts` already names a workspace, and
      # the relink operation must be exercised on the rows a slug change really
      # leaves behind.
      set_annotation!(repo, "all-keys", @workspace_point)
      set_annotation!(repo, "no-keys", @workspace_point)

      # A row that belongs to ANOTHER workspace but still carries the STALE
      # point in `opts`: its annotation is not this relink's business, its
      # reference still is.
      put_task!(repo, new_task("other", objective: "other", vct_point: @workspace_point))
      set_annotation!(repo, "other", @other_point)

      {:ok, %{repo: repo}}
    end

    test "rewrites the column and exactly the three stored point references", %{repo: repo} do
      before_no_keys = decoded_opts(repo, "no-keys")
      before_all_keys = decoded_opts(repo, "all-keys")
      before_no_keys_text = raw_opts(repo, "no-keys")

      assert {:ok, %{linked: 2, rewritten: 3}} =
               Ops.relink_workspace_point(repo, @workspace_point, "vct:///workspaces/renamed")

      new_point = "vct:///workspaces/renamed"

      # (a) the column: the two rows annotated with the OLD point moved, the
      # row annotated with another workspace did NOT.
      assert elem(raw_task(repo, "all-keys"), 0) == new_point
      assert elem(raw_task(repo, "no-keys"), 0) == new_point
      assert elem(raw_task(repo, "mixed"), 0) == nil
      assert elem(raw_task(repo, "other"), 0) == @other_point

      # (b) every stored reference to the old point is repaired, wherever it
      # sits — the stale slug no longer exists, so no row may keep naming it.
      after_all_keys = decoded_opts(repo, "all-keys")
      assert after_all_keys["vct_point"] == new_point
      assert after_all_keys["workspace_point"] == new_point
      assert after_all_keys["workspace"]["point"] == new_point

      # …while every OTHER key is byte-identical (including the sibling key
      # inside the rewrote workspace map).
      for {key, value} <- before_all_keys,
          key not in ["vct_point", "workspace_point", "workspace"] do
        assert after_all_keys[key] == value, "opts key #{inspect(key)} changed"
      end

      assert after_all_keys["workspace"]["slug"] == "first"
      assert after_all_keys["model_selection"] == %{"provider" => "p", "model" => "m"}

      # NO key is invented: a row whose `opts` had none of the three keys keeps
      # exactly the keys it had, and its JSON TEXT is byte-identical (not one
      # `json_set` touched it).
      after_no_keys = decoded_opts(repo, "no-keys")
      assert after_no_keys == before_no_keys
      assert Map.keys(after_no_keys) == ["objective"]
      assert raw_opts(repo, "no-keys") == before_no_keys_text

      # A key holding a DIFFERENT point is never rewritten.
      assert decoded_opts(repo, "mixed")["workspace_point"] == @other_point
      assert decoded_opts(repo, "mixed")["vct_point"] == new_point
      assert decoded_opts(repo, "other")["vct_point"] == new_point
    end

    test "is idempotent: a second run reports zeros and changes nothing", %{repo: repo} do
      new_point = "vct:///workspaces/renamed"

      assert {:ok, %{linked: 2, rewritten: 3}} =
               Ops.relink_workspace_point(repo, @workspace_point, new_point)

      snapshot = for id <- ["all-keys", "no-keys", "mixed", "other"], do: raw_task(repo, id)

      assert {:ok, %{linked: 0, rewritten: 0}} =
               Ops.relink_workspace_point(repo, @workspace_point, new_point)

      assert for(id <- ["all-keys", "no-keys", "mixed", "other"], do: raw_task(repo, id)) ==
               snapshot
    end

    test "non-binary arguments and an unchanged point answer zeros without touching the table",
         %{repo: repo} do
      snapshot = for id <- ["all-keys", "no-keys", "mixed", "other"], do: raw_task(repo, id)

      assert {:ok, %{linked: 0, rewritten: 0}} =
               Ops.relink_workspace_point(repo, nil, @other_point)

      assert {:ok, %{linked: 0, rewritten: 0}} =
               Ops.relink_workspace_point(repo, @workspace_point, :atom)

      assert {:ok, %{linked: 0, rewritten: 0}} =
               Ops.relink_workspace_point(repo, @workspace_point, @workspace_point)

      assert for(id <- ["all-keys", "no-keys", "mixed", "other"], do: raw_task(repo, id)) ==
               snapshot
    end
  end

  # ── Summary projection ───────────────────────────────────────────────────

  describe "the 19-key summary projection" do
    setup do
      repo = start_repo!(:summary)
      put_task!(repo, new_task("linked", path: "/os/linked", objective: "linked"))
      put_task!(repo, new_task("unlinked", path: "/os/unlinked", objective: "unlinked"))
      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, [{"/os/linked", @workspace_point}])
      {:ok, %{repo: repo}}
    end

    test "carries the raw annotation for a linked row and nil for an unlinked one",
         %{repo: repo} do
      summaries = Summaries.select_tasks_summary(repo, [], nil)
      by_id = Map.new(summaries, &{&1.id, &1})

      assert by_id["linked"].linked_workspace_point == @workspace_point
      assert by_id["unlinked"].linked_workspace_point == nil

      # Every row carries the key, linked or not.
      for summary <- summaries do
        assert Map.has_key?(summary, :linked_workspace_point)
      end
    end

    test "select_tasks_summary_by_path/5 reaches the annotation", %{repo: repo} do
      assert [%{id: "linked", linked_workspace_point: @workspace_point}] =
               Summaries.select_tasks_summary_by_path(repo, @workspace_point, [], nil)
    end

    test "select_tasks_changed_since/2 carries the annotation too", %{repo: repo} do
      changed = Summaries.select_tasks_changed_since(repo, "1970-01-01T00:00:00.000Z")
      by_id = Map.new(changed, &{&1.id, &1})

      assert by_id["linked"].linked_workspace_point == @workspace_point
      assert by_id["unlinked"].linked_workspace_point == nil
    end
  end

  # ── put_task/2 never destroys the annotation ─────────────────────────────

  describe "put_task/2 and the annotation" do
    test "preserves the annotation across a status change and a finished_at write" do
      repo = start_repo!(:put_task)

      task =
        new_task("put-1", [path: "/os/put", objective: "put objective"],
          status: :pending,
          finished_at: nil
        )

      put_task!(repo, task)

      # A genuinely NEW row starts NULL.
      assert {nil, _, _, _, "pending", nil} = raw_task(repo, "put-1")

      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, [{"/os/put", @workspace_point}])
      assert elem(raw_task(repo, "put-1"), 0) == @workspace_point

      # 1. A STATUS change (:pending → :running), the write path the scheduler
      # hammers — the annotation must survive it.
      put_task!(repo, %{task | status: :running})
      assert {point, _, _, _, "running", nil} = raw_task(repo, "put-1")
      assert point == @workspace_point

      # 2. A `finished_at` write with the row completing.
      finished_at = DateTime.add(@base_started, 120, :second)
      put_task!(repo, %{task | status: :completed, finished_at: finished_at})
      assert {point, _, _, _, "completed", finished} = raw_task(repo, "put-1")
      assert point == @workspace_point
      assert finished == "2026-01-01T00:02:00.000Z"

      # 3. An ordinary re-put of the SAME struct, again and again.
      put_task!(repo, %{task | status: :completed, finished_at: finished_at})
      put_task!(repo, %{task | status: :completed, finished_at: finished_at})
      assert elem(raw_task(repo, "put-1"), 0) == @workspace_point
    end

    test "the annotation is not a task fact: it never round-trips through get_task/2" do
      repo = start_repo!(:not_a_fact)
      put_task!(repo, new_task("fact-1", path: "/os/fact", objective: "fact"))
      assert {:ok, 1} = Ops.link_tasks_to_workspaces(repo, [{"/os/fact", @workspace_point}])

      # `%TaskInfo{}` has no field for it, so reading the task back and putting
      # it again cannot carry a value: the stored annotation survives on the
      # column and appears nowhere in the struct.
      task = Tasks.get_task(repo, "fact-1")
      refute Map.has_key?(task, :linked_workspace_point)
      put_task!(repo, task)
      assert elem(raw_task(repo, "fact-1"), 0) == @workspace_point
    end
  end

  # ── The facade handlers ──────────────────────────────────────────────────

  describe "the EvoGit.Store facade" do
    test "wires link_tasks_to_workspaces/2, count_tasks_linked_to/2 and relink_workspace_point/3" do
      path =
        Path.join(
          System.tmp_dir!(),
          "evogit_workspace_links_facade_#{System.pid()}_#{System.system_time(:millisecond)}_" <>
            "#{System.unique_integer([:positive, :monotonic])}_#{inspect(self())}.sqlite"
        )

      Process.get(:store_template_copy).(path)
      name = :"workspace_links_facade_#{System.unique_integer([:positive])}"

      on_exit(fn ->
        File.rm(path)
        File.rm(path <> "-wal")
        File.rm(path <> "-shm")
      end)

      start_supervised!(Supervisor.child_spec({Store, data_dir: path, name: name}, id: name))

      :ok = Store.put_task(name, new_task("facade-1", path: "/os/facade", objective: "facade"))

      assert {:ok, 1} = Store.link_tasks_to_workspaces(name, [{"/os/facade", @workspace_point}])
      assert Store.count_tasks_linked_to(name, @workspace_point) == 1

      assert {:ok, %{linked: 1, rewritten: 0}} =
               Store.relink_workspace_point(name, @workspace_point, @other_point)

      assert Store.count_tasks_linked_to(name, @workspace_point) == 0
      assert Store.count_tasks_linked_to(name, @other_point) == 1

      # The count read is total: a non-binary argument answers 0.
      assert Store.count_tasks_linked_to(name, nil) == 0
    end
  end
end
