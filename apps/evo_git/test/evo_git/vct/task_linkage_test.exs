defmodule EvoGit.VCT.TaskLinkageTest do
  @moduledoc """
  Exercises `EvoGit.VCT.TaskLinkage` — the BOOT linkage that annotates legacy
  project TASKS with the single-member workspace the backfill created for their
  repository (`tasks.linked_workspace_point`).

  The annotation is PURELY DESCRIPTIVE: `opts`, `project_path` and `updated_at`
  are never written, so a linked task keeps running exactly where it ran before.
  The planning rules are pinned directly on hand-built `%EvoGit.VCT.Link{}`
  lists, while the boot behaviour runs through the REAL `EvoGit.VCT.init/1` — an
  isolated `EvoGit.Store` on a byte copy of the schema-complete template, a
  table and task rows seeded BEFORE the server starts, and an isolated PubSub
  instance — so the assertion is about what BOOT does, never a manual post-boot
  call.
  """

  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.Repo
  alias EvoGit.Store
  alias EvoGit.Store.RepoScope
  alias EvoGit.TaskInfo
  alias EvoGit.VCT
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.TaskLinkage

  @moduletag :tmp_dir

  setup_all do
    {:ok, %{copy_db: EvoGit.TestSupport.StoreTemplate.new!()}}
  end

  defp unique, do: System.unique_integer([:positive])

  defp project(segment, path) do
    %Link{point: "vct:///projects/" <> segment, path: path, name: segment, kind: "git"}
  end

  defp workspace(slug, members) do
    %Link{
      point: "vct:///workspaces/" <> slug,
      path: nil,
      name: slug,
      kind: "workspace",
      members: members
    }
  end

  defp member(id, point, path) do
    %{"id" => id, "role" => "primary", "point" => point, "path" => path}
  end

  # A persisted link row, in the STRING-KEYED shape `Store.save_vct_links/2`
  # takes and `EvoGit.VCT.Links.load_table/1` decodes.
  defp project_row(segment, path) do
    %{
      "point" => "vct:///projects/" <> segment,
      "path" => path,
      "name" => segment,
      "kind" => "git",
      "last_opened_at" => nil,
      "members" => [],
      "description" => nil
    }
  end

  defp task(id, path, opts \\ nil) do
    %TaskInfo{
      id: id,
      type: :evolve,
      status: :completed,
      opts: opts || [path: path, objective: "legacy task #{id}"],
      project_path: path,
      started_at: ~U[2026-01-01 00:00:00Z],
      finished_at: ~U[2026-01-01 00:05:00Z]
    }
  end

  # An isolated Store (plus its PubSub) over a copy of the schema template with
  # the link table AND the task rows seeded — but NO `EvoGit.VCT` yet, so a test
  # can snapshot the pre-boot cells.
  defp seed!(tmp_dir, copy_db, rows, tasks) do
    seed = unique()
    root = Path.join(tmp_dir, "boot-#{seed}")
    File.mkdir_p!(root)
    sqlite_path = Path.join(root, "tasks.sqlite")
    copy_db.(sqlite_path)

    store = :"evogit_task_linkage_store_#{seed}"
    pubsub = :"evogit_task_linkage_pubsub_#{seed}"
    data_dir = Path.join(root, "data")

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({Phoenix.PubSub, name: pubsub}, id: pubsub)
    )

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({EvoGit.Store, data_dir: sqlite_path, name: store}, id: store)
    )

    :ok = Store.save_vct_links(store, rows)
    for row <- tasks, do: :ok = Store.put_task(store, row)

    %{
      store: store,
      pubsub: pubsub,
      data_dir: data_dir,
      vct_dir: Path.join(data_dir, "vct")
    }
  end

  defp seed_and_boot!(tmp_dir, copy_db, rows, tasks) do
    tmp_dir |> seed!(copy_db, rows, tasks) |> boot_vct!()
  end

  # ONE REAL boot of `EvoGit.VCT` over an already-seeded store: `init/1` is what
  # backfills, persists and links, never a manual post-boot call. A second call
  # on the SAME stack is the second-boot case.
  defp boot_vct!(stack) do
    name = :"evogit_task_linkage_vct_#{unique()}"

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

  # The RAW stored cells: "byte-identical" is asserted on these, not on a
  # decoded round trip.
  defp raw_fields(store, task_id) do
    repo = Store.__repo_pid__(store)

    [[opts, project_path, linked, updated_at]] =
      RepoScope.with_repo(repo, fn ->
        Repo.query!(
          "SELECT opts, project_path, linked_workspace_point, updated_at FROM tasks WHERE id = ?",
          [task_id]
        ).rows
      end)

    %{opts: opts, project_path: project_path, linked: linked, updated_at: updated_at}
  end

  describe "link_all/2 planning" do
    test "pairs a project link with the workspace naming its path", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/link-plan"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("planned", repo)])

      links = [
        project("link-plan", repo),
        workspace("link-plan", [member("link-plan", "vct:///projects/link-plan", repo)])
      ]

      assert {:ok, 1} = TaskLinkage.link_all(links, stack.store)
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/link-plan") == 1

      # The SAME table again fills nothing: the annotation is only ever NULL → set.
      assert {:ok, 0} = TaskLinkage.link_all(links, stack.store)
    end

    test "a point-only member resolves through the link it names", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/point-only"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("point-only-task", repo)])

      # The member ref carries NO path, so coverage comes from the link its point
      # resolves to — and the SQL value stays the PROJECT link's stored path.
      links = [
        project("point-only", repo),
        workspace("point-only", [member("point-only", "vct:///projects/point-only", nil)])
      ]

      assert {:ok, 1} = TaskLinkage.link_all(links, stack.store)
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/point-only") == 1

      assert %{linked: "vct:///workspaces/point-only"} =
               raw_fields(stack.store, "point-only-task")
    end

    test "the FIRST workspace naming a path wins", %{tmp_dir: tmp_dir, copy_db: copy_db} do
      repo = dir!(Path.join(tmp_dir, "repos/first-wins"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("first-wins-task", repo)])

      links = [
        workspace("first", [member("first-wins", "vct:///projects/first-wins", repo)]),
        workspace("second", [member("first-wins", "vct:///projects/first-wins", repo)]),
        project("first-wins", repo)
      ]

      assert {:ok, 1} = TaskLinkage.link_all(links, stack.store)
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/first") == 1
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/second") == 0
    end

    test "a task on a workspace MEMBER path with no project link is linked", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/member-only"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("member-only-task", repo)])

      # NO project link at all: the workspace member path is the only source, so
      # this pins the MEMBER pass (a hand-built workspace / a member by path).
      links = [workspace("member-only", [member("member-only", nil, repo)])]

      assert {:ok, 1} = TaskLinkage.link_all(links, stack.store)
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/member-only") == 1

      assert %{linked: "vct:///workspaces/member-only"} =
               raw_fields(stack.store, "member-only-task")

      # Idempotence is unchanged: the SAME table again fills nothing.
      assert {:ok, 0} = TaskLinkage.link_all(links, stack.store)
    end

    test "a point-only member ref resolved through the link it names counts", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/resolved-member"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("resolved-member-task", repo)])

      # A RESERVED git link (not a project link, so the PROJECT pass cannot see
      # it): the member carries NO `"path"`, so its OS path comes from resolving
      # its `"point"` — the member pass alone must produce the pair.
      target = %Link{
        point: "vct:///genesis-source",
        path: repo,
        name: "genesis-source",
        kind: "git"
      }

      links = [target, workspace("resolved", [member("genesis-source", target.point, nil)])]

      assert {:ok, 1} = TaskLinkage.link_all(links, stack.store)
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/resolved") == 1

      assert %{linked: "vct:///workspaces/resolved"} =
               raw_fields(stack.store, "resolved-member-task")
    end

    test "two workspaces sharing one member path keep the FIRST, one pair", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/shared-member"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("shared-member-task", repo)])

      links = [
        workspace("shared-first", [member("shared", nil, repo)]),
        workspace("shared-second", [member("shared", nil, repo)])
      ]

      assert {:ok, 1} = TaskLinkage.link_all(links, stack.store)
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/shared-first") == 1
      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/shared-second") == 0
    end

    test "a non-list table, or one with no matching workspace, plans nothing", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/uncovered"))
      stack = seed_and_boot!(tmp_dir, copy_db, [], [task("uncovered-task", repo)])

      # No pair means NO store call: a DEAD store name proves the zero-write path.
      assert {:ok, 0} = TaskLinkage.link_all(:nonsense, :evogit_no_such_store)
      assert {:ok, 0} = TaskLinkage.link_all([project("uncovered", repo)], :evogit_no_such_store)

      # A workspace whose ONLY member carries neither a path nor a point
      # resolves to no OS path, so it plans nothing either.
      assert {:ok, 0} =
               TaskLinkage.link_all(
                 [
                   project("uncovered", repo),
                   workspace("elsewhere", [member("elsewhere", nil, nil)])
                 ],
                 :evogit_no_such_store
               )

      assert %{linked: nil} = raw_fields(stack.store, "uncovered-task")
    end
  end

  describe "link_all_safe/2" do
    test "a dead store is logged and answered {:ok, 0}, never raised", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/dead-store"))
      _stack = seed_and_boot!(tmp_dir, copy_db, [], [])

      links = [
        project("dead-store", repo),
        workspace("dead-store", [member("dead-store", "vct:///projects/dead-store", repo)])
      ]

      # `GenServer.call/3` EXITS on an unregistered name; boot must absorb it.
      assert {:ok, 0} = TaskLinkage.link_all_safe(links, :evogit_no_such_store_at_all)
      assert {:ok, 0} = TaskLinkage.link_all_safe(nil, :evogit_no_such_store_at_all)
    end
  end

  describe "boot linkage" do
    test "annotates the legacy task of a backfilled project, changing NO execution fact",
         %{tmp_dir: tmp_dir, copy_db: copy_db} do
      repo = dir!(Path.join(tmp_dir, "repos/foobar"))

      stack = seed!(tmp_dir, copy_db, [project_row("foobar", repo)], [task("legacy", repo)])
      before_boot = raw_fields(stack.store, "legacy")
      assert before_boot.linked == nil

      stack = boot_vct!(stack)

      point = "vct:///workspaces/foobar"

      # The backfill created the workspace at boot…
      assert Enum.map(VCT.workspace_entries(), & &1.slug) == ["foobar"]
      # …and the task is annotated with it.
      assert Store.count_tasks_linked_to(stack.store, point) == 1

      after_boot = raw_fields(stack.store, "legacy")
      assert after_boot.linked == point
      # `opts`, `project_path` and `updated_at` are BYTE-IDENTICAL to pre-boot.
      assert after_boot.opts == before_boot.opts
      assert after_boot.project_path == before_boot.project_path
      assert after_boot.updated_at == before_boot.updated_at
      assert after_boot.project_path == repo

      # `opts` gained NO workspace key: the task stays an ordinary repo task.
      decoded = EvoGit.Store.get_task(stack.store, "legacy")
      assert decoded.project_path == repo
      opts_map = Map.new(decoded.opts)
      assert opts_map[:path] == repo

      for key <- [
            :workspace,
            :workspace_point,
            :vct_point,
            "workspace",
            "workspace_point",
            "vct_point"
          ] do
        refute Map.has_key?(opts_map, key), "opts unexpectedly carries #{inspect(key)}"
      end
    end

    test "a task whose project_path names no member stays NULL", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/linked-one"))
      other = dir!(Path.join(tmp_dir, "repos/somewhere-else"))

      stack =
        seed_and_boot!(tmp_dir, copy_db, [project_row("linked-one", repo)], [
          task("linked", repo),
          task("unrelated", other)
        ])

      assert Store.count_tasks_linked_to(stack.store, "vct:///workspaces/linked-one") == 1
      assert %{linked: "vct:///workspaces/linked-one"} = raw_fields(stack.store, "linked")
      assert %{linked: nil, project_path: ^other} = raw_fields(stack.store, "unrelated")
    end

    test "a task already workspace-scoped is never linked", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/scoped"))

      scoped_by_workspace_point =
        task("scoped-workspace-point", repo,
          path: repo,
          workspace_point: "vct:///workspaces/scoped"
        )

      scoped_by_vct_point =
        task("scoped-vct-point", repo, path: repo, vct_point: "vct:///workspaces/other")

      stack =
        seed_and_boot!(tmp_dir, copy_db, [project_row("scoped", repo)], [
          task("plain-legacy", repo),
          scoped_by_workspace_point,
          scoped_by_vct_point
        ])

      point = "vct:///workspaces/scoped"

      # ONLY the plain legacy row is annotated.
      assert Store.count_tasks_linked_to(stack.store, point) == 1
      assert %{linked: ^point} = raw_fields(stack.store, "plain-legacy")
      assert %{linked: nil} = raw_fields(stack.store, "scoped-workspace-point")
      assert %{linked: nil} = raw_fields(stack.store, "scoped-vct-point")

      # Their opts keep the workspace facts they were written with.
      scoped = EvoGit.Store.get_task(stack.store, "scoped-workspace-point")
      assert Map.new(scoped.opts)[:workspace_point] == "vct:///workspaces/scoped"
    end

    test "a SECOND boot links nothing new and persists no extra link row", %{
      tmp_dir: tmp_dir,
      copy_db: copy_db
    } do
      repo = dir!(Path.join(tmp_dir, "repos/idempotent"))

      first =
        seed_and_boot!(tmp_dir, copy_db, [project_row("idempotent", repo)], [task("legacy", repo)])

      point = "vct:///workspaces/idempotent"
      assert Store.count_tasks_linked_to(first.store, point) == 1
      rows_after_first_boot = Store.list_vct_links(first.store)
      fields_after_first_boot = raw_fields(first.store, "legacy")

      # A real second BOOT over the same store and data dir: same rows, same
      # annotation, no duplicate workspace, no rewritten task cell.
      second = boot_vct!(first)

      assert Store.list_vct_links(second.store) == rows_after_first_boot
      assert Store.count_tasks_linked_to(second.store, point) == 1
      assert Enum.map(VCT.workspace_entries(), & &1.slug) == ["idempotent"]
      assert raw_fields(second.store, "legacy") == fields_after_first_boot
    end
  end
end
