defmodule EvoDashWeb.DraftScopeTest do
  use ExUnit.Case, async: true
  alias EvoDashWeb.DraftScope
  alias EvoGit.VCT.Link

  # Draft scope identity is `{node, token}`. Under the workspace model
  # (`docs/workspace-model.md` §1/§3) a workspace groups one or more projects: its token is the
  # workspace point `vct:///workspaces/<slug>`, which is also its task/session
  # ADMISSION value, while `path/1` stays OS-only so no `vct:` string ever
  # reaches a File, git or project-config read. These are pure unit tests — no
  # store, no links table, no filesystem.

  describe "token/1" do
    test "a selection's VCT point wins over its OS path" do
      link = %Link{point: "vct:///projects/foo", path: "/repo"}
      assert DraftScope.token(link) == "vct:///projects/foo"
    end

    test "two points over the same OS path produce different tokens" do
      one = %Link{point: "vct:///projects/one", path: "/repo"}
      two = %Link{point: "vct:///projects/two", path: "/repo"}

      assert DraftScope.token(one) == "vct:///projects/one"
      assert DraftScope.token(two) == "vct:///projects/two"
      assert DraftScope.token(one) != DraftScope.token(two)
    end

    test "string-keyed maps and the vct_path spelling resolve the same point" do
      assert DraftScope.token(%{"point" => "vct:///projects/foo", "path" => "/repo"}) ==
               "vct:///projects/foo"

      assert DraftScope.token(%{"vct_path" => "vct:///projects/foo", "path" => "/repo"}) ==
               "vct:///projects/foo"
    end

    test "a blank point falls back to the path verbatim" do
      assert DraftScope.token(%Link{point: "", path: "/repo"}) == "/repo"
      assert DraftScope.token(%{point: nil, path: "/repo"}) == "/repo"
      assert DraftScope.token(%{point: "   ", path: "/repo"}) == "/repo"
      assert DraftScope.token("/repo") == "/repo"
    end

    test "a path is never expanded, trimmed or mangled" do
      assert DraftScope.token(%{path: "/repo/../repo/./sub"}) == "/repo/../repo/./sub"
      assert DraftScope.token("~/projects/mine") == "~/projects/mine"
      assert DraftScope.token("C:\\repo") == "C:\\repo"
    end

    test "a bare VCT point is its own token" do
      assert DraftScope.token("vct:///projects/foo") == "vct:///projects/foo"
    end

    test "a workspace point is the draft token, never a member path" do
      workspace = %Link{
        point: "vct:///workspaces/foobar",
        path: nil,
        kind: "workspace",
        members: [
          %{
            "id" => "foo",
            "role" => "primary",
            "point" => "vct:///projects/foo",
            "path" => "/repo/foo"
          }
        ]
      }

      assert DraftScope.token(workspace) == "vct:///workspaces/foobar"

      # The core's flat workspace entry carries the VCT materialized directory in
      # `:path`; the point still decides the token.
      entry = %{
        slug: "foobar",
        name: "Foo Bar",
        description: nil,
        point: "vct:///workspaces/foobar",
        path: "/data/vct/workspaces/foobar",
        members: workspace.members,
        missing: [],
        nested: []
      }

      assert DraftScope.token(entry) == "vct:///workspaces/foobar"
    end

    test "the same repository re-spelled keeps ONE draft" do
      point = "vct:///projects/foo"

      assert DraftScope.token(%{point: point, path: "/repo/foo"}) ==
               DraftScope.token(%{point: point, path: "/repo/./foo"})

      assert DraftScope.store_key("local", DraftScope.token(%{point: point, path: "/repo/foo"})) ==
               DraftScope.store_key(
                 "local",
                 DraftScope.token(%{point: point, path: "/repo/./foo"})
               )
    end

    test "two workspaces over the same member repository stay separate drafts" do
      one = %Link{point: "vct:///workspaces/one", path: nil, kind: "workspace"}
      two = %Link{point: "vct:///workspaces/two", path: nil, kind: "workspace"}

      assert DraftScope.token(one) == "vct:///workspaces/one"
      assert DraftScope.token(two) == "vct:///workspaces/two"

      assert DraftScope.store_key("local", DraftScope.token(one)) !=
               DraftScope.store_key("local", DraftScope.token(two))
    end

    test "a legacy OS-path draft is re-keyed onto the workspace point that owns it" do
      member_path = "/repo/foo"
      workspace_point = "vct:///workspaces/foobar"

      # The token (and key) the browser stored before the workspace point was known.
      assert DraftScope.project(member_path) == member_path
      legacy_key = DraftScope.store_key("local", member_path)

      # The same entry seen as a member repository whose workspace is known: the
      # path-keyed key is recoverable, so the hook can adopt that draft.
      assert DraftScope.legacy_store_key("local", %{path: member_path}) == legacy_key

      # The workspace stores its own draft under its own point — a different key.
      scoped_key = DraftScope.store_key("local", workspace_point)
      assert scoped_key != legacy_key
      assert DraftScope.workspace(%{point: workspace_point}) == workspace_point
    end
  end

  describe "project/1 and workspace/1" do
    test "a repository link is a project, not a workspace" do
      link = %Link{point: "vct:///projects/foo", path: "/repo"}
      assert DraftScope.project(link) == "vct:///projects/foo"
      assert DraftScope.workspace(link) == nil
    end

    test "a workspace link is a workspace, never a project" do
      workspace = %Link{point: "vct:///workspaces/foobar", path: nil, kind: "workspace"}
      assert DraftScope.workspace(workspace) == "vct:///workspaces/foobar"
      assert DraftScope.project(workspace) == nil
    end

    test "workspace and project tokens differ for the same underlying repo" do
      workspace = %Link{point: "vct:///workspaces/foobar", path: nil, kind: "workspace"}
      project = %Link{point: "vct:///projects/foo", path: "/repo"}

      assert DraftScope.token(workspace) != DraftScope.token(project)
    end

    test "a bare path belongs to no workspace" do
      assert DraftScope.project("/repo") == "/repo"
      assert DraftScope.workspace("/repo") == nil
    end

    test "a workspace point alone is a workspace, never a project" do
      assert DraftScope.workspace("vct:///workspaces/foobar") == "vct:///workspaces/foobar"
      assert DraftScope.project("vct:///workspaces/foobar") == nil

      # The Assistant's selection shape: the point IS its `:path` (the admission
      # value) and it is also carried as `:point`.
      selection = %{
        kind: :workspace,
        point: "vct:///workspaces/foobar",
        path: "vct:///workspaces/foobar"
      }

      assert DraftScope.workspace(selection) == "vct:///workspaces/foobar"
      assert DraftScope.project(selection) == nil
    end

    test "a project point alone is a project, never a workspace" do
      assert DraftScope.project("vct:///projects/foo") == "vct:///projects/foo"
      assert DraftScope.workspace("vct:///projects/foo") == nil

      assert DraftScope.project(%{point: "vct:///projects/foo"}) == "vct:///projects/foo"
      assert DraftScope.workspace(%{point: "vct:///projects/foo"}) == nil
    end
  end

  describe "point?/1" do
    test "true for vct points only" do
      assert DraftScope.point?("vct:///projects/foo")
      assert DraftScope.point?("vct:///workspaces/foobar")
      refute DraftScope.point?(%Link{point: "vct:///projects/foo"})
      refute DraftScope.point?("/repo")
      refute DraftScope.point?(nil)
    end
  end

  describe "workspace_point?/1" do
    test "true only for a workspace point binary" do
      assert DraftScope.workspace_point?("vct:///workspaces/foobar")
      refute DraftScope.workspace_point?("vct:///projects/foo")
      refute DraftScope.workspace_point?("/repo")
      refute DraftScope.workspace_point?(nil)
      refute DraftScope.workspace_point?(42)
    end

    test "does not accept a link struct or a map carrying the point" do
      workspace = %Link{point: "vct:///workspaces/foobar", path: nil, kind: "workspace"}
      refute DraftScope.workspace_point?(workspace)
      refute DraftScope.workspace_point?(%{point: "vct:///workspaces/foobar"})
    end
  end

  describe "exec_path/1" do
    test "is the OS path of an ordinary repository selection" do
      assert DraftScope.exec_path(%Link{point: "vct:///projects/foo", path: "/repo"}) == "/repo"
      assert DraftScope.exec_path(%{"path" => "/repo"}) == "/repo"
      assert DraftScope.exec_path("/repo") == "/repo"
    end

    test "is the workspace point itself for a workspace link" do
      workspace = %Link{point: "vct:///workspaces/foobar", path: nil, kind: "workspace"}
      assert DraftScope.exec_path(workspace) == "vct:///workspaces/foobar"
    end

    test "is the point itself for a bare workspace point binary" do
      assert DraftScope.exec_path("vct:///workspaces/foobar") == "vct:///workspaces/foobar"
    end

    test "is the point itself for a HomeLive workspace selection" do
      selection = %{
        kind: :workspace,
        point: "vct:///workspaces/foobar",
        path: "vct:///workspaces/foobar",
        members: [
          %{id: "foo", role: "primary", point: "vct:///projects/foo", path: "/repo/foo"}
        ]
      }

      assert DraftScope.exec_path(selection) == "vct:///workspaces/foobar"
      assert DraftScope.path(selection) == nil
    end

    test "is nil for a project point without a path, nil, blank or a number" do
      assert DraftScope.exec_path(%Link{point: "vct:///projects/foo", path: nil}) == nil
      assert DraftScope.exec_path(nil) == nil
      assert DraftScope.exec_path("") == nil
      assert DraftScope.exec_path(42) == nil
    end
  end

  describe "path/1" do
    test "returns the OS path of a linked repository" do
      assert DraftScope.path(%Link{point: "vct:///projects/foo", path: "/repo"}) == "/repo"
      assert DraftScope.path(%{"path" => "/repo"}) == "/repo"
      assert DraftScope.path("/repo") == "/repo"
    end

    test "never returns a vct: value" do
      assert DraftScope.path(%Link{point: "vct:///projects/foo", path: nil}) == nil

      assert DraftScope.path(%Link{
               point: "vct:///workspaces/foobar",
               path: nil,
               kind: "workspace"
             }) ==
               nil

      # A workspace selection whose `:path` field IS its point still answers nil.
      assert DraftScope.path(%{
               kind: :workspace,
               point: "vct:///workspaces/foobar",
               path: "vct:///workspaces/foobar"
             }) == nil

      assert DraftScope.path("vct:///projects/foo") == nil
      assert DraftScope.path(%{"vct_path" => "vct:///projects/foo"}) == nil
    end

    test "is total for garbage" do
      assert DraftScope.path(nil) == nil
      assert DraftScope.path(%{path: 42}) == nil
      assert DraftScope.path([{:path, "/repo"}]) == nil
    end

    test "a core workspace entry map answers nil, never its materialized VCT directory" do
      entry = %{
        slug: "foobar",
        name: "Foobar",
        description: nil,
        point: "vct:///workspaces/foobar",
        path: "/data/vct/workspaces/foobar",
        members: [
          %{id: "repo", role: "primary", name: "repo", path: "/Source/repo", point: nil}
        ],
        missing: [],
        nested: []
      }

      assert DraftScope.path(entry) == nil
      assert DraftScope.token(entry) == "vct:///workspaces/foobar"
      assert DraftScope.exec_path(entry) == "vct:///workspaces/foobar"
      assert DraftScope.project(entry) == nil
      assert DraftScope.workspace(entry) == "vct:///workspaces/foobar"
      # No OS path => no legacy path-keyed draft can be derived from it.
      assert DraftScope.legacy_store_key("local", entry) == nil
    end

    test "a kind-tagged workspace map with a path answers nil for path/1" do
      assert DraftScope.path(%{
               kind: "workspace",
               slug: "foobar",
               path: "/data/vct/workspaces/foobar"
             }) == nil

      assert DraftScope.path(%{kind: :workspace, path: "/data/vct/workspaces/foobar"}) == nil
      assert DraftScope.exec_path(%{kind: :workspace, path: "/data/vct/workspaces/foobar"}) == nil
    end

    test "a plain non-workspace map still answers its path" do
      assert DraftScope.path(%{name: "x", path: "/repo"}) == "/repo"
      assert DraftScope.path(%{"path" => "/repo"}) == "/repo"
    end
  end

  describe "store_key/2" do
    test "a path token reproduces the legacy browser key byte for byte" do
      assert DraftScope.store_key("local", "/repo") == ~S(dashboard_state:["local","/repo"])
      assert DraftScope.store_key(nil, "/repo") == ~S(dashboard_state:["local","/repo"])
      assert DraftScope.store_key("remote-a", "/repo") == ~S(dashboard_state:["remote-a","/repo"])
    end

    test "a VCT point is used verbatim as the key segment" do
      assert DraftScope.store_key("local", "vct:///projects/foo") ==
               ~S(dashboard_state:["local","vct:///projects/foo"])
    end

    test "a workspace point keeps the byte-identical VCT key segment" do
      assert DraftScope.store_key("local", "vct:///workspaces/foobar") ==
               ~S(dashboard_state:["local","vct:///workspaces/foobar"])
    end

    test "a nil or blank token is the un-scoped legacy key" do
      assert DraftScope.store_key("local", nil) == "dashboard_state"
      assert DraftScope.store_key("remote-a", "") == "dashboard_state"
      assert DraftScope.store_key("local", %Link{}) == "dashboard_state"
    end
  end

  describe "legacy_store_key/2" do
    test "is the path-keyed key a VCT-scoped entry may be migrated from" do
      link = %Link{point: "vct:///projects/foo", path: "/repo"}

      assert DraftScope.legacy_store_key("local", link) ==
               DraftScope.store_key("local", "/repo")
    end

    test "reproduces the exact path-keyed entry a pre-workspace draft used" do
      link = %Link{point: "vct:///projects/foo", path: "/repo/foo"}

      assert DraftScope.legacy_store_key("local", link) ==
               ~S(dashboard_state:["local","/repo/foo"])

      assert DraftScope.legacy_store_key("local", link) ==
               DraftScope.store_key("local", "/repo/foo")

      # The workspace that owns the repository keeps its draft under its point,
      # a different key the legacy entry is adopted into.
      refute DraftScope.legacy_store_key("local", link) ==
               DraftScope.store_key("local", "vct:///workspaces/foobar")
    end

    test "is nil without an OS path" do
      assert DraftScope.legacy_store_key("local", "vct:///projects/foo") == nil
      assert DraftScope.legacy_store_key("local", nil) == nil
      assert DraftScope.legacy_store_key("local", %{point: "vct:///workspaces/foobar"}) == nil
    end
  end
end
