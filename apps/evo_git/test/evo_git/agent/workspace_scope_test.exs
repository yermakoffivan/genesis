defmodule EvoGit.Agent.WorkspaceScopeTest do
  @moduledoc """
  Pure-function unit tests for `EvoGit.Agent.WorkspaceScope` — the workspace
  delegation scope maths (filesystem-/process-free).

  `async: true` — every case is a pure function over in-memory maps.
  """
  use ExUnit.Case, async: true

  alias EvoGit.Agent.WorkspaceScope

  defp workspace do
    %{
      "point" => "vct:///workspaces/acme",
      "slug" => "acme",
      "name" => "Acme",
      "path" => "/data/vct/workspaces/acme",
      "members" => [
        %{"id" => "alpha", "role" => "primary", "name" => "alpha", "path" => "/repos/alpha"},
        %{"id" => "beta", "role" => "member", "name" => "beta", "path" => "/repos/beta"}
      ]
    }
  end

  describe "facts/1, members/1, member_ids/1" do
    test "facts/1 returns a non-empty workspace and nil otherwise" do
      assert WorkspaceScope.facts(%{workspace: workspace()}) == workspace()
      assert WorkspaceScope.facts(%{workspace: nil}) == nil
      assert WorkspaceScope.facts(%{}) == nil
      assert WorkspaceScope.facts(:garbage) == nil
      # A workspace with no member is degenerate -> nil.
      assert WorkspaceScope.facts(%{workspace: %{"point" => "vct:///workspaces/x"}}) == nil
    end

    test "members/1 and member_ids/1 preserve member ORDER" do
      assert WorkspaceScope.members(workspace()) |> Enum.map(& &1["id"]) == ["alpha", "beta"]
      assert WorkspaceScope.member_ids(workspace()) == ["alpha", "beta"]
      assert WorkspaceScope.members(:garbage) == []
      assert WorkspaceScope.member_ids(:garbage) == []
    end
  end

  describe "restrict/2" do
    test "keeps the requested members in order and their stored role" do
      restricted = WorkspaceScope.restrict(workspace(), ["beta"])

      assert WorkspaceScope.member_ids(restricted) == ["beta"]
      # `beta` keeps its stored "member" role even though it is now alone.
      assert [%{"role" => "member"}] = WorkspaceScope.members(restricted)

      assert WorkspaceScope.restrict(workspace(), ["beta", "alpha"])
             |> WorkspaceScope.member_ids() == ["alpha", "beta"]

      assert WorkspaceScope.member_ids(WorkspaceScope.restrict(workspace(), [])) == []
    end
  end

  describe "reach/2" do
    test "the workspace root reaches every member" do
      assert WorkspaceScope.reach(workspace(), "./") == {["alpha", "beta"], "./"}
      assert WorkspaceScope.reach(workspace(), ".") == {["alpha", "beta"], "./"}
    end

    test "a member-scoped node path reaches exactly that member" do
      assert WorkspaceScope.reach(workspace(), "./alpha/src/auth.ex") ==
               {["alpha"], "./src/auth.ex"}

      assert WorkspaceScope.reach(workspace(), "./beta") == {["beta"], "./"}
    end

    test "a non-member first segment reaches every member with the full path" do
      assert WorkspaceScope.reach(workspace(), "./docs/x.md") ==
               {["alpha", "beta"], "./docs/x.md"}
    end
  end

  describe "member_node/4" do
    test "a single member resolves to THAT member's worktree and the relative node path" do
      worktrees = %{"alpha" => "/wt/alpha", "beta" => "/wt/beta"}

      assert {:ok, "alpha", "/wt/alpha", "./src"} =
               WorkspaceScope.member_node(["alpha"], "./src", worktrees, "/view")
    end

    test "a member with no worktree reports the missing member" do
      assert {:error, {:missing_member_worktree, "alpha"}} =
               WorkspaceScope.member_node(["alpha"], "./src", %{}, "/view")
    end

    test "multiple members stay at the parent's workspace directory" do
      assert {:ok, nil, "/view", "./alpha/src"} =
               WorkspaceScope.member_node(["alpha", "beta"], "./alpha/src", %{}, "/view")
    end
  end

  describe "request_path/4" do
    test "nil and relative requests are returned unchanged" do
      assert WorkspaceScope.request_path(workspace(), nil, "/view", %{}) == {:ok, "./"}

      assert WorkspaceScope.request_path(workspace(), "./alpha/src", "/view", %{}) ==
               {:ok, "./alpha/src"}
    end

    test "an absolute request inside a member WORKTREE is rewritten workspace-relative" do
      assert WorkspaceScope.request_path(
               workspace(),
               "/wt/alpha/src/app.ex",
               "/view",
               %{"alpha" => "/wt/alpha"}
             ) == {:ok, "./alpha/src/app.ex"}
    end

    test "an absolute request inside a member REAL repository maps onto that member" do
      assert WorkspaceScope.request_path(workspace(), "/repos/beta/lib", "/view", %{}) ==
               {:ok, "./beta/lib"}
    end

    test "an absolute request inside the workspace directory keeps the workspace-relative path" do
      assert WorkspaceScope.request_path(workspace(), "/view/docs/x.md", "/view", %{}) ==
               {:ok, "./docs/x.md"}
    end

    test "an absolute request outside the workspace is refused" do
      assert WorkspaceScope.request_path(workspace(), "/elsewhere/x", "/view", %{}) ==
               {:error, :outside_workspace}
    end
  end

  describe "rejection messages" do
    test "outside_message/2 names the member table and the workspace-relative remedies" do
      message = WorkspaceScope.outside_message(workspace(), "/elsewhere/x")

      assert message =~ "/elsewhere/x"
      assert message =~ "alpha (primary): /repos/alpha"
      assert message =~ "beta (member): /repos/beta"
      assert message =~ "./<member-id>"
    end

    test "missing_worktree_message/1 names the member id" do
      message = WorkspaceScope.missing_worktree_message("alpha")

      assert message =~ "alpha"
      assert message =~ "no worktree"
    end
  end
end
