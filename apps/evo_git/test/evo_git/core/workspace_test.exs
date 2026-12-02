defmodule EvoGit.Core.WorkspaceTest do
  @moduledoc """
  Pure-function unit tests for `EvoGit.Core.Workspace`: construction from a
  VCT entry / a persisted task opt, the STRING-keyed `to_map/1` round-trip, and
  the workspace-RELATIVE member scope (`members_for_node_path/2`).

  `async: true` — every case is a pure function over in-memory values; no
  filesystem, no process, no VCT server.
  """
  use ExUnit.Case, async: true

  alias EvoGit.Core.Workspace
  alias EvoGit.Core.Workspace.Member

  defp entry do
    %{
      point: "vct:///workspaces/acme",
      slug: "acme",
      name: "Acme",
      description: "Two repositories",
      path: "/data/vct/workspaces/acme",
      members: [
        %{
          id: "alpha",
          role: "primary",
          name: "alpha",
          path: "/repos/alpha",
          point: "vct:///projects/alpha"
        },
        %{id: "beta", role: "member", name: "beta", path: "/repos/beta", point: nil}
      ]
    }
  end

  describe "from_entry/1" do
    test "builds the workspace and its ordered members from atom-keyed entry" do
      workspace = Workspace.from_entry(entry())

      assert workspace.point == "vct:///workspaces/acme"
      assert workspace.slug == "acme"
      assert workspace.name == "Acme"
      assert workspace.description == "Two repositories"
      assert workspace.path == "/data/vct/workspaces/acme"
      assert Workspace.member_ids(workspace) == ["alpha", "beta"]

      assert %Member{
               id: "alpha",
               role: "primary",
               path: "/repos/alpha",
               point: "vct:///projects/alpha"
             } =
               Workspace.member(workspace, "alpha")

      assert %Member{id: "beta", role: "member", point: nil} = Workspace.member(workspace, "beta")
    end

    test "accepts a STRING-keyed map (a decoded persisted opt) too" do
      string_keyed =
        entry()
        |> Enum.map(fn {key, value} -> {Atom.to_string(key), value} end)
        |> Map.new()

      workspace = Workspace.from_entry(string_keyed)
      assert Workspace.member_ids(workspace) == ["alpha", "beta"]
      assert Workspace.describe(workspace) == "workspace 'Acme' (vct:///workspaces/acme)"
    end

    test "drops a member with no resolved path and derives a missing id from the basename" do
      workspace =
        Workspace.from_entry(%{
          point: "vct:///workspaces/solo",
          members: [
            %{path: "/repos/solo-repo", role: "primary"},
            %{id: "unresolved", path: nil, role: "member"}
          ]
        })

      assert Workspace.member_ids(workspace) == ["solo-repo"]
      assert %Member{role: "primary", name: "solo-repo"} = Workspace.primary(workspace)
    end

    test "derives the role from POSITION when it is absent" do
      workspace =
        Workspace.from_entry(%{
          point: "vct:///workspaces/acme",
          members: [
            %{id: "first", path: "/repos/first"},
            %{id: "second", path: "/repos/second"}
          ]
        })

      assert Workspace.member(workspace, "first").role == "primary"
      assert Workspace.member(workspace, "second").role == "member"
    end

    test "anything that is not a map answers an EMPTY workspace, never a raise" do
      empty = Workspace.from_entry(:garbage)

      assert empty.point == ""
      assert empty.slug == ""
      assert empty.name == ""
      assert empty.members == []
    end
  end

  describe "to_map/1 + from_opts/1" do
    test "to_map/1 uses exactly the documented STRING keys" do
      map = Workspace.to_map(Workspace.from_entry(entry()))

      assert map["point"] == "vct:///workspaces/acme"
      assert map["slug"] == "acme"
      assert map["name"] == "Acme"
      assert map["description"] == "Two repositories"
      assert map["path"] == "/data/vct/workspaces/acme"

      assert [%{"id" => "alpha", "role" => "primary", "name" => "alpha"} | _] = map["members"]

      assert Map.keys(hd(map["members"])) |> Enum.sort() == [
               "id",
               "name",
               "path",
               "point",
               "role"
             ]
    end

    test "from_opts/1 round-trips a persisted string-keyed map" do
      original = Workspace.from_entry(entry())
      restored = Workspace.from_opts(Workspace.to_map(original))

      assert restored.point == original.point
      assert restored.members == original.members
    end

    test "from_opts/1 is TOTAL: nil and map-less values mean 'not a workspace'" do
      assert Workspace.from_opts(nil) == nil
      assert Workspace.from_opts(:garbage) == nil
      assert Workspace.from_opts(%{}) == nil
      assert Workspace.from_opts(%{"point" => nil}) == nil
      assert %Workspace{} = Workspace.from_opts(Workspace.from_entry(entry()))
    end
  end

  describe "run?/1" do
    test "is false for nil, false, an empty map and a keyword/opt list" do
      refute Workspace.run?(nil)
      refute Workspace.run?(false)
      refute Workspace.run?(%{})
      refute Workspace.run?(workspace: false)
      refute Workspace.run?([])
    end

    test "is false for a map with no usable point and for junk" do
      refute Workspace.run?(%{"point" => nil})
      refute Workspace.run?(%{"point" => "   "})
      refute Workspace.run?(:garbage)
    end

    test "is true for a %Workspace{} and for the STRING-keyed map shape" do
      workspace = Workspace.from_entry(entry())
      assert Workspace.run?(workspace)
      assert Workspace.run?(Workspace.to_map(workspace))
    end

    test "is true for the atom-keyed entry map too" do
      assert Workspace.run?(entry())
    end
  end

  describe "primary/1, member/2, member_ids/1" do
    test "primary/1 finds the primary role, else the first member" do
      workspace = Workspace.from_entry(entry())
      assert Workspace.primary(workspace).id == "alpha"

      no_primary =
        Workspace.from_entry(%{
          point: "vct:///workspaces/x",
          members: [%{id: "only", role: "member", path: "/repos/only"}]
        })

      assert Workspace.primary(no_primary).id == "only"
      assert Workspace.primary(%Workspace{point: "p", slug: "s", name: "n"}) == nil
      assert Workspace.primary(:garbage) == nil
    end

    test "member/2 and member_ids/1 are total" do
      workspace = Workspace.from_entry(entry())
      assert Workspace.member(workspace, "missing") == nil
      assert Workspace.member(:garbage, "alpha") == nil
      assert Workspace.member_ids(:garbage) == []
    end
  end

  describe "members_for_node_path/2 (workspace-relative member scope)" do
    setup do
      %{workspace: Workspace.from_entry(entry())}
    end

    test "the workspace root reaches EVERY member", %{workspace: workspace} do
      for path <- [nil, "", ".", "./"] do
        assert Enum.map(Workspace.members_for_node_path(workspace, path), & &1.id) == [
                 "alpha",
                 "beta"
               ]
      end
    end

    test "a member-scoped node path reaches exactly that member", %{workspace: workspace} do
      for path <- ["./alpha", "./alpha/src", "./alpha/src/auth.ex", "alpha/src"] do
        assert Enum.map(Workspace.members_for_node_path(workspace, path), & &1.id) == ["alpha"]
      end

      assert Enum.map(Workspace.members_for_node_path(workspace, "./beta/docs"), & &1.id) == [
               "beta"
             ]
    end

    test "a first segment that is NOT a member id reaches NO member", %{workspace: workspace} do
      # ONE rule shared with `EvoGit.Core.ContextNode`: a node path whose first
      # segment is not a member id belongs to no member at all, so it renders no
      # member context and reaches no member scope.
      for path <- ["./docs", "./docs/x.md", "docs"] do
        assert Workspace.members_for_node_path(workspace, path) == []
        assert Workspace.scope_for_node_path(workspace, path) == :unknown_member
      end
    end

    test "scope_for_node_path/2 is the ONE rule ContextNode splits on", %{workspace: workspace} do
      assert Workspace.scope_for_node_path(workspace, "./") == :workspace_root

      assert Workspace.scope_for_node_path(workspace, "./alpha/src") ==
               {:member, "alpha", "src"}

      assert Workspace.scope_for_node_path(workspace, "./alpha") == {:member, "alpha", ""}
      assert Workspace.scope_for_node_path(workspace, "./gamma/src") == :unknown_member
      assert Workspace.scope_for_node_path(:garbage, "./alpha") == :unknown_member
    end

    test "scope maths are total over the live spec's workspace struct too", %{
      workspace: workspace
    } do
      assert Workspace.scope_for_node_path(workspace, ".\\beta\\src") == {:member, "beta", "src"}
    end

    test "Windows-style separators scope the same way", %{workspace: workspace} do
      assert Enum.map(Workspace.members_for_node_path(workspace, ".\\beta\\src"), & &1.id) == [
               "beta"
             ]
    end

    test "a non-workspace value reaches nothing", %{workspace: _workspace} do
      assert Workspace.members_for_node_path(:garbage, "./alpha") == []
    end
  end

  describe "point?/1 and describe/1" do
    test "point?/1 accepts only a workspace point" do
      assert Workspace.point?("vct:///workspaces/acme")
      refute Workspace.point?("vct:///projects/acme")
      refute Workspace.point?("vct:///genesis-source")
      refute Workspace.point?("vct:garbage")
      refute Workspace.point?(nil)
    end

    test "describe/1 is a total human label" do
      assert Workspace.describe(Workspace.from_entry(entry())) ==
               "workspace 'Acme' (vct:///workspaces/acme)"

      assert Workspace.describe(:garbage) == "workspace '(unknown)'"
    end
  end
end
