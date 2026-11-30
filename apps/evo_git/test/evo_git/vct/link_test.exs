defmodule EvoGit.VCT.LinkTest do
  @moduledoc """
  Pure, BEAM-global-free: exercises the link value object only (workspace
  links added beside the unchanged `"git"` kind), so `async: true`.
  """
  use ExUnit.Case, async: true

  alias EvoGit.VCT.Link

  @workspace_point "vct:///workspaces/frontend"

  describe "new/3 — file links" do
    test "builds a file link from a point and an absolute path" do
      link = Link.new("vct:///projects/foo", "/src/foo")

      assert %Link{} = link
      assert link.point == "vct:///projects/foo"
      assert link.path == "/src/foo"
      assert link.name == "foo"
      assert link.kind == "git"
      refute Link.workspace?(link)
      assert link.members == []
      assert link.description == nil
    end

    test "accepts a %Path{}, a name and an explicit timestamp" do
      now = ~U[2026-01-02 03:04:05Z]

      link =
        Link.new(EvoGit.VCT.Path.parse!("vct:///projects/foo/"), "/src/foo",
          name: "Foo",
          last_opened_at: now
        )

      assert link.point == "vct:///projects/foo"
      assert link.name == "Foo"
      assert link.last_opened_at == now
    end

    test "raises without a non-empty path" do
      for path <- [nil, "", 123] do
        assert_raise ArgumentError, ~r/invalid VCT link path/, fn ->
          Link.new("vct:///projects/foo", path)
        end
      end
    end

    test "raises on an invalid point" do
      assert_raise ArgumentError, ~r/invalid VCT URL/, fn ->
        Link.new("nope", "/src/foo")
      end
    end

    test "raises for a workspace point used as a file link" do
      assert_raise ArgumentError, ~r/workspace point is never a file link/, fn ->
        Link.new(@workspace_point, "/src/foo")
      end
    end
  end

  describe "new/3 — workspace links" do
    test "builds a path-less workspace with ordered members and a description" do
      members = [
        %{"point" => "vct:///projects/foo"},
        %{path: "/src/bar/"}
      ]

      link =
        Link.new(@workspace_point, nil,
          kind: "workspace",
          members: members,
          description: "Two repos, one feature",
          last_opened_at: ~U[2026-02-03 00:00:00Z]
        )

      assert link.point == @workspace_point
      assert link.path == nil
      assert link.kind == "workspace"
      assert Link.workspace?(link)
      assert link.name == "frontend"
      assert link.description == "Two repos, one feature"
      assert link.last_opened_at == ~U[2026-02-03 00:00:00Z]

      # Creation mints the id from the member repository's directory name (the
      # ref's own path basename, else the point's last segment) and the role by
      # position.
      assert link.members == [
               %{
                 "id" => "foo",
                 "role" => "primary",
                 "point" => "vct:///projects/foo",
                 "path" => nil
               },
               %{"id" => "bar", "role" => "member", "point" => nil, "path" => "/src/bar"}
             ]
    end

    test "defaults members to [] and description to nil" do
      link = Link.new(@workspace_point, nil, kind: "workspace")

      assert link.members == []
      assert link.description == nil
      assert %DateTime{} = link.last_opened_at
    end

    test "keeps a member order that differs from the alphabetical one" do
      link =
        Link.new(@workspace_point, nil,
          kind: "workspace",
          members: [%{path: "/z/last"}, %{path: "/a/first"}, %{point: "vct:///projects/m"}]
        )

      assert Enum.map(link.members, &(&1["path"] || &1["point"])) ==
               ["/z/last", "/a/first", "vct:///projects/m"]
    end

    test "raises when a workspace carries an OS path" do
      assert_raise ArgumentError, ~r/invalid VCT workspace path/, fn ->
        Link.new(@workspace_point, "/src/foo", kind: "workspace")
      end
    end

    test "raises for a non-workspace point" do
      for point <- ["vct:///projects/foo", "vct:///workspaces", "vct:///genesis-source"] do
        assert_raise ArgumentError, ~r/invalid VCT workspace point/, fn ->
          Link.new(point, nil, kind: "workspace")
        end
      end
    end

    test "raises with a descriptive message on an invalid member" do
      assert_raise ArgumentError, ~r/workspaces never nest/, fn ->
        Link.new(@workspace_point, nil,
          kind: "workspace",
          members: [%{point: "vct:///workspaces/other"}]
        )
      end

      assert_raise ArgumentError, ~r/invalid VCT workspace member/, fn ->
        Link.new(@workspace_point, nil, kind: "workspace", members: [%{path: "relative/path"}])
      end

      assert_raise ArgumentError, ~r/invalid VCT workspace members/, fn ->
        Link.new(@workspace_point, nil, kind: "workspace", members: :nope)
      end
    end
  end

  describe "normalize_members/1" do
    test "normalizes point-only, path-only and both-key members" do
      assert Link.normalize_members([
               %{"point" => "vct:///projects/foo"},
               %{"path" => "/src/bar"},
               %{"point" => "vct:///projects/baz", "path" => "/src/qux"}
             ]) ==
               {:ok,
                [
                  %{
                    "id" => "foo",
                    "role" => "primary",
                    "point" => "vct:///projects/foo",
                    "path" => nil
                  },
                  %{"id" => "bar", "role" => "member", "point" => nil, "path" => "/src/bar"},
                  %{
                    "id" => "qux",
                    "role" => "member",
                    "point" => "vct:///projects/baz",
                    "path" => "/src/qux"
                  }
                ]}
    end

    test "mints a sanitized, collision-suffixed id per member in stored order" do
      assert {:ok, members} =
               Link.normalize_members([
                 %{point: "vct:///projects/deep/alpha"},
                 %{path: "/work/beta/"},
                 %{path: "/other/alpha"},
                 %{path: "/work/alpha"},
                 %{path: "/work/alpha"}
               ])

      assert Enum.map(members, & &1["id"]) == ["alpha", "beta", "alpha-2", "alpha-3", "alpha-4"]

      assert Enum.map(members, & &1["role"]) == [
               "primary",
               "member",
               "member",
               "member",
               "member"
             ]
    end

    test "accepts atom-keyed members" do
      assert {:ok, [%{"point" => "vct:///projects/foo", "path" => nil}]} =
               Link.normalize_members([%{point: "vct:///projects/foo"}])

      assert {:ok, [%{"point" => nil, "path" => "/src/bar"}]} =
               Link.normalize_members([%{path: "/src/bar"}])
    end

    test "canonicalizes the point and normalizes the path" do
      assert {:ok, [member]} =
               Link.normalize_members([
                 %{point: "vct:////projects//foo/", path: "  /src/bar///  "}
               ])

      assert member == %{
               "id" => "bar",
               "role" => "primary",
               "point" => "vct:///projects/foo",
               "path" => "/src/bar"
             }
    end

    test "preserves order and does not collapse duplicates" do
      assert {:ok, members} =
               Link.normalize_members([
                 %{path: "/z"},
                 %{path: "/z"},
                 %{path: "/a"}
               ])

      # Duplicates are kept (order is significant) but their ids are deduped
      # inside this one workspace, so each member stays addressable.
      assert members == [
               %{"id" => "z", "role" => "primary", "point" => nil, "path" => "/z"},
               %{"id" => "z-2", "role" => "member", "point" => nil, "path" => "/z"},
               %{"id" => "a", "role" => "member", "point" => nil, "path" => "/a"}
             ]
    end

    test "accepts an empty list and a %Path{} point" do
      assert Link.normalize_members([]) == {:ok, []}

      assert {:ok, [%{"point" => "vct:///projects/foo", "path" => nil}]} =
               Link.normalize_members([%{point: EvoGit.VCT.Path.parse!("vct:///projects/foo")}])
    end

    test "tolerates an unlinked member (existence is never required)" do
      assert {:ok, [%{"point" => nil, "path" => "/does/not/exist"}]} =
               Link.normalize_members([%{path: "/does/not/exist"}])
    end

    test "refuses a workspace member" do
      assert Link.normalize_members([%{point: "vct:///workspaces/other"}]) ==
               {:error, {:member_is_workspace, "vct:///workspaces/other"}}

      assert Link.normalize_members([
               %{path: "/src/ok"},
               %{point: "vct:///workspaces/deep/nested"}
             ]) == {:error, {:member_is_workspace, "vct:///workspaces/deep/nested"}}
    end

    test "refuses an invalid member" do
      relative = %{path: "relative/path"}
      blank = %{path: "  "}
      non_binary = %{path: 42}
      garbage_point = %{point: "not-a-vct-url"}
      empty_map = %{}
      nil_both = %{point: nil, path: nil}

      for ref <- [relative, blank, non_binary, garbage_point, empty_map, nil_both, "nope", nil] do
        assert Link.normalize_members([ref]) == {:error, {:invalid_member, ref}}
      end
    end

    test "refuses a non-list" do
      assert Link.normalize_members(nil) == {:error, :invalid_members}

      assert Link.normalize_members(%{point: "vct:///projects/foo"}) ==
               {:error, :invalid_members}

      assert Link.normalize_members("/src/foo") == {:error, :invalid_members}
    end
  end

  describe "member/1" do
    test "returns a re-encodable, STRING-keyed, both-keys map" do
      assert Link.member(%{point: "vct:///projects/foo"}) ==
               {:ok, %{"point" => "vct:///projects/foo", "path" => nil}}

      assert Link.member(%{"path" => "/src/bar"}) ==
               {:ok, %{"point" => nil, "path" => "/src/bar"}}

      assert {:ok, member} = Link.member(%{point: "vct:///projects/foo", path: "/src/bar"})
      assert Map.keys(member) |> Enum.sort() == ["path", "point"]
      assert member == %{"point" => "vct:///projects/foo", "path" => "/src/bar"}
    end

    test "is usable on its own output (idempotent)" do
      assert {:ok, member} = Link.member(%{point: "vct:///projects/foo"})
      assert Link.member(member) == {:ok, member}
    end

    test "rejects non-maps" do
      assert Link.member("vct:///projects/foo") ==
               {:error, {:invalid_member, "vct:///projects/foo"}}
    end
  end

  describe "workspace?/1" do
    test "is a total predicate over the struct" do
      workspace = Link.new(@workspace_point, nil, kind: "workspace")
      project = Link.new("vct:///projects/foo", "/src/foo")
      reserved = Link.new("vct:///genesis-source", "/src/genesis-source")

      assert Link.workspace?(workspace)
      refute Link.workspace?(project)
      refute Link.workspace?(reserved)

      for other <- [nil, %{}, "vct:///workspaces/frontend", %Link{kind: "other"}] do
        refute Link.workspace?(other)
      end
    end
  end

  describe "from_map/1 and to_map/1" do
    test "round-trips a workspace with a nil path, members and a description" do
      map = %{
        "point" => @workspace_point,
        "path" => nil,
        "name" => "Frontend",
        "kind" => "workspace",
        "last_opened_at" => "2026-03-04T05:06:07Z",
        "members" => [
          %{"point" => "vct:///projects/foo", "path" => nil},
          %{"point" => nil, "path" => "/src/bar"}
        ],
        "description" => "Feature workspace"
      }

      assert {:ok, link} = Link.from_map(map)
      assert link.path == nil
      assert link.kind == "workspace"
      assert link.description == "Feature workspace"

      # Loading is LENIENT: a stored member keeps its own id/role verbatim, so
      # this legacy row decodes with both still nil (resolution derives them).
      assert link.members == [
               %{"id" => nil, "role" => nil, "point" => "vct:///projects/foo", "path" => nil},
               %{"id" => nil, "role" => nil, "point" => nil, "path" => "/src/bar"}
             ]

      assert %DateTime{} = link.last_opened_at

      encoded = Link.to_map(link)
      assert encoded["path"] == nil
      assert encoded["kind"] == "workspace"
      assert encoded["members"] == link.members
      assert encoded["description"] == "Feature workspace"
      assert {:ok, ^link} = Link.from_map(encoded)
    end

    test "decodes a workspace without path/members/description keys" do
      assert {:ok, link} =
               Link.from_map(%{"point" => @workspace_point, "kind" => "workspace"})

      assert link.path == nil
      assert link.members == []
      assert link.description == nil
      assert link.name == "frontend"
    end

    test "decodes atom-keyed member maps on a workspace row" do
      assert {:ok, link} =
               Link.from_map(%{
                 point: @workspace_point,
                 kind: "workspace",
                 members: [%{point: "vct:///projects/foo"}]
               })

      assert link.members == [
               %{"id" => nil, "role" => nil, "point" => "vct:///projects/foo", "path" => nil}
             ]
    end

    test "keeps a stored id/role VERBATIM and round-trips all four keys" do
      assert {:ok, link} =
               Link.from_map(%{
                 "point" => @workspace_point,
                 "kind" => "workspace",
                 "members" => [
                   %{"id" => "frontend", "role" => "primary", "point" => "vct:///projects/foo"},
                   %{"id" => "odd id", "role" => "member", "path" => "/src/bar"}
                 ]
               })

      # Not re-sanitized and not re-minted: a persisted id is stable.
      assert link.members == [
               %{
                 "id" => "frontend",
                 "role" => "primary",
                 "point" => "vct:///projects/foo",
                 "path" => nil
               },
               %{"id" => "odd id", "role" => "member", "point" => nil, "path" => "/src/bar"}
             ]

      assert Link.to_map(link)["members"] == link.members
      assert {:ok, ^link} = Link.from_map(Link.to_map(link))
    end

    test "still decodes an old-style git map without members/description" do
      map = %{
        "point" => "vct:///projects/foo",
        "path" => "/src/foo",
        "name" => "Foo",
        "kind" => "git",
        "last_opened_at" => nil
      }

      assert {:ok, link} = Link.from_map(map)
      assert link.members == []
      assert link.description == nil
      assert link.last_opened_at == nil

      encoded = Link.to_map(link)
      assert encoded["members"] == []
      assert encoded["description"] == nil
      assert encoded["path"] == "/src/foo"
      assert encoded["last_opened_at"] == nil
      assert {:ok, ^link} = Link.from_map(encoded)
    end

    test "an absent path decodes to nil (workspace) but a blank path does not" do
      assert {:ok, %Link{path: nil}} =
               Link.from_map(%{"point" => @workspace_point, "kind" => "workspace"})

      assert {:error, :invalid_path} =
               Link.from_map(%{"point" => @workspace_point, "path" => ""})

      assert {:error, :invalid_path} =
               Link.from_map(%{"point" => @workspace_point, "path" => 42})
    end

    test "loading PRESERVES a nested or unusable member (only creation refuses it)" do
      # Loading is LENIENT: a hand-written/legacy/corrupted row must survive the
      # store round trip so resolution can report `nested` / `missing`; the
      # strict validator is the CREATION path only.
      nested = %{
        "point" => @workspace_point,
        "kind" => "workspace",
        "members" => [%{"point" => "vct:///workspaces/other", "path" => nil}]
      }

      assert {:ok, %Link{members: [nested_member]} = link} = Link.from_map(nested)

      assert nested_member == %{
               "id" => nil,
               "role" => nil,
               "point" => "vct:///workspaces/other",
               "path" => nil
             }

      assert Link.to_map(link)["members"] == [nested_member]
      assert {:ok, ^link} = Link.from_map(Link.to_map(link))

      unusable = %{
        "point" => @workspace_point,
        "kind" => "workspace",
        "members" => [%{"path" => "relative"}, %{"point" => "not-a-vct-url"}, %{"path" => 42}]
      }

      assert {:ok, %Link{members: members} = link} = Link.from_map(unusable)

      # Values are kept verbatim, not parsed or absolutized; a non-string value
      # is `nil` (a member always carries all four string-or-nil keys).
      assert members == [
               %{"id" => nil, "role" => nil, "point" => nil, "path" => "relative"},
               %{"id" => nil, "role" => nil, "point" => "not-a-vct-url", "path" => nil},
               %{"id" => nil, "role" => nil, "point" => nil, "path" => nil}
             ]

      assert {:ok, ^link} = Link.from_map(Link.to_map(link))

      # The strict validator still refuses exactly those refs.
      assert Link.normalize_members([%{"point" => "vct:///workspaces/other"}]) ==
               {:error, {:member_is_workspace, "vct:///workspaces/other"}}

      assert Link.normalize_members([%{"path" => "relative"}]) ==
               {:error, {:invalid_member, %{"path" => "relative"}}}

      assert_raise ArgumentError, ~r/workspaces never nest/, fn ->
        Link.new(@workspace_point, nil,
          kind: "workspace",
          members: [%{"point" => "vct:///workspaces/other"}]
        )
      end
    end

    test "keeps member order and drops only a non-map element" do
      assert {:ok, %Link{members: members}} =
               Link.from_map(%{
                 "point" => @workspace_point,
                 "kind" => "workspace",
                 "members" => [
                   %{"path" => "/z/last"},
                   "nope",
                   %{point: "vct:///projects/m"},
                   nil
                 ]
               })

      assert members == [
               %{"id" => nil, "role" => nil, "point" => nil, "path" => "/z/last"},
               %{"id" => nil, "role" => nil, "point" => "vct:///projects/m", "path" => nil}
             ]
    end

    test "rejects a non-list members value instead of raising" do
      assert {:error, :invalid_members} =
               Link.from_map(%{
                 "point" => @workspace_point,
                 "kind" => "workspace",
                 "members" => Jason.encode!([])
               })

      assert {:error, :invalid_members} =
               Link.from_map(%{
                 "point" => @workspace_point,
                 "kind" => "workspace",
                 "members" => %{"path" => "/src/foo"}
               })
    end

    test "keeps the existing point/kind/last_opened_at leniency" do
      assert {:error, :invalid_point} = Link.from_map(%{"path" => "/src/foo"})
      assert {:error, :invalid_link} = Link.from_map("nope")

      assert {:ok, %Link{last_opened_at: nil, kind: "git"}} =
               Link.from_map(%{
                 "point" => "vct:///projects/foo",
                 "path" => "/p",
                 "last_opened_at" => "not-a-date"
               })
    end
  end
end
