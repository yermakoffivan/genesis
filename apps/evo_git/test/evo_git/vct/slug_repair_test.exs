defmodule EvoGit.VCTSlugRepairTest do
  @moduledoc """
  Isolated-instance tests for `EvoGit.VCT.change_workspace_slug/2` and its
  internal handler `EvoGit.VCT.SlugRepair`.

  A workspace IS its point (`vct:///workspaces/<slug>`), so the slug is the
  `vct_links.point` PRIMARY KEY. Every case here proves ONE of the repair
  guarantees: the row keeps every attribute except the point, persisted task
  references are repointed, a refusal never touches the table, the physical
  tree follows, and a BACKFILL-derived row (the reason the repair exists) is
  fixable.

  Each case starts its OWN `EvoGit.Store` + `EvoGit.VCT` + `Phoenix.PubSub`
  stack through `EvoGit.VCTTest.Helpers`, so the app-global singletons are never
  touched and the module is `async: true`.
  """

  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.TaskInfo
  alias EvoGit.VCT
  alias EvoGit.VCT.Link

  @moduletag :tmp_dir

  describe "attribute preservation" do
    test "changes ONLY the point, keeping name, description, members and last_opened_at",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")

      assert {:ok, %Link{} = workspace} =
               VCT.create_workspace(
                 "Group",
                 "docs",
                 [
                   %{"path" => a},
                   %{"point" => app_b.point},
                   %{"point" => "vct:///projects/ghost"}
                 ],
                 slug: "old-group"
               )

      assert {:ok, entry} = VCT.change_workspace_slug(workspace.point, "new-group")

      # The reply is the flat entry of the REPAIRED workspace.
      assert entry.point == "vct:///workspaces/new-group"
      assert entry.slug == "new-group"
      assert entry.name == "Group"
      assert entry.description == "docs"
      assert entry.path == Path.join([stack.vct_dir, "workspaces", "new-group"])

      assert entry.members == [
               %{id: "app-a", role: "primary", name: "app-a", path: a, point: app_a.point},
               %{id: "app-b", role: "member", name: "app-b", path: b, point: app_b.point}
             ]

      assert entry.missing == [
               %{
                 "id" => "ghost",
                 "role" => "member",
                 "point" => "vct:///projects/ghost",
                 "path" => nil
               }
             ]

      assert entry.nested == []

      # The STORED row is the SAME struct with only `point` replaced: members
      # keep their ids, order and positional role, and `last_opened_at` is not
      # churned.
      assert [%Link{} = stored] = VCT.workspaces()

      assert %{
               stored
               | point: workspace.point,
                 last_opened_at: workspace.last_opened_at
             } == workspace

      assert stored.point == "vct:///workspaces/new-group"
      assert stored.last_opened_at == workspace.last_opened_at
      assert stored.members == workspace.members
    end
  end

  describe "persisted task references" do
    test "repoints linked_workspace_point and the three opts point keys, nothing else",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} =
               VCT.create_workspace("Group", nil, [%{"path" => a}], slug: "old-slug")

      old_point = workspace.point
      new_point = "vct:///workspaces/new-slug"

      workspace_opts = [
        path: a,
        objective: "keep me",
        vct_point: old_point,
        workspace_point: old_point,
        workspace: %{
          "point" => old_point,
          "slug" => "old-slug",
          "name" => "Group",
          "members" => []
        }
      ]

      :ok = seed_task(stack, "task-linked", workspace_opts, old_point)

      # A LEGACY task with NONE of the three point keys: `relink` must not
      # invent a key, so its `opts` cell stays byte-identical.
      :ok = seed_task(stack, "task-plain", [path: a, objective: "plain"], nil)
      plain_before = raw_opts!(stack, "task-plain")

      assert {:ok, entry} = VCT.change_workspace_slug(workspace.point, "new-slug")
      assert entry.point == new_point

      {opts_text, linked} = raw_row!(stack, "task-linked")
      assert linked == new_point

      assert Jason.decode!(opts_text) == %{
               "path" => a,
               "objective" => "keep me",
               "vct_point" => new_point,
               "workspace_point" => new_point,
               "workspace" => %{
                 "point" => new_point,
                 "slug" => "old-slug",
                 "name" => "Group",
                 "members" => []
               }
             }

      assert raw_opts!(stack, "task-plain") == plain_before
    end
  end

  describe "refusals" do
    test "an occupied slug is :slug_taken and the table is unchanged", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")

      assert {:ok, first} = VCT.create_workspace("One", nil, [%{"path" => a}], slug: "one")
      assert {:ok, _second} = VCT.create_workspace("Two", nil, [%{"path" => b}], slug: "two")

      before = VCT.workspaces()

      assert {:error, :slug_taken} = VCT.change_workspace_slug(first.point, "two")
      assert VCT.workspaces() == before
    end

    test "a project link, an unknown key and a reserved point are refused", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {:ok, project} = VCT.link(a)

      assert {:error, :not_a_workspace} =
               VCT.change_workspace_slug(project.point, "repaired")

      assert {:error, :not_found} = VCT.change_workspace_slug("ghost", "repaired")

      assert {:error, :not_found} =
               VCT.change_workspace_slug("vct:///workspaces/ghost", "repaired")

      # A RESERVED point (a system link outside both namespaces) is never a
      # repairable workspace: with no row it is simply unknown.
      assert {:error, :not_found} =
               VCT.change_workspace_slug("vct:///genesis-source", "repaired")

      # Nothing was created or renamed by any of the refusals.
      assert VCT.workspaces() == []
    end

    test "an invalid new slug is :invalid_slug and the table is unchanged", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => a}], slug: "old")

      before = VCT.workspaces()

      # Not a single canonical segment: whitespace, blank, a separator, a
      # relative path and a non-binary are all refused.
      for bad <- ["bad slug", "", "   ", "a/b", "..", 123, nil, :slug] do
        assert {:error, :invalid_slug} = VCT.change_workspace_slug(workspace.point, bad)
      end

      assert VCT.workspaces() == before
    end

    test "the same slug is a NO-OP: no write, no broadcast, no timestamp churn",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} =
               VCT.create_workspace("Group", nil, [%{"path" => a}], slug: "group")

      rows_before = EvoGit.Store.list_vct_links(stack.store)
      :ok = Phoenix.PubSub.subscribe(stack.pubsub, "vct")

      # Both spellings of the same request (the point and the bare slug).
      assert {:ok, from_point} = VCT.change_workspace_slug(workspace.point, "group")
      assert {:ok, from_name} = VCT.change_workspace_slug("group", "group")

      assert from_point.point == workspace.point
      assert from_name.point == workspace.point
      refute_receive {:vct_updated, _node}, 100
      assert EvoGit.Store.list_vct_links(stack.store) == rows_before

      assert [%Link{last_opened_at: stored_at}] = VCT.workspaces()
      assert stored_at == workspace.last_opened_at
    end
  end

  describe "materialization" do
    test "removes the old workspace directory and materializes the new one", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} =
               VCT.create_workspace("Group", nil, [%{"path" => a}], slug: "old-slug")

      old_dir = Path.join([stack.vct_dir, "workspaces", "old-slug"])
      new_dir = Path.join([stack.vct_dir, "workspaces", "new-slug"])

      assert File.dir?(old_dir)
      assert {:ok, old_target} = File.read_link(Path.join(old_dir, "app-a"))
      assert Path.expand(old_target, old_dir) == a

      assert {:ok, _entry} = VCT.change_workspace_slug(workspace.point, "new-slug")

      # `File.exists?/1` follows symlinks, so the REMOVED directory is checked
      # with `lstat/1`.
      assert File.lstat(old_dir) == {:error, :enoent}
      assert File.dir?(new_dir)

      assert {:ok, target} = File.read_link(Path.join(new_dir, "app-a"))
      assert Path.expand(target, new_dir) == a
    end
  end

  describe "backfill repair" do
    test "a workspace minted by the boot backfill can be repointed", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      path = dir!(Path.join(tmp, "app-a"))

      # A legacy PROJECT link with no workspace yet: the next boot wraps it.
      assert {:ok, project} = VCT.link(path)
      assert VCT.workspaces() == []

      restart_vct!(stack)

      assert [%Link{point: "vct:///workspaces/app-a", members: members}] = VCT.workspaces()

      assert [%{"id" => "app-a", "role" => "primary"}] =
               Enum.map(members, &Map.take(&1, ["id", "role"]))

      # The user's fix path: the backfilled slug is repaired, the membership is
      # untouched.
      assert {:ok, entry} = VCT.change_workspace_slug("vct:///workspaces/app-a", "repaired-a")
      assert entry.point == "vct:///workspaces/repaired-a"
      assert entry.slug == "repaired-a"
      assert Enum.map(entry.members, &{&1.id, &1.role}) == [{"app-a", "primary"}]

      assert [%Link{point: "vct:///workspaces/repaired-a"}] = VCT.workspaces()

      # The project link itself is untouched: only the workspace point moved.
      assert {:ok, %Link{point: project_point}} = VCT.resolve(project.point)
      assert project_point == project.point
    end
  end

  ## Helpers

  # Creates a MEMBER repository under the test's tmp dir AND registers it as a
  # project link, so a member ref naming either its point or its OS path
  # RESOLVES.
  defp member_repo!(tmp, name) do
    path = dir!(Path.join(tmp, name))
    {:ok, link} = VCT.link(path)
    {path, link}
  end

  # Persists ONE task row through the public store boundary, then annotates it
  # with a workspace point exactly like `link_tasks_to_workspaces/2` would (the
  # annotation column is not a `TaskInfo` field, so it is written directly).
  defp seed_task(stack, id, opts, linked_point) do
    :ok =
      EvoGit.Store.put_task(stack.store, %TaskInfo{
        id: id,
        type: :evolve,
        status: :completed,
        project_path: hd(Keyword.get_values(opts, :path)),
        opts: opts,
        started_at: DateTime.utc_now(),
        finished_at: DateTime.utc_now()
      })

    if is_binary(linked_point) do
      _result =
        run_sql!(stack, "UPDATE tasks SET linked_workspace_point = ? WHERE id = ?", [
          linked_point,
          id
        ])
    end

    :ok
  end

  defp raw_row!(stack, id) do
    %{rows: [[opts, linked]]} =
      run_sql!(stack, "SELECT opts, linked_workspace_point FROM tasks WHERE id = ?", [id])

    {opts, linked}
  end

  defp raw_opts!(stack, id) do
    {opts, _linked} = raw_row!(stack, id)
    opts
  end

  defp run_sql!(stack, statement, params) do
    repo = :sys.get_state(stack.store).repo

    EvoGit.Store.RepoScope.with_repo(repo, fn ->
      {:ok, result} = EvoGit.Repo.query(statement, params)
      result
    end)
  end

  # Restarts the stack's VCT so its read cache reloads from the store (and the
  # boot backfill runs again).
  defp restart_vct!(stack) do
    :ok = stop_supervised(stack.name)

    pid =
      start_supervised!(
        {EvoGit.VCT,
         name: stack.name, data_dir: stack.data_dir, store: stack.store, pubsub: stack.pubsub},
        id: stack.name
      )

    Process.put(:evogit_vct_server, stack.name)
    pid
  end
end
