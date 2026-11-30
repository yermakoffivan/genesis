defmodule EvoGit.VCTWorkspaceTest do
  @moduledoc """
  Isolated-instance tests for the WORKSPACE half of the VCT GenServer surface:
  `create_workspace/2,3,4`, `workspaces/1`, `workspace_members/1`,
  `workspaces_for/1`, `workspace_point?/1`, the `:include_workspaces` listing
  option and the bare-name `forget/1` path.

  A workspace is an ORDERED list of at least one member ref, stored as
  `%{"id", "role", "point", "path"}` (first is the primary; the id derives from
  the member repository's DIRECTORY name and is stable for the membership), and
  its `vct:///workspaces/<slug>` slug is pinned at creation.

  Every case starts its OWN `EvoGit.Store` + `EvoGit.VCT` + `Phoenix.PubSub`
  stack (see `EvoGit.VCTTest.Helpers`), so the app-global singletons are never
  touched and the module is `async: true`; broadcast assertions subscribe to
  `stack.pubsub`, never to `EvoGit.PubSub`.
  """

  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath
  alias EvoGit.VCT.Table

  @moduletag :tmp_dir

  describe "create_workspace/3" do
    test "creates a workspace link with no OS path and ordered members", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))
      b = dir!(Path.join(tmp, "app-b"))

      assert {:ok, %Link{} = workspace} =
               VCT.create_workspace(
                 "Frontend",
                 [
                   %{"point" => "vct:///projects/web"},
                   %{"path" => a},
                   %{"point" => "vct:///projects/api", "path" => b}
                 ],
                 description: "  Web apps  "
               )

      assert workspace.point == "vct:///workspaces/Frontend"
      assert workspace.kind == "workspace"
      assert workspace.path == nil
      assert workspace.name == "Frontend"
      assert workspace.description == "Web apps"
      assert %DateTime{} = workspace.last_opened_at

      # Every stored ref carries ALL FOUR keys: a stable `id` (minted from the
      # member repository's DIRECTORY name — the ref path's basename, else the
      # point's last segment), a `role` (index 0 is the primary) and the
      # normalized point/path pair, in stored order.
      assert workspace.members == [
               %{
                 "id" => "web",
                 "role" => "primary",
                 "point" => "vct:///projects/web",
                 "path" => nil
               },
               %{"id" => "app-a", "role" => "member", "point" => nil, "path" => a},
               %{
                 "id" => "app-b",
                 "role" => "member",
                 "point" => "vct:///projects/api",
                 "path" => b
               }
             ]

      assert [^workspace] = VCT.workspaces()
      # A workspace is neither a project link nor a reserved link.
      assert VCT.projects() == []
      refute File.exists?(workspace.point)

      # The workspace IS materialized as a REAL directory under the VCT root
      # (never a symlink); none of its members resolve here (nothing is linked
      # at those points/paths), so the directory stays empty.
      assert %{} == workspace_symlinks!(stack, workspace)
    end

    test "derives the point from the slugified name and keeps the display name", %{tmp_dir: tmp} do
      start_stack(tmp)
      name = "Web / App"
      a = dir!(Path.join(tmp, "app-a"))

      assert {:ok, workspace} = VCT.create_workspace(name, [%{"path" => a}])

      assert workspace.point == "vct:///workspaces/" <> Table.point_segment(name)
      assert workspace.point == "vct:///workspaces/Web - App"
      assert workspace.name == "Web / App"
      assert workspace.members == one_member("app-a", a)
      assert workspace.description == nil

      # The slug is IMMUTABLE: `opts[:slug]` pins it, so re-creating under a
      # DIFFERENT display name replaces the name without moving the point.
      assert {:ok, renamed} =
               VCT.create_workspace("Web App", [%{"path" => a}], slug: "Web - App")

      assert renamed.point == workspace.point
      assert renamed.name == "Web App"
      assert [%Link{point: point}] = VCT.workspaces()
      assert point == workspace.point
    end

    test "an EMPTY or non-list member list is refused as :no_members", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      :ok = Phoenix.PubSub.subscribe(stack.pubsub, "vct")

      # A workspace is a GROUPING of at least one repository, so an empty
      # member list is no longer a valid workspace.
      assert VCT.create_workspace("Empty", []) == {:error, :no_members}
      assert VCT.create_workspace("Empty", nil) == {:error, :no_members}
      assert VCT.create_workspace("Empty", nil, []) == {:error, :no_members}

      assert VCT.workspaces() == []
      assert EvoGit.Store.list_vct_links(stack.store) == []
      refute_receive {:vct_updated, _node}, 150
    end

    test "defaults a blank, non-binary or nil name to the first member's repo directory name",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      repo = dir!(Path.join(tmp, "my-repo"))
      {:ok, project} = VCT.link(repo, name: "Project Display")
      assert project.name == "Project Display"

      # A blank/whitespace/nil/non-binary display name is DEFERRED to the first
      # member: the RESOLVED member's repository directory basename (never the
      # link's display name), which is also the pinned slug.
      for name <- ["", "   ", nil, 42] do
        assert {:ok, workspace} = VCT.create_workspace(name, [%{"path" => repo}])
        assert workspace.name == "my-repo"
        assert workspace.point == "vct:///workspaces/my-repo"
      end

      assert [%Link{point: "vct:///workspaces/my-repo", name: "my-repo"}] = VCT.workspaces()
    end

    test "propagates member validation errors verbatim", %{tmp_dir: tmp} do
      start_stack(tmp)

      # A non-list member value is the same refusal as an empty one.
      assert VCT.create_workspace("Group", "not-a-list") == {:error, :no_members}
      assert VCT.create_workspace("Group", nil) == {:error, :no_members}

      assert VCT.create_workspace("Group", [%{"point" => "not a point"}]) ==
               {:error, {:invalid_member, %{"point" => "not a point"}}}

      assert VCT.create_workspace("Group", [%{"path" => "relative/dir"}]) ==
               {:error, {:invalid_member, %{"path" => "relative/dir"}}}

      assert VCT.create_workspace("Group", [%{}]) == {:error, {:invalid_member, %{}}}
      assert VCT.workspaces() == []
    end

    test "refuses a workspace as a member (workspaces never nest)", %{tmp_dir: tmp} do
      start_stack(tmp)
      a = dir!(Path.join(tmp, "inner-repo"))
      assert {:ok, inner} = VCT.create_workspace("Inner", [%{"path" => a}])

      assert VCT.create_workspace("Outer", [%{"point" => inner.point}]) ==
               {:error, {:member_is_workspace, inner.point}}

      assert {:ok, workspace} = VCT.create_workspace("Outer", [%{"path" => "/some/where"}])
      assert workspace.members == one_member("where", "/some/where")

      assert Enum.map(VCT.workspaces(), & &1.point) |> Enum.sort() ==
               Enum.sort([inner.point, workspace.point])
    end

    test "re-creating the same name is an idempotent upsert with ONE broadcast per write",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      :ok = Phoenix.PubSub.subscribe(stack.pubsub, "vct")
      a = dir!(Path.join(tmp, "a"))
      b = dir!(Path.join(tmp, "b"))

      assert {:ok, first} = VCT.create_workspace("Apps", [%{"path" => a}], description: "one")
      assert_receive {:vct_updated, node}, 500
      assert node == node()

      assert {:ok, second} = VCT.create_workspace("Apps", [%{"path" => b}], description: "two")

      assert second.point == first.point
      assert second.description == "two"
      assert second.members == one_member("b", b)
      assert DateTime.compare(second.last_opened_at, first.last_opened_at) in [:gt, :eq]

      assert [only] = VCT.workspaces()
      assert only.point == first.point
      assert only.members == one_member("b", b)

      # Exactly ONE broadcast for the second (real) mutation, and ONE row.
      assert_receive {:vct_updated, _node}, 500
      refute_receive {:vct_updated, _node}, 150
      assert [%{"point" => point}] = EvoGit.Store.list_vct_links(stack.store)
      assert point == first.point
    end
  end

  describe "workspace_members/1" do
    test "resolves point-only, path-only and point-first members in stored order",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))
      b = dir!(Path.join(tmp, "app-b"))
      {:ok, app_a} = VCT.link(a)
      {:ok, app_b} = VCT.link(b)

      assert {:ok, workspace} =
               VCT.create_workspace("Mixed", [
                 %{"path" => a},
                 %{"point" => app_b.point},
                 # A stale path next to a valid point: the POINT wins.
                 %{"point" => app_a.point, "path" => b},
                 %{"point" => "vct:///projects/never-existed"}
               ])

      assert {:ok, resolution} = VCT.workspace_members(workspace.point)
      assert resolution.workspace.point == workspace.point

      assert Enum.map(resolution.members, & &1.point) ==
               [app_a.point, app_b.point, app_a.point]

      # `:missing` and `:nested` carry the STORED refs — all four keys, with the
      # id/role the member pass derives — never a bare point/path map.
      assert resolution.missing == [
               %{
                 "id" => "never-existed",
                 "role" => "member",
                 "point" => "vct:///projects/never-existed",
                 "path" => nil
               }
             ]

      assert resolution.nested == []

      # The same workspace by BARE name.
      assert {:ok, ^resolution} = VCT.workspace_members("Mixed")

      # Materialization mirrors the RESOLVED members: one symlink per resolved
      # member with an OS path, in stored order and named after the member's
      # stable `id` (never a display name). The third member's id was minted as
      # `app-b-2` — its own path basename collided with the second member's id.
      assert workspace_symlinks!(stack, workspace) ==
               %{"app-a" => a, "app-b" => b, "app-b-2" => a}
    end

    test "a member whose target was forgotten becomes missing, in stored order",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))
      b = dir!(Path.join(tmp, "app-b"))
      {:ok, app_a} = VCT.link(a)
      {:ok, app_b} = VCT.link(b)

      assert {:ok, workspace} =
               VCT.create_workspace("Mixed", [
                 %{"path" => a},
                 %{"point" => app_b.point},
                 %{"point" => app_a.point}
               ])

      assert :ok = VCT.forget(app_b.point)
      assert {:ok, resolution} = VCT.workspace_members(workspace.point)
      assert Enum.map(resolution.members, & &1.point) == [app_a.point, app_a.point]

      assert resolution.missing == [
               %{"id" => "app-b", "role" => "member", "point" => app_b.point, "path" => nil}
             ]
    end

    test "reports a legacy nested-workspace member as nested instead of expanding it",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      a = dir!(Path.join(tmp, "inner-repo"))
      assert {:ok, inner} = VCT.create_workspace("Inner", [%{"path" => a}])

      # A nested-member row cannot come from `create_workspace/3` (it refuses a
      # workspace point), so it is written STRAIGHT INTO THE STORE — a
      # hand-written/legacy/corrupted row. Loading is LENIENT and keeps it
      # (`Link.from_map/1` preserves members as stored), so the honest
      # end-to-end path proves resolution reports the ref instead of the loader
      # dropping the whole workspace.
      nested = %{
        Link.new("vct:///workspaces/Outer", nil,
          kind: "workspace",
          last_opened_at: ~U[2026-01-02 00:00:00Z]
        )
        | members: [%{"point" => inner.point, "path" => nil}]
      }

      :ok = EvoGit.Store.save_vct_links(stack.store, [Link.to_map(inner), Link.to_map(nested)])

      restart_vct!(stack)

      assert {:ok, resolution} = VCT.workspace_members("Outer")
      assert resolution.workspace.point == "vct:///workspaces/Outer"

      assert resolution.nested == [
               %{
                 "id" => "Inner",
                 "role" => "primary",
                 "point" => inner.point,
                 "path" => nil
               }
             ]

      assert resolution.members == []
      assert resolution.missing == []
    end

    test "reports an unusable stored member as missing instead of dropping the workspace",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      # A relative member path is refused by the creation validator, so the row
      # is written directly — the same leniency rule as the nested case: the
      # resolution, not the loader, decides that a ref resolves to nothing.
      broken = %{
        Link.new("vct:///workspaces/Broken", nil,
          kind: "workspace",
          last_opened_at: ~U[2026-01-02 00:00:00Z]
        )
        | members: [%{"point" => nil, "path" => "relative/path"}]
      }

      :ok = EvoGit.Store.save_vct_links(stack.store, [Link.to_map(broken)])

      restart_vct!(stack)

      assert {:ok, resolution} = VCT.workspace_members("Broken")
      assert resolution.workspace.point == "vct:///workspaces/Broken"
      assert resolution.nested == []
      assert resolution.members == []

      # The id/role are DERIVED on read (the path's basename, index 0 primary);
      # the ref itself is reported verbatim, never dropped.
      assert resolution.missing == [
               %{"id" => "path", "role" => "primary", "point" => nil, "path" => "relative/path"}
             ]
    end

    test "rejects non-workspace points, garbage and OS paths", %{tmp_dir: tmp} do
      start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))
      {:ok, app_a} = VCT.link(a)

      assert {:error, :not_a_workspace} = VCT.workspace_members(app_a.point)

      assert {:error, :not_a_workspace} =
               VCT.workspace_members(%VctPath{segments: ["projects", "app-a"]})

      assert {:error, :not_found} = VCT.workspace_members("vct:///workspaces/ghost")
      assert {:error, :not_found} = VCT.workspace_members("vct:///projects/ghost")
      assert {:error, :not_found} = VCT.workspace_members("Ghost")
      assert {:error, :invalid_point} = VCT.workspace_members("vct://")
      assert {:error, :invalid_point} = VCT.workspace_members(a)
      assert {:error, :invalid_point} = VCT.workspace_members(nil)
      assert {:error, :invalid_point} = VCT.workspace_members(42)
      assert {:error, :invalid_point} = VCT.workspace_members(%{})
    end
  end

  describe "workspaces_for/1" do
    test "matches a project by point, bare name and absolute OS path", %{tmp_dir: tmp} do
      start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))
      {:ok, app_a} = VCT.link(a)
      assert app_a.point == "vct:///projects/app-a"

      assert {:ok, frontend} =
               VCT.create_workspace("Frontend", [%{"point" => app_a.point, "path" => a}])

      assert {:ok, _backend} =
               VCT.create_workspace("Backend", [%{"point" => "vct:///projects/api"}])

      for project <- [app_a.point, VctPath.parse!(app_a.point), "app-a", a, a <> "/"] do
        assert [%Link{point: point}] = VCT.workspaces_for(project)
        assert point == frontend.point
      end

      assert VCT.workspaces_for("vct:///projects/api") |> Enum.map(& &1.point) ==
               ["vct:///workspaces/Backend"]

      # A project in no workspace, and nothing usable at all.
      assert VCT.workspaces_for("vct:///projects/orphan") == []
      assert VCT.workspaces_for(Path.join(tmp, "unlinked")) == []
      assert VCT.workspaces_for(nil) == []
      assert VCT.workspaces_for(42) == []
      assert VCT.workspaces_for("") == []
      assert VCT.workspaces_for("vct://") == []
    end

    test "answers newest first and keeps membership through the member's link",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))
      {:ok, app_a} = VCT.link(a)

      assert {:ok, early} = VCT.create_workspace("Early", [%{"path" => a}])
      assert [%Link{point: point}] = VCT.workspaces_for(app_a.point)
      assert point == early.point

      assert {:ok, late} = VCT.create_workspace("Late", [%{"path" => a}])
      assert Enum.map(VCT.workspaces_for(app_a.point), & &1.point) == [late.point, early.point]
      assert Enum.map(VCT.workspaces_for(a), & &1.point) == [late.point, early.point]

      # Membership is METADATA, never a filesystem probe: forgetting the link
      # does not drop the workspace from the OS-path spelling of the project …
      assert :ok = VCT.forget(app_a.point)
      assert Enum.map(VCT.workspaces_for(a), & &1.point) == [late.point, early.point]

      # … while the POINT spelling now resolves to no OS path (nothing is
      # linked there any more), so it no longer enriches to the same project.
      assert VCT.workspaces_for(app_a.point) == []

      # An unrelated path still matches nothing.
      assert VCT.workspaces_for(Path.join(tmp, "elsewhere")) == []
    end
  end

  describe "projects/1 and search/2 :include_workspaces" do
    test "default listing excludes workspaces; the option merges them by recency",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      a = dir!(Path.join(tmp, "alpha"))
      {:ok, alpha} = VCT.link(a)
      {:ok, workspace} = VCT.create_workspace("Frontend group", [%{"path" => a}])

      assert [%Link{point: point}] = VCT.projects()
      assert point == alpha.point
      assert VCT.projects(limit: 5) |> Enum.map(& &1.point) == [alpha.point]

      assert [%Link{point: first}, %Link{point: second}] =
               VCT.projects(include_workspaces: true)

      assert first == workspace.point
      assert second == alpha.point

      # `:limit` applies AFTER the merge.
      assert [%Link{point: ^first}] = VCT.projects(include_workspaces: true, limit: 1)

      # Search: excluded by default, matched by name/point when included.
      assert VCT.search("group") == []
      assert [%Link{point: ^first}] = VCT.search("group", include_workspaces: true)
      assert [%Link{point: ^first}] = VCT.search("workspaces/front", include_workspaces: true)

      # A blank query returns BOTH kinds, and still only projects by default.
      assert length(VCT.search("", include_workspaces: true)) == 2
      assert length(VCT.search("", [])) == 1
      assert length(VCT.search("alpha", include_workspaces: true)) == 1
      assert VCT.search(42, include_workspaces: true) == []
    end
  end

  describe "forget/1" do
    test "removes a workspace by point or bare name", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      a = dir!(Path.join(tmp, "frontend-repo"))
      b = dir!(Path.join(tmp, "backend-repo"))
      assert {:ok, workspace} = VCT.create_workspace("Frontend", [%{"path" => a}])

      assert :ok = VCT.forget(workspace.point)
      assert VCT.workspaces() == []
      assert {:error, :not_found} = VCT.forget(workspace.point)
      assert EvoGit.Store.list_vct_links(stack.store) == []

      assert {:ok, second} = VCT.create_workspace("Backend", [%{"path" => b}])

      assert :ok = VCT.forget("Backend")
      assert VCT.workspaces() == []
      assert {:error, :not_found} = VCT.forget("Backend")
      assert {:error, :not_found} = VCT.forget(second.point)
      assert EvoGit.Store.list_vct_links(stack.store) == []
    end

    test "still refuses a reserved point, with or without a row", %{tmp_dir: tmp} do
      start_stack(tmp)

      assert {:error, :reserved_point} = VCT.forget("vct:///genesis-source")
      assert {:error, :reserved_point} = VCT.forget(VctPath.parse!("vct:///"))

      assert {:ok, _link} = VCT.ensure_link("vct:///genesis-source", Path.join(tmp, "source"))
      assert {:error, :reserved_point} = VCT.forget("vct:///genesis-source")
      assert {:ok, %Link{}} = VCT.resolve("vct:///genesis-source")
    end
  end

  describe "workspace_point?/1" do
    # NO stack: the predicate is pure, so it must not need a running VCT.
    test "delegates totally, without the process" do
      refute Process.get(:evogit_vct_server)

      assert VCT.workspace_point?("vct:///workspaces/frontend")
      assert VCT.workspace_point?("vct:///workspaces/frontend/")
      assert VCT.workspace_point?(%VctPath{segments: ["workspaces", "frontend"]})

      refute VCT.workspace_point?("vct:///projects/foo")
      refute VCT.workspace_point?("vct:///genesis-source")
      refute VCT.workspace_point?("vct:///workspaces")
      refute VCT.workspace_point?("not a point")
      refute VCT.workspace_point?(nil)
      refute VCT.workspace_point?(42)
    end
  end

  describe "persistence" do
    test "a workspace round-trips through the store across a restart", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      a = dir!(Path.join(tmp, "app-a"))

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 [%{"path" => a}, %{"point" => "vct:///projects/app-a"}],
                 description: "Docs"
               )

      restart_vct!(stack)

      assert [%Link{point: point} = loaded] = VCT.workspaces()
      assert point == workspace.point
      assert loaded.name == "Group"
      assert loaded.kind == "workspace"
      assert loaded.path == nil
      assert loaded.description == "Docs"
      assert ms(loaded.last_opened_at) == ms(workspace.last_opened_at)

      # The 4-key refs (id/role included) round-trip VERBATIM: the second
      # member's id was minted as `app-a-2` because its point segment collided
      # with the first member's path basename.
      assert loaded.members == [
               %{"id" => "app-a", "role" => "primary", "point" => nil, "path" => a},
               %{
                 "id" => "app-a-2",
                 "role" => "member",
                 "point" => "vct:///projects/app-a",
                 "path" => nil
               }
             ]

      assert {:ok, %{members: [], missing: missing, nested: []}} =
               VCT.workspace_members("Group")

      assert missing == loaded.members
    end
  end

  describe "coexistence with git links" do
    test "a workspace never owns an OS path or shadows a git link", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      root = dir!(Path.join(tmp, "repo"))
      {:ok, repo} = VCT.link(root, name: "Repo")
      {:ok, workspace} = VCT.create_workspace("Group", [%{"path" => root}])

      assert [%Link{point: point}] = VCT.projects()
      assert point == repo.point

      # The project link is materialized as a SYMLINK to its OS path; the
      # workspace directory is REAL and its single resolved member symlink
      # points back at the same project. The symlink is named after the member's
      # stable `id` — the repo DIRECTORY basename `repo`, never the link's
      # display name `Repo`.
      assert {:ok, physical} = VCT.physical_path(repo.point)
      assert File.lstat!(physical).type == :symlink
      assert File.read_link!(physical) == root
      assert workspace_symlinks!(stack, workspace) == %{"repo" => root}

      assert %Link{point: ^point, kind: "git"} = VCT.link_for_path(Path.join(root, "src/auth"))
      assert VCT.vct_path_for(root, "./src") == repo.point <> "/src"

      # `resolve/1` answers the workspace for its POINT and the git link for
      # its OS path — a workspace is never an OS-path owner.
      assert {:ok, %Link{kind: "workspace"}} = VCT.resolve(workspace.point)
      assert {:ok, %Link{point: ^point, kind: "git"}} = VCT.resolve(root)

      # Removing the git link leaves the workspace with no path to answer with.
      assert :ok = VCT.forget(repo.point)
      assert VCT.projects() == []
      assert [%Link{point: workspace_point}] = VCT.workspaces()
      assert workspace_point == workspace.point
      assert VCT.link_for_path(root) == nil
      assert VCT.link_for_path(Path.join(root, "src/auth")) == nil
      assert VCT.vct_path_for(root, "./src") == nil
      assert {:ok, %Link{point: ^workspace_point}} = VCT.resolve(workspace_point)
      assert {:error, :not_found} = VCT.resolve(root)
    end
  end

  # The stored shape of ONE member ref: the member's stable `id`, the role
  # assigned by position and the normalized `{point, path}` pair.
  defp member_ref(id, role, point, path),
    do: %{"id" => id, "role" => role, "point" => point, "path" => path}

  # The member list of a workspace with ONE path-only member (index 0 is always
  # the primary).
  defp one_member(id, path), do: [member_ref(id, "primary", nil, path)]

  # Asserts a workspace's MATERIALIZED directory: `<stack.vct_dir>/workspaces/<slug>`
  # exists as a REAL directory (never a symlink) and answers the `id => target`
  # map of its member symlinks (a symlink is named after the member's stable id,
  # never a display name).
  defp workspace_symlinks!(stack, workspace) do
    assert {:ok, physical} = VCT.physical_path(workspace.point)
    assert Path.dirname(physical) == Path.join(stack.vct_dir, "workspaces")
    assert File.lstat!(physical).type == :directory

    Map.new(File.ls!(physical), fn name ->
      {name, File.read_link!(Path.join(physical, name))}
    end)
  end

  # Restarts the stack's VCT so its read cache reloads from the store. Returns
  # the NEW server pid (the previous one is dead).
  defp restart_vct!(stack) do
    :ok = ExUnit.Callbacks.stop_supervised(stack.name)

    pid =
      ExUnit.Callbacks.start_supervised!(
        {EvoGit.VCT,
         name: stack.name, data_dir: stack.data_dir, store: stack.store, pubsub: stack.pubsub},
        id: stack.name
      )

    Process.put(:evogit_vct_server, stack.name)
    pid
  end
end
