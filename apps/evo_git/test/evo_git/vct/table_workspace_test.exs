defmodule EvoGit.VCT.TableWorkspaceTest do
  @moduledoc """
  Pure, BEAM-global-free: exercises the LINK-LIST rules for WORKSPACE links
  (predicates, cap, upsert, membership resolution) without a process, a data
  directory or a store, so `async: true`.
  """
  use ExUnit.Case, async: true

  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path
  alias EvoGit.VCT.Table

  @ws_point "vct:///workspaces/frontend"
  @now ~U[2026-05-01 00:00:00Z]

  defp file_link(point, path, opened \\ nil), do: Link.new(point, path, last_opened_at: opened)

  defp workspace(point \\ @ws_point, members \\ [], description \\ nil) do
    Link.new(point, nil,
      kind: "workspace",
      members: members,
      description: description,
      last_opened_at: @now
    )
  end

  describe "workspace_point?/1" do
    test "is true for a workspace point as a string or a %Path{}" do
      assert Table.workspace_point?(@ws_point)
      assert Table.workspace_point?("vct:///workspaces/frontend/")
      assert Table.workspace_point?("vct:///workspaces/deep/nested")
      assert Table.workspace_point?(%Path{segments: ["workspaces", "frontend"]})
      assert Table.workspace_point?(Path.parse!(@ws_point))
    end

    test "is false for everything else — never raising" do
      for other <- [
            nil,
            :nope,
            123,
            %{},
            "",
            "garbage",
            "vct://host/workspaces/frontend",
            "vct:///workspaces",
            "vct:///",
            "vct:///projects/foo",
            "vct:///projects",
            "vct:///genesis-source",
            %Path{segments: []},
            %Path{segments: ["projects", "foo"]},
            %Path{segments: ["workspaces"]}
          ] do
        refute Table.workspace_point?(other), "expected false for #{inspect(other)}"
      end
    end
  end

  describe "workspace_links/1" do
    test "keeps workspace links only, preserving order" do
      first = workspace("vct:///workspaces/a")
      project = file_link("vct:///projects/p", "/p")
      second = workspace("vct:///workspaces/b")

      assert Table.workspace_links([first, project, second]) == [first, second]
      assert Table.workspace_links([project]) == []
      assert Table.workspace_links([]) == []
      assert Table.workspace_links(:nope) == []
    end
  end

  describe "reserved?/1 and project_link?/1" do
    test "a workspace point is neither a project link nor reserved" do
      refute Table.project_link?(@ws_point)
      refute Table.reserved?(@ws_point)
      refute Table.reserved?(%Path{segments: ["workspaces", "frontend"]})
    end

    test "project and reserved points keep their old classification" do
      assert Table.project_link?("vct:///projects/foo")
      refute Table.reserved?("vct:///projects/foo")

      assert Table.reserved?("vct:///genesis-source")
      assert Table.reserved?("vct:///")
      assert Table.reserved?("vct:///projects")
      refute Table.project_link?("vct:///genesis-source")
    end

    test "garbage is neither reserved nor a project link" do
      for other <- [nil, "garbage", 42, %{}] do
        refute Table.reserved?(other)
        refute Table.project_link?(other)
      end
    end
  end

  describe "enforce_cap/2 — workspaces are spared" do
    test "the cap counts projects only, so a workspace survives and keeps its position" do
      oldest = file_link("vct:///projects/oldest", "/p/oldest", ~U[2020-01-01 00:00:00Z])
      ws = workspace()
      middle = file_link("vct:///projects/middle", "/p/middle", ~U[2022-01-01 00:00:00Z])
      newest = file_link("vct:///projects/newest", "/p/newest", ~U[2024-01-01 00:00:00Z])

      links = [oldest, ws, middle, newest]

      assert Table.enforce_cap(links, 1) == [ws, newest]
      assert Table.enforce_cap(links, 2) == [ws, middle, newest]
      assert Table.enforce_cap(links, 10) == links
    end

    test "workspaces alone are never evicted" do
      one = workspace("vct:///workspaces/one")
      two = workspace("vct:///workspaces/two")

      assert Table.enforce_cap([one, two], 1) == [one, two]
      assert Table.enforce_cap([one, two], 0) == [one, two]
    end
  end

  describe "upsert_workspace/6" do
    test "appends a new workspace and never applies the cap" do
      a = file_link("vct:///projects/a", "/p/a", ~U[2024-01-01 00:00:00Z])
      b = file_link("vct:///projects/b", "/p/b", ~U[2024-02-01 00:00:00Z])

      assert {:ok, links, link} =
               Table.upsert_workspace(
                 [a, b],
                 @ws_point,
                 "Frontend",
                 [%{path: "/p/a"}],
                 "desc",
                 @now
               )

      assert Enum.map(links, & &1.point) == ["vct:///projects/a", "vct:///projects/b", @ws_point]
      assert link.point == @ws_point
      assert link.kind == "workspace"
      assert link.path == nil
      assert link.name == "Frontend"
      assert link.description == "desc"
      assert link.last_opened_at == @now

      assert link.members == [
               %{"id" => "a", "role" => "primary", "point" => nil, "path" => "/p/a"}
             ]

      assert Link.workspace?(link)
    end

    test "replaces the row at the point IN PLACE, keeping its list position" do
      first = file_link("vct:///projects/first", "/p/first")
      old_ws = workspace(@ws_point, [%{path: "/p/first"}], "Old")
      last = file_link("vct:///projects/last", "/p/last")

      later = ~U[2026-06-01 00:00:00Z]

      assert {:ok, links, link} =
               Table.upsert_workspace(
                 [first, old_ws, last],
                 @ws_point,
                 "New name",
                 [%{point: "vct:///projects/last"}, %{path: "/p/first/"}],
                 "New description",
                 later
               )

      assert Enum.map(links, & &1.point) ==
               ["vct:///projects/first", @ws_point, "vct:///projects/last"]

      assert Enum.at(links, 1) == link
      assert link.name == "New name"
      assert link.description == "New description"
      assert link.last_opened_at == later

      assert link.members == [
               %{
                 "id" => "last",
                 "role" => "primary",
                 "point" => "vct:///projects/last",
                 "path" => nil
               },
               %{"id" => "first", "role" => "member", "point" => nil, "path" => "/p/first"}
             ]
    end

    test "defaults the timestamp to now and drops a blank name/description" do
      assert {:ok, _links, link} = Table.upsert_workspace([], @ws_point, "  ", [], "   ")
      assert %DateTime{} = link.last_opened_at
      assert link.name == nil
      assert link.description == nil
      assert link.members == []
    end

    test "refuses a non-workspace or invalid point" do
      for point <- ["vct:///projects/foo", "vct:///workspaces", "nope", nil] do
        assert Table.upsert_workspace([], point, "X", [], nil, @now) == {:error, :invalid_point}
      end
    end

    test "refuses invalid members and a non-list link list" do
      assert Table.upsert_workspace([], @ws_point, "X", [%{path: "relative"}], nil, @now) ==
               {:error, {:invalid_member, %{path: "relative"}}}

      assert Table.upsert_workspace([], @ws_point, "X", [%{point: "vct:///workspaces/o"}], nil) ==
               {:error, {:member_is_workspace, "vct:///workspaces/o"}}

      assert Table.upsert_workspace([], @ws_point, "X", :nope, nil) ==
               {:error, :invalid_members}

      assert Table.upsert_workspace(:nope, @ws_point, "X", [], nil) == {:error, :invalid_links}
    end

    test "does not affect file links and leaves the input list untouched" do
      a = file_link("vct:///projects/a", "/p/a")
      links = [a]

      assert {:ok, updated, _ws} = Table.upsert_workspace(links, @ws_point, "WS", [], nil, @now)
      assert links == [a]
      assert Enum.at(updated, 0) == a
    end
  end

  describe "member_link/2" do
    test "resolves point-first, so a stale path never wins" do
      stale = file_link("vct:///projects/stale", "/old/path")
      fresh = file_link("vct:///projects/fresh", "/new/path")

      assert Table.member_link([stale, fresh], %{
               point: "vct:///projects/fresh",
               path: "/old/path"
             }) == {:ok, fresh}
    end

    test "falls back to the exact normalized OS path when the point does not resolve" do
      offline = file_link("vct:///projects/offline", "/src/offline")

      assert Table.member_link([offline], %{point: "vct:///projects/gone", path: "/src/offline/"}) ==
               {:ok, offline}

      assert Table.member_link([offline], %{path: "/src/offline"}) == {:ok, offline}
    end

    test "is :missing when nothing resolves (existence is never required)" do
      links = [file_link("vct:///projects/a", "/p/a")]

      assert Table.member_link(links, %{path: "/does/not/exist"}) == :missing
      assert Table.member_link(links, %{point: "vct:///projects/nope"}) == :missing
      assert Table.member_link([], %{path: "/p/a"}) == :missing
    end

    test "is :nested when the member resolves to a workspace" do
      links = [workspace("vct:///workspaces/other", [%{path: "/p/a"}])]

      assert Table.member_link(links, %{point: "vct:///workspaces/other"}) == :nested
    end

    test "is :missing for an invalid member ref and for a non-list" do
      assert Table.member_link([], %{}) == :missing
      assert Table.member_link([], "nope") == :missing
      assert Table.member_link(:nope, %{path: "/p/a"}) == :missing
    end
  end

  describe "workspaces_containing/3" do
    setup do
      project = file_link("vct:///projects/foo", "/p/foo")
      offline = file_link("vct:///projects/offline", "/p/offline")

      by_point = workspace("vct:///workspaces/by-point", [%{point: "vct:///projects/foo"}])
      by_path = workspace("vct:///workspaces/by-path", [%{path: "/p/foo/"}])
      by_resolution = workspace("vct:///workspaces/by-resolution", [%{path: "/p/offline"}])
      unrelated = workspace("vct:///workspaces/unrelated", [%{point: "vct:///projects/other"}])

      %{
        links: [by_point, project, by_path, offline, by_resolution, unrelated],
        by_point: by_point,
        by_path: by_path,
        by_resolution: by_resolution
      }
    end

    test "matches a member point and a member path", %{links: links} = ctx do
      assert Table.workspaces_containing(links, "vct:///projects/foo", nil) ==
               [ctx.by_point, ctx.by_path]

      assert Table.workspaces_containing(links, "vct:///projects/foo", "/p/foo") ==
               [ctx.by_point, ctx.by_path]
    end

    test "matches a path-only member whose link resolves to the point",
         %{links: links} = ctx do
      assert Table.workspaces_containing(links, "vct:///projects/offline", nil) ==
               [ctx.by_resolution]
    end

    test "preserves input order and ignores nil inputs", %{links: links} = ctx do
      assert Table.workspaces_containing(links, nil, nil) == []

      forward = Table.workspaces_containing(links, "vct:///projects/foo", nil)
      reversed = Table.workspaces_containing(Enum.reverse(links), "vct:///projects/foo", nil)

      assert forward == [ctx.by_point, ctx.by_path]
      assert reversed == Enum.reverse(forward)
    end

    test "is [] when nothing matches or the list is not a list", %{links: links} do
      assert Table.workspaces_containing(links, "vct:///projects/nowhere", "/nowhere") == []
      assert Table.workspaces_containing(:nope, "vct:///projects/foo", "/p/foo") == []
    end

    test "returns WORKSPACE links only", %{links: links} do
      assert Enum.all?(
               Table.workspaces_containing(links, "vct:///projects/foo", "/p/foo"),
               &Link.workspace?/1
             )
    end
  end

  describe "find_by_os_path/2 and link_for_path/2 — nil-path workspaces" do
    test "ignore a workspace without raising" do
      ws = workspace()
      project = file_link("vct:///projects/foo", "/src/foo")

      assert Table.find_by_os_path([ws, project], "/src/foo") == project
      assert Table.find_by_os_path([ws, project], "/elsewhere") == nil
      assert Table.find_by_os_path([ws], "/src/foo") == nil

      assert Table.link_for_path([ws, project], "/src/foo/src/auth.ex") == project
      assert Table.link_for_path([ws, project], "/elsewhere") == nil
      assert Table.link_for_path([ws], "/src/foo") == nil
    end

    test "keep the longest-prefix rule for file links" do
      outer = file_link("vct:///projects/outer", "/src")
      inner = file_link("vct:///projects/inner", "/src/inner")
      ws = workspace()

      links = [ws, outer, inner]

      assert Table.link_for_path(links, "/src/inner/deep/file.ex") == inner
      assert Table.link_for_path(links, "/src/other/file.ex") == outer
      assert Table.link_for_path(links, "/srcinner") == nil
    end
  end

  describe "ensure_link/4 — workspace points are refused" do
    test "a workspace point is never a file link" do
      assert Table.ensure_link([], @ws_point, "/src/foo", nil) == {:error, :invalid_point}

      assert Table.ensure_link([], "vct:///workspaces/deep/one", "/src/foo", nil) ==
               {:error, :invalid_point}
    end
  end
end
