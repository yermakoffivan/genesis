defmodule EvoGit.VCTWorkspaceApiTest do
  @moduledoc """
  Isolated-instance tests for the workspace ADMIN API of `EvoGit.VCT`:
  `create_workspace/4`, `rename_workspace/2`, `set_workspace_description/2`,
  `add_workspace_member/3`, `remove_workspace_member/2`,
  `reorder_workspace_members/2`, `delete_workspace/1`, `workspace_for_path/1`
  and the flat entry projection of `workspace_entries/1,2`.

  Every case starts its OWN `EvoGit.Store` + `EvoGit.VCT` + `Phoenix.PubSub`
  stack (see `EvoGit.VCTTest.Helpers`), so the app-global singletons are never
  touched and the module is `async: true`. Broadcast assertions subscribe to
  `stack.pubsub`, NEVER to `EvoGit.PubSub`, and expect exactly ONE
  `{:vct_updated, node}` per successful mutation — none for a no-op or a
  refused one.

  Member refs are MINTED, never mocked: a member repo is a real directory
  registered as a project link, the ids/roles are the ones the production
  normalizers derive, and the two "cannot be produced through the API" rows (a
  legacy two-key ref, a nested workspace member) are seeded through the public
  `EvoGit.Store` boundary the same way `test/evo_git/vct_workspace_test.exs`
  does, then read back through the strict API.
  """

  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT
  alias EvoGit.VCT.Link

  @moduletag :tmp_dir

  describe "stored member refs" do
    test "carries all four keys in stored order, with the first member primary", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {_b, app_b} = member_repo!(tmp, "app-b")

      assert {:ok, %Link{} = workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [
                   %{"path" => a},
                   %{"point" => app_b.point},
                   %{"point" => "vct:///projects/ghost"}
                 ],
                 []
               )

      assert workspace.members == [
               %{"id" => "app-a", "role" => "primary", "point" => nil, "path" => a},
               %{
                 "id" => "app-b",
                 "role" => "member",
                 "point" => app_b.point,
                 "path" => nil
               },
               %{
                 "id" => "ghost",
                 "role" => "member",
                 "point" => "vct:///projects/ghost",
                 "path" => nil
               }
             ]

      # The SAME four-key refs are what the persisted row carries.
      assert [%Link{members: members}] = VCT.workspaces()
      assert members == workspace.members
    end

    test "derives each id from the member repository directory name, deduping collisions",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {first, _} = member_repo!(tmp, "one/app")
      {second, _} = member_repo!(tmp, "two/app")
      {third, _} = member_repo!(tmp, "three/app")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Clash",
                 nil,
                 [%{"path" => first}, %{"path" => second}, %{"path" => third}],
                 []
               )

      assert Enum.map(workspace.members, & &1["id"]) == ["app", "app-2", "app-3"]
      assert Enum.map(workspace.members, & &1["role"]) == ["primary", "member", "member"]
      assert Enum.map(workspace.members, & &1["path"]) == [first, second, third]

      # The read path agrees with the creation path.
      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(entry.members, & &1.id) == ["app", "app-2", "app-3"]
    end

    test "keeps member ids stable across a rename, a description change and a reorder",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")

      assert {:ok, workspace} =
               VCT.create_workspace("Group", nil, [%{"path" => a}, %{"path" => b}], [])

      assert [%Link{members: created_members}] = VCT.workspaces()
      assert Enum.map(created_members, & &1["id"]) == ["app-a", "app-b"]

      # Rename and description edits never re-mint: the stored refs are
      # byte-identical afterwards.
      assert {:ok, _entry} = VCT.rename_workspace(workspace.point, "Renamed")
      assert [%Link{members: ^created_members}] = VCT.workspaces()

      assert {:ok, _entry} = VCT.set_workspace_description(workspace.point, "docs")
      assert [%Link{members: ^created_members}] = VCT.workspaces()

      # A reorder moves the refs around and keeps every id/point/path intact;
      # roles are POSITIONAL, so the first member of the new order is primary.
      assert {:ok, entry} = VCT.reorder_workspace_members(workspace.point, ["app-b", "app-a"])

      assert entry.members == [
               %{id: "app-b", role: "primary", name: "app-b", path: b, point: app_b.point},
               %{id: "app-a", role: "member", name: "app-a", path: a, point: app_a.point}
             ]

      assert Enum.map(VCT.workspaces(), fn %Link{members: members} ->
               Enum.map(members, &{&1["id"], &1["role"]})
             end) == [[{"app-b", "primary"}, {"app-a", "member"}]]
    end

    test "reads a legacy two-key ref leniently and keeps its derived id stable", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")

      # A legacy row: members carry only the two keys pre-dating ids/roles, so
      # it cannot come from `create_workspace/4`. It is written STRAIGHT INTO
      # THE STORE (the same precedent as `vct_workspace_test.exs`): loading is
      # LENIENT, so resolution — not the loader — derives ids and roles.
      legacy = %{
        Link.new("vct:///workspaces/Legacy", nil,
          kind: "workspace",
          last_opened_at: ~U[2026-01-02 00:00:00Z]
        )
        | members: [
            %{"point" => app_a.point, "path" => nil},
            %{"path" => b, "point" => nil}
          ]
      }

      :ok =
        EvoGit.Store.save_vct_links(
          stack.store,
          [Link.to_map(legacy), Link.to_map(app_a), Link.to_map(app_b)]
        )

      restart_vct!(stack)

      # Derived in stored order: the id from the resolved member repository's
      # directory name, the role from the position.
      assert {:ok, entry} = VCT.workspace_entries("Legacy", [])

      assert entry.members == [
               %{id: "app-a", role: "primary", name: "app-a", path: a, point: app_a.point},
               %{id: "app-b", role: "member", name: "app-b", path: b, point: app_b.point}
             ]

      assert entry.missing == []
      assert entry.nested == []

      assert {:ok, %{members: [%Link{point: first_point}, %Link{point: second_point}]}} =
               VCT.workspace_members("Legacy")

      assert first_point == app_a.point
      assert second_point == app_b.point

      # A rename re-derives the SAME ids (they are derivation, not stored state).
      assert {:ok, renamed} = VCT.rename_workspace("Legacy", "Renamed legacy")
      assert renamed.slug == "Legacy"

      assert Enum.map(renamed.members, &{&1.id, &1.role}) ==
               [{"app-a", "primary"}, {"app-b", "member"}]

      # `add_workspace_member` is the ONLY mutation that mints an id: the
      # derived ids of the untouched members are preserved verbatim (and now
      # become stored state).
      {c, _app_c} = member_repo!(tmp, "app-c")
      assert {:ok, grown} = VCT.add_workspace_member("Legacy", %{"path" => c})

      assert Enum.map(grown.members, &{&1.id, &1.role}) ==
               [{"app-a", "primary"}, {"app-b", "member"}, {"app-c", "member"}]

      restart_vct!(stack)

      assert [%Link{members: stored}] = VCT.workspaces()

      assert Enum.map(stored, &{&1["id"], &1["role"]}) ==
               [{"app-a", "primary"}, {"app-b", "member"}, {"app-c", "member"}]
    end

    test "sanitizes the derived id from the member repository directory name", %{tmp_dir: tmp} do
      start_stack(tmp)
      # `Link.sanitize_member_id/1` folds separators/control characters and
      # TRIMS, so a padded directory name yields a clean, filesystem-safe id —
      # and the read path re-derives the very same one.
      path = dir!(Path.join(tmp, "  padded repo  "))
      {:ok, _link} = VCT.link(path)

      assert {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => path}], [])

      # The stored path itself is the NORMALIZED spelling (trailing whitespace
      # dropped); the id is the sanitized basename of that path.
      assert [member] = workspace.members
      assert member["id"] == "padded repo"
      assert member["role"] == "primary"
      assert member["path"] == String.trim_trailing(path)

      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(entry.members, & &1.id) == ["padded repo"]
    end
  end

  describe "create_workspace/4" do
    test "pins the slug from opts[:slug] and keeps it immutable across a rename", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} =
               VCT.create_workspace("Display Name", "d", [%{"path" => a}], slug: "pinned")

      assert workspace.point == "vct:///workspaces/pinned"
      assert workspace.name == "Display Name"
      assert workspace.kind == "workspace"
      assert workspace.path == nil

      assert {:ok, entry} = VCT.rename_workspace(workspace.point, "Totally Different")
      assert entry.slug == "pinned"
      assert entry.point == "vct:///workspaces/pinned"
      assert entry.name == "Totally Different"
      assert Enum.map(VCT.workspaces(), & &1.point) == ["vct:///workspaces/pinned"]
    end

    test "slugifies the name when no slug is given and never recomputes it", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} = VCT.create_workspace("Web / App", nil, [%{"path" => a}], [])
      assert workspace.point == "vct:///workspaces/Web - App"
      assert workspace.name == "Web / App"

      assert {:ok, entry} = VCT.rename_workspace(workspace.point, "Backend")
      assert entry.slug == "Web - App"
      assert entry.point == workspace.point
      assert Enum.map(VCT.workspaces(), & &1.point) == ["vct:///workspaces/Web - App"]
    end

    test "defaults a nil or blank name to the first member's repository directory name",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "first-repo")
      {_b, app_b} = member_repo!(tmp, "second-repo")

      assert {:ok, from_path} = VCT.create_workspace(nil, nil, [%{"path" => a}], [])
      assert from_path.name == "first-repo"
      assert from_path.point == "vct:///workspaces/first-repo"

      # A POINT-ONLY first member derives the name from the RESOLVED repo path.
      assert {:ok, from_point} = VCT.create_workspace("   ", nil, [%{"point" => app_b.point}], [])
      assert from_point.name == "second-repo"
      assert from_point.point == "vct:///workspaces/second-repo"

      assert Enum.sort(Enum.map(VCT.workspaces(), & &1.name)) == ["first-repo", "second-repo"]
    end

    test "refuses an empty member list", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert VCT.create_workspace("Empty", nil, [], []) == {:error, :no_members}
      assert VCT.create_workspace("Empty", []) == {:error, :no_members}
      assert VCT.create_workspace("Empty", nil) == {:error, :no_members}
      assert VCT.create_workspace("Empty", "not-a-list") == {:error, :no_members}

      # A refused creation leaves the table untouched.
      assert VCT.workspaces() == []
      assert VCT.workspace_entries() == []
      assert {:ok, _workspace} = VCT.create_workspace("Fine", nil, [%{"path" => a}], [])
    end

    test "refuses an invalid pinned slug", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      members = [%{"path" => a}]

      # A separator, a blank value and a non-binary are all refused.
      for slug <- ["a/b", "", :pinned] do
        assert VCT.create_workspace("Group", nil, members, slug: slug) == {:error, :invalid_slug}
      end

      assert VCT.workspaces() == []
    end

    test "is a slug-keyed idempotent upsert that preserves last_opened_at", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "a")
      {b, _app_b} = member_repo!(tmp, "b")

      assert {:ok, first} = VCT.create_workspace("Apps", "one", [%{"path" => a}], [])
      assert [%Link{last_opened_at: created_at}] = VCT.workspaces()

      # The SAME payload is a strict NO-OP: the very same struct comes back.
      assert {:ok, ^first} = VCT.create_workspace("Apps", "one", [%{"path" => a}], [])

      # A changed payload REPLACES name/description/members IN PLACE: same
      # point, same row, same `last_opened_at`.
      assert {:ok, second} = VCT.create_workspace("Apps", "two", [%{"path" => b}], [])
      assert second.point == first.point
      assert second.name == "Apps"
      assert second.description == "two"
      assert second.last_opened_at == created_at
      assert second.members == [%{"id" => "b", "role" => "primary", "point" => nil, "path" => b}]

      workspace_rows =
        stack.store |> EvoGit.Store.list_vct_links() |> Enum.filter(&(&1["kind"] == "workspace"))

      assert [%{"point" => point}] = workspace_rows
      assert point == first.point

      # The slug — not the name — is the identity: two display names that
      # sanitise to one segment upsert the SAME workspace.
      assert {:ok, slash} = VCT.create_workspace("A/B", nil, [%{"path" => a}], [])
      assert slash.point == "vct:///workspaces/A-B"
      assert {:ok, plain} = VCT.create_workspace("A-B", nil, [%{"path" => b}], [])
      assert plain.point == slash.point
      assert plain.name == "A-B"

      assert Enum.sort(Enum.map(VCT.workspaces(), & &1.point)) ==
               Enum.sort([first.point, slash.point])
    end
  end

  describe "rename_workspace/2" do
    test "changes ONLY the display name", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} = VCT.create_workspace("Group", "docs", [%{"path" => a}], [])
      assert [%Link{} = created] = VCT.workspaces()

      assert {:ok, entry} = VCT.rename_workspace(workspace.point, "  Renamed  ")
      assert entry.name == "Renamed"
      assert entry.point == created.point
      assert entry.slug == "Group"
      assert entry.description == "docs"

      assert [%Link{} = renamed] = VCT.workspaces()
      assert renamed.name == "Renamed"
      assert renamed.point == created.point
      assert renamed.description == created.description
      assert renamed.members == created.members
      assert renamed.last_opened_at == created.last_opened_at

      # The display name is also a lookup key.
      assert {:ok, %{name: "Renamed"}} = VCT.workspace_entries("Renamed", [])
    end

    test "refuses a blank name and an unknown workspace", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => a}], [])

      assert {:error, :invalid_name} = VCT.rename_workspace(workspace.point, "   ")
      assert {:error, :invalid_name} = VCT.rename_workspace(workspace.point, nil)
      assert {:error, :not_found} = VCT.rename_workspace("vct:///workspaces/ghost", "X")
      assert {:error, :not_found} = VCT.rename_workspace("Ghost", "X")
      assert [%Link{name: "Group"}] = VCT.workspaces()
    end
  end

  describe "set_workspace_description/2" do
    test "sets, trims, clears on blank and is a no-op on the same value", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} = VCT.create_workspace("Group", "  first  ", [%{"path" => a}], [])
      assert workspace.description == "first"

      assert {:ok, entry} = VCT.set_workspace_description(workspace.point, "second")
      assert entry.description == "second"

      assert {:ok, cleared} = VCT.set_workspace_description(workspace.point, "   ")
      assert cleared.description == nil

      # Already `nil`: the identical projection comes back, nothing changes.
      assert {:ok, same} = VCT.set_workspace_description(workspace.point, nil)
      assert same == cleared
      assert [%Link{description: nil}] = VCT.workspaces()

      assert {:error, :not_found} = VCT.set_workspace_description("vct:///workspaces/ghost", "x")
    end
  end

  describe "add_workspace_member/3" do
    test "appends by default with a freshly minted, collision-checked member id",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")
      {_c, app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => a}], [])

      assert {:ok, entry} = VCT.add_workspace_member(workspace.point, %{"path" => b})

      assert entry.members == [
               %{id: "app-a", role: "primary", name: "app-a", path: a, point: app_a.point},
               %{id: "app-b", role: "member", name: "app-b", path: b, point: app_b.point}
             ]

      assert {:ok, entry} = VCT.add_workspace_member(workspace.point, %{"point" => app_c.point})

      assert Enum.map(entry.members, &{&1.id, &1.point}) == [
               {"app-a", app_a.point},
               {"app-b", app_b.point},
               {"app-c", app_c.point}
             ]

      # A NEW repo whose directory name collides with a present member gets the
      # `-2` suffix; the existing ids never change.
      {collision, _link} = member_repo!(tmp, "nested/app-a")
      assert {:ok, entry} = VCT.add_workspace_member(workspace.point, %{"path" => collision})
      assert Enum.map(entry.members, & &1.id) == ["app-a", "app-b", "app-c", "app-a-2"]
      assert List.last(entry.members).path == collision
      assert List.last(entry.members).role == "member"
    end

    test "honours opts[:position] and promotes a member inserted at position 0",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")
      {c, _app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} =
               VCT.create_workspace("Group", nil, [%{"path" => a}, %{"path" => b}], [])

      # Position 1: between the primary and the last member.
      assert {:ok, entry} =
               VCT.add_workspace_member(workspace.point, %{"path" => c}, position: 1)

      assert Enum.map(entry.members, &{&1.id, &1.role}) == [
               {"app-a", "primary"},
               {"app-c", "member"},
               {"app-b", "member"}
             ]

      # Position 0: the new member is FIRST, so it becomes the primary and the
      # previous primary is demoted to "member".
      {d, _app_d} = member_repo!(tmp, "app-d")
      assert {:ok, entry} = VCT.add_workspace_member(workspace.point, %{"path" => d}, position: 0)

      assert Enum.map(entry.members, &{&1.id, &1.role}) == [
               {"app-d", "primary"},
               {"app-a", "member"},
               {"app-c", "member"},
               {"app-b", "member"}
             ]

      # A position past the end is clamped to an append.
      {e, _app_e} = member_repo!(tmp, "app-e")

      assert {:ok, entry} =
               VCT.add_workspace_member(workspace.point, %{"path" => e}, position: 99)

      assert List.last(entry.members).id == "app-e"
    end

    test "refuses a duplicate ref and every unusable one", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")
      {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => a}], [])
      {:ok, other} = VCT.create_workspace("Other", nil, [%{"path" => b}], [])

      assert {:ok, _entry} = VCT.add_workspace_member(workspace.point, %{"path" => b})

      assert {:error, :member_exists} = VCT.add_workspace_member(workspace.point, %{"path" => b})
      assert {:error, :member_exists} = VCT.add_workspace_member(workspace.point, %{"path" => a})

      assert {:error, {:member_is_workspace, point}} =
               VCT.add_workspace_member(workspace.point, %{"point" => other.point})

      assert point == other.point

      assert {:error, {:invalid_member, _ref}} =
               VCT.add_workspace_member(workspace.point, %{"path" => "relative/dir"})

      assert {:error, {:invalid_member, _ref}} = VCT.add_workspace_member(workspace.point, %{})

      assert {:error, :not_found} =
               VCT.add_workspace_member("vct:///workspaces/ghost", %{"path" => b})

      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(entry.members, & &1.id) == ["app-a", "app-b"]
    end

    test "treats a point and its own OS path as the SAME repository", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")

      # Added by PATH, then the SAME repository by its project point.
      assert {:ok, by_path} = VCT.create_workspace("ByPath", nil, [%{"path" => a}], [])

      assert {:error, :member_exists} =
               VCT.add_workspace_member(by_path.point, %{"point" => app_a.point})

      # Added by POINT, then the SAME repository by its absolute path.
      assert {:ok, by_point} =
               VCT.create_workspace("ByPoint", nil, [%{"point" => app_b.point}], [])

      assert {:error, :member_exists} = VCT.add_workspace_member(by_point.point, %{"path" => b})

      # Two genuinely DIFFERENT repositories still add, in either spelling.
      assert {:ok, entry} = VCT.add_workspace_member(by_path.point, %{"path" => b})
      assert Enum.map(entry.members, & &1.id) == ["app-a", "app-b"]

      assert {:ok, entry} = VCT.add_workspace_member(by_point.point, %{"point" => app_a.point})
      assert Enum.map(entry.members, & &1.id) == ["app-b", "app-a"]
    end
  end

  describe "remove_workspace_member/2" do
    test "selects a member by id, by point, by absolute path and by ref map", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")
      {c, app_c} = member_repo!(tmp, "app-c")

      # By member id.
      assert {:ok, by_id} =
               VCT.create_workspace(
                 "ById",
                 nil,
                 [%{"path" => a}, %{"point" => app_b.point}, %{"point" => app_c.point}],
                 []
               )

      assert {:ok, entry} = VCT.remove_workspace_member(by_id.point, "app-b")
      assert Enum.map(entry.members, & &1.id) == ["app-a", "app-c"]

      # By the bare member POINT.
      assert {:ok, entry} = VCT.remove_workspace_member(by_id.point, app_c.point)
      assert Enum.map(entry.members, & &1.id) == ["app-a"]

      # By absolute OS path.
      assert {:ok, by_path} =
               VCT.create_workspace("ByPath", nil, [%{"path" => a}, %{"path" => b}], [])

      assert {:ok, entry} = VCT.remove_workspace_member(by_path.point, b)
      assert Enum.map(entry.members, &{&1.id, &1.path}) == [{"app-a", a}]

      # By a ref MAP: an id selector wins over every other key it carries.
      assert {:ok, by_ref} =
               VCT.create_workspace("ByRef", nil, [%{"path" => a}, %{"path" => c}], [])

      assert {:ok, entry} =
               VCT.remove_workspace_member(by_ref.point, %{"id" => "app-c", "role" => "x"})

      assert Enum.map(entry.members, & &1.id) == ["app-a"]
    end

    test "promotes the first remaining member when the primary is removed", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")
      {c, app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"path" => b}, %{"path" => c}],
                 []
               )

      assert {:ok, entry} = VCT.remove_workspace_member(workspace.point, "app-a")

      assert entry.members == [
               %{id: "app-b", role: "primary", name: "app-b", path: b, point: app_b.point},
               %{id: "app-c", role: "member", name: "app-c", path: c, point: app_c.point}
             ]

      # Removing a NON-primary never re-assigns the role.
      assert {:ok, entry} = VCT.remove_workspace_member(workspace.point, "app-c")

      assert entry.members == [
               %{id: "app-b", role: "primary", name: "app-b", path: b, point: app_b.point}
             ]
    end

    test "refuses an unknown selector, the last member and an unknown workspace", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")

      assert {:ok, workspace} =
               VCT.create_workspace("Group", nil, [%{"path" => a}, %{"path" => b}], [])

      assert {:error, :member_not_found} = VCT.remove_workspace_member(workspace.point, "ghost")
      assert {:error, :member_not_found} = VCT.remove_workspace_member(workspace.point, "")

      assert {:error, :member_not_found} =
               VCT.remove_workspace_member(workspace.point, Path.join(tmp, "elsewhere"))

      assert {:error, :member_not_found} =
               VCT.remove_workspace_member(workspace.point, "vct:///projects/ghost")

      assert {:error, :not_found} =
               VCT.remove_workspace_member("vct:///workspaces/ghost", "app-a")

      # Down to ONE member: the last one is not removable.
      assert {:ok, entry} = VCT.remove_workspace_member(workspace.point, "app-b")
      assert Enum.map(entry.members, & &1.id) == ["app-a"]
      assert {:error, :last_member} = VCT.remove_workspace_member(workspace.point, "app-a")
      assert {:error, :last_member} = VCT.remove_workspace_member(workspace.point, a)

      # A refused removal changes nothing.
      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(entry.members, & &1.id) == ["app-a"]
    end
  end

  describe "reorder_workspace_members/2" do
    test "reorders and keeps every ref intact", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")
      {c, app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"path" => b}, %{"path" => c}],
                 []
               )

      assert {:ok, before} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(before.members, & &1.id) == ["app-a", "app-b", "app-c"]

      assert {:ok, entry} =
               VCT.reorder_workspace_members(workspace.point, ["app-c", "app-a", "app-b"])

      assert entry.members == [
               %{id: "app-c", role: "primary", name: "app-c", path: c, point: app_c.point},
               %{id: "app-a", role: "member", name: "app-a", path: a, point: app_a.point},
               %{id: "app-b", role: "member", name: "app-b", path: b, point: app_b.point}
             ]

      # Same refs, new order: nothing is re-minted, re-pointed or re-pathed.
      assert Enum.sort_by(entry.members, & &1.id) |> Enum.map(&{&1.id, &1.path, &1.point}) ==
               Enum.sort_by(before.members, & &1.id) |> Enum.map(&{&1.id, &1.path, &1.point})

      # The order is persisted.
      assert {:ok, loaded} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(loaded.members, & &1.id) == ["app-c", "app-a", "app-b"]
    end

    test "reassigns roles positionally, promoting the new first member", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")
      {c, _app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"path" => b}, %{"path" => c}],
                 []
               )

      assert {:ok, entry} =
               VCT.reorder_workspace_members(workspace.point, ["app-b", "app-c", "app-a"])

      assert Enum.map(entry.members, &{&1.id, &1.role}) == [
               {"app-b", "primary"},
               {"app-c", "member"},
               {"app-a", "member"}
             ]

      # A reorder that leaves the primary FIRST keeps it primary.
      assert {:ok, entry} =
               VCT.reorder_workspace_members(workspace.point, ["app-b", "app-a", "app-c"])

      assert Enum.map(entry.members, &{&1.id, &1.role}) == [
               {"app-b", "primary"},
               {"app-a", "member"},
               {"app-c", "member"}
             ]
    end

    test "refuses a non-permutation", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")
      {c, _app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"path" => b}, %{"path" => c}],
                 []
               )

      # Missing id, extra id, duplicated id, non-list.
      assert {:error, :invalid_member_order} =
               VCT.reorder_workspace_members(workspace.point, ["app-a", "app-b"])

      assert {:error, :invalid_member_order} =
               VCT.reorder_workspace_members(workspace.point, ["app-a", "app-b", "app-c", "app-d"])

      assert {:error, :invalid_member_order} =
               VCT.reorder_workspace_members(workspace.point, ["app-a", "app-a", "app-b"])

      assert {:error, :invalid_member_order} = VCT.reorder_workspace_members(workspace.point, "x")

      assert {:error, :not_found} =
               VCT.reorder_workspace_members("vct:///workspaces/ghost", ["app-a"])

      # The stored order is untouched by every refusal.
      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])
      assert Enum.map(entry.members, & &1.id) == ["app-a", "app-b", "app-c"]
    end
  end

  describe "delete_workspace/1" do
    test "answers :ok, drops the row and its directory and leaves member links intact",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"point" => app_b.point}],
                 []
               )

      assert {:ok, physical} = VCT.physical_path(workspace.point)
      assert File.lstat!(physical).type == :directory

      assert :ok = VCT.delete_workspace(workspace.point)

      # The materialized directory is gone and the row no longer lists.
      refute File.exists?(physical)
      assert VCT.workspace_entries() == []
      assert {:error, :not_found} = VCT.workspace_entries(workspace.point, [])

      points = Enum.map(EvoGit.Store.list_vct_links(stack.store), & &1["point"])
      refute workspace.point in points
      assert app_a.point in points
      assert app_b.point in points

      # Member project links are untouched.
      assert Enum.sort(Enum.map(VCT.projects(), & &1.point)) ==
               Enum.sort([app_a.point, app_b.point])

      assert {:ok, %Link{path: ^a}} = VCT.resolve(app_a.point)
      assert {:ok, %Link{path: ^b}} = VCT.resolve(app_b.point)

      # Deleting an already-removed or never-existing workspace.
      assert {:error, :not_found} = VCT.delete_workspace(workspace.point)
      assert {:error, :not_found} = VCT.delete_workspace("vct:///workspaces/ghost")
    end
  end

  describe "workspace_for_path/1" do
    test "resolves a member path, a path inside a member, a member point and the workspace point",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")

      assert {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => a}], [])

      assert {:ok, by_path} = VCT.workspace_for_path(a)
      assert by_path.point == workspace.point
      assert by_path.slug == "Group"

      assert {:ok, inside} = VCT.workspace_for_path(Path.join(a, "src/auth"))
      assert inside.point == workspace.point

      assert {:ok, by_point} = VCT.workspace_for_path(app_a.point)
      assert by_point.point == workspace.point

      assert {:ok, by_workspace_point} = VCT.workspace_for_path(workspace.point)
      assert by_workspace_point.point == workspace.point

      assert {:error, :not_found} = VCT.workspace_for_path(Path.join(tmp, "elsewhere"))
      assert {:error, :not_found} = VCT.workspace_for_path("vct:///projects/ghost")
      assert {:error, :not_found} = VCT.workspace_for_path("vct:///workspaces/ghost")
      assert {:error, :not_found} = VCT.workspace_for_path("NoSuchWorkspace")
      assert {:error, :not_found} = VCT.workspace_for_path("")
    end

    test "prefers the most specific member path", %{tmp_dir: tmp} do
      start_stack(tmp)
      outer = dir!(Path.join(tmp, "outer"))
      inner = dir!(Path.join(outer, "inner"))

      assert {:ok, wide} = VCT.create_workspace("Wide", nil, [%{"path" => outer}], [])
      assert {:ok, narrow} = VCT.create_workspace("Narrow", nil, [%{"path" => inner}], [])

      assert {:ok, %{point: by_exact}} = VCT.workspace_for_path(inner)
      assert by_exact == narrow.point

      assert {:ok, %{point: by_descendant}} = VCT.workspace_for_path(Path.join(inner, "src"))
      assert by_descendant == narrow.point

      # A sibling directory under the WIDE member still answers the wide
      # workspace.
      assert {:ok, %{point: by_wide}} =
               VCT.workspace_for_path(Path.join(outer, "other/file.ex"))

      assert by_wide == wide.point
    end
  end

  describe "workspace_entries/1,2" do
    test "projects a workspace flat with its members in STORED order", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {b, app_b} = member_repo!(tmp, "app-b")
      {c, app_c} = member_repo!(tmp, "app-c")

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"path" => b}, %{"point" => app_c.point}],
                 []
               )

      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])

      assert entry.slug == "Group"
      assert entry.name == "Group"
      assert entry.description == nil
      assert entry.point == workspace.point
      # The materialized directory is computed SERVER-side against this stack's
      # VCT root.
      assert entry.path == Path.join([stack.vct_dir, "workspaces", "Group"])

      assert entry.members == [
               %{id: "app-a", role: "primary", name: "app-a", path: a, point: app_a.point},
               %{id: "app-b", role: "member", name: "app-b", path: b, point: app_b.point},
               %{id: "app-c", role: "member", name: "app-c", path: c, point: app_c.point}
             ]

      assert entry.missing == []
      assert entry.nested == []

      # The roster form and the single-workspace form agree.
      assert [roster] = VCT.workspace_entries()
      assert roster == entry
      assert [^roster] = VCT.workspace_entries(limit: 1)
    end

    test "reports unresolvable members as their STORED refs in missing", %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      # A real directory that is NOT a project link, and a point that no link
      # ever held: both are unresolvable, neither is dropped.
      orphan = dir!(Path.join(tmp, "orphan"))

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Group",
                 nil,
                 [%{"path" => a}, %{"path" => orphan}, %{"point" => "vct:///projects/ghost"}],
                 []
               )

      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])

      assert Enum.map(entry.members, & &1.id) == ["app-a"]
      assert entry.nested == []

      assert entry.missing == [
               %{"id" => "orphan", "role" => "member", "point" => nil, "path" => orphan},
               %{
                 "id" => "ghost",
                 "role" => "member",
                 "point" => "vct:///projects/ghost",
                 "path" => nil
               }
             ]

      # `workspace_members/1` reports the same fact in its link-struct shape.
      assert {:ok, %{missing: missing, nested: [], members: [_]}} =
               VCT.workspace_members(workspace.point)

      assert Enum.map(missing, & &1["id"]) == ["orphan", "ghost"]
    end

    test "reports a ref naming another workspace as nested, without expanding it", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      # The strict creation path refuses a workspace point, so the row is
      # seeded through the public store boundary — exactly the lenient-read
      # precedent of `vct_workspace_test.exs`.
      inner =
        Link.new("vct:///workspaces/Inner", nil,
          kind: "workspace",
          last_opened_at: ~U[2026-01-02 00:00:00Z]
        )

      outer = %{
        Link.new("vct:///workspaces/Outer", nil,
          kind: "workspace",
          last_opened_at: ~U[2026-01-02 00:00:01Z]
        )
        | members: [%{"point" => inner.point, "path" => nil}]
      }

      :ok = EvoGit.Store.save_vct_links(stack.store, [Link.to_map(inner), Link.to_map(outer)])
      restart_vct!(stack)

      assert {:ok, entry} = VCT.workspace_entries("Outer", [])

      assert entry.members == []
      assert entry.missing == []

      assert entry.nested == [
               %{
                 "id" => "Inner",
                 "role" => "primary",
                 "point" => "vct:///workspaces/Inner",
                 "path" => nil
               }
             ]

      # The roster never expands it either.
      assert Enum.sort(Enum.map(VCT.workspace_entries(), & &1.point)) ==
               ["vct:///workspaces/Inner", "vct:///workspaces/Outer"]
    end

    test "answers the single-workspace form by point and by bare name, with its error arms",
         %{tmp_dir: tmp} do
      start_stack(tmp)
      {a, app_a} = member_repo!(tmp, "app-a")
      {:ok, workspace} = VCT.create_workspace("Group", nil, [%{"path" => a}], [])

      assert {:ok, by_point} = VCT.workspace_entries(workspace.point, [])
      assert {:ok, by_name} = VCT.workspace_entries("Group", [])
      assert by_name == by_point

      assert {:error, :not_found} = VCT.workspace_entries("vct:///workspaces/ghost", [])
      assert {:error, :not_found} = VCT.workspace_entries("Ghost", [])
      assert {:error, :not_a_workspace} = VCT.workspace_entries(app_a.point, [])
      assert {:error, :invalid_point} = VCT.workspace_entries("vct://", [])
      assert {:error, :invalid_point} = VCT.workspace_entries(nil, [])
    end
  end

  describe "broadcast discipline" do
    test "emits exactly one {:vct_updated, node} per successful mutation", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")

      :ok = Phoenix.PubSub.subscribe(stack.pubsub, "vct")
      beam = node()

      assert {:ok, workspace} = VCT.create_workspace("Group", "first", [%{"path" => a}], [])
      assert_one_broadcast(beam)

      assert {:ok, _entry} = VCT.rename_workspace(workspace.point, "Renamed")
      assert_one_broadcast(beam)

      assert {:ok, _entry} = VCT.set_workspace_description(workspace.point, "second")
      assert_one_broadcast(beam)

      assert {:ok, entry} = VCT.add_workspace_member(workspace.point, %{"path" => b})
      assert_one_broadcast(beam)
      assert Enum.map(entry.members, & &1.id) == ["app-a", "app-b"]

      assert {:ok, entry} = VCT.reorder_workspace_members(workspace.point, ["app-b", "app-a"])
      assert_one_broadcast(beam)
      assert Enum.map(entry.members, & &1.id) == ["app-b", "app-a"]

      assert {:ok, entry} = VCT.remove_workspace_member(workspace.point, "app-b")
      assert_one_broadcast(beam)
      assert Enum.map(entry.members, & &1.id) == ["app-a"]

      assert :ok = VCT.delete_workspace(workspace.point)
      assert_one_broadcast(beam)
    end

    test "emits nothing for a no-op or a refused mutation", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      {a, _app_a} = member_repo!(tmp, "app-a")
      {b, _app_b} = member_repo!(tmp, "app-b")

      assert {:ok, workspace} = VCT.create_workspace("Group", "docs", [%{"path" => a}], [])
      assert {:ok, _entry} = VCT.add_workspace_member(workspace.point, %{"path" => b})

      :ok = Phoenix.PubSub.subscribe(stack.pubsub, "vct")

      # NO-OPs: the identical create payload, the same name, the same
      # description and the identical member order.
      assert {:ok, _} =
               VCT.create_workspace("Group", "docs", [%{"path" => a}, %{"path" => b}], [])

      assert {:ok, _} = VCT.rename_workspace(workspace.point, "Group")
      assert {:ok, _} = VCT.set_workspace_description(workspace.point, "docs")
      assert {:ok, _} = VCT.reorder_workspace_members(workspace.point, ["app-a", "app-b"])
      refute_receive {:vct_updated, _node}, 100

      # REFUSALS: every one of them leaves the table untouched.
      assert {:error, :member_exists} = VCT.add_workspace_member(workspace.point, %{"path" => b})

      assert {:error, :invalid_member_order} =
               VCT.reorder_workspace_members(workspace.point, ["app-b", "app-b"])

      assert {:error, :member_not_found} = VCT.remove_workspace_member(workspace.point, "ghost")

      assert {:error, :invalid_name} = VCT.rename_workspace(workspace.point, "   ")
      assert {:error, :no_members} = VCT.create_workspace("Empty", nil, [], [])

      assert {:error, :invalid_slug} =
               VCT.create_workspace("Slug", nil, [%{"path" => a}], slug: "a/b")

      assert {:error, :not_found} = VCT.delete_workspace("vct:///workspaces/ghost")
      refute_receive {:vct_updated, _node}, 100

      # Still exactly ONE workspace with exactly its two members.
      assert [%Link{point: point, members: members}] = VCT.workspaces()
      assert point == workspace.point
      assert Enum.map(members, & &1["id"]) == ["app-a", "app-b"]
    end
  end

  ## Helpers

  # Creates a MEMBER repository under the test's tmp dir AND registers it as a
  # project link, so a member ref naming either its point or its OS path
  # RESOLVES — an unlinked path is reported as `missing`, never as a rendered
  # member.
  defp member_repo!(tmp, name) do
    path = dir!(Path.join(tmp, name))
    {:ok, link} = VCT.link(path)
    {path, link}
  end

  # One successful mutation = ONE `{:vct_updated, node}` and nothing more.
  defp assert_one_broadcast(beam_node) do
    assert_receive {:vct_updated, ^beam_node}, 500
    refute_receive {:vct_updated, _node}, 100
  end

  # Restarts the stack's VCT so its read cache reloads from the store. Returns
  # the NEW server pid (the previous one is dead).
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
