defmodule EvoDashWeb.AgentsLive.VirtualNodeTest do
  @moduledoc """
  Pure unit tests for `EvoDashWeb.AgentsLive.VirtualNode` — the Agents page's ONE
  virtual-node scope decision.

  A task started on a VCT workspace point (`vct:///workspaces/<slug>`) owns no
  git repository, so the page shows the spatial agent tree only: `facts/1`
  projects the persisted facts, `commit_view_available?/1` closes the temporal
  view for that scope and `left_view/2` forces `:tree`.

  No LiveView, no socket, no runner seam: every subject here is a plain map,
  struct or opts shape and every assertion is the module's return value. The
  LiveView-level wiring (the fact assigns, the hidden switch, the refused event
  and the absent commit-graph RPC) is covered by the sibling
  `task_navigation_test.exs` suite.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.AgentsLive.VirtualNode

  @point "vct:///workspaces/demo"
  @other_point "vct:///workspaces/other"
  @sha "0123456789abcdef0123456789abcdef01234567"

  describe "facts/1 — ordinary and nil subjects" do
    test "nil is an ordinary task with all-nil facts" do
      assert VirtualNode.facts(nil) == %{
               virtual_node?: false,
               vct_point: nil,
               vct_root_commit: nil
             }
    end

    test "a task without the virtual-node opt is ordinary even when it carries a VCT point" do
      assert VirtualNode.facts(%{opts: [vct_point: @point]}) == %{
               virtual_node?: false,
               vct_point: nil,
               vct_root_commit: nil
             }
    end

    test "a virtual result without `virtual_node: true` in the opts stays ordinary" do
      task = %{
        opts: [objective: "Inspect"],
        result: {:ok, %{"vct" => %{"point" => @point, "commit_sha" => @sha}}}
      }

      assert VirtualNode.facts(task) == %{
               virtual_node?: false,
               vct_point: nil,
               vct_root_commit: nil
             }
    end
  end

  describe "facts/1 — virtual-node subjects" do
    test "an atom-keyed opts list projects the point and leaves the root commit nil" do
      task = %{opts: [virtual_node: true, vct_point: @point, objective: "Inspect"]}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: nil
             }
    end

    test "a string-keyed opts map projects the point" do
      task = %{opts: %{"virtual_node" => true, "vct_point" => @point}}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: nil
             }
    end

    test "an atom-keyed opts map projects the point" do
      task = %{opts: %{virtual_node: true, vct_point: @point}}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: nil
             }
    end

    test "a virtual task with no point anywhere stays all-nil but virtual" do
      assert VirtualNode.facts(%{opts: [virtual_node: true]}) == %{
               virtual_node?: true,
               vct_point: nil,
               vct_root_commit: nil
             }
    end

    test "the result's VCT entry supplies the point and the VCT root commit" do
      task = %{
        opts: [virtual_node: true],
        result: {:ok, %{"vct" => %{"point" => @point, "commit_sha" => @sha}}}
      }

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: @sha
             }
    end

    test "a result-only point surfaces even without an opts point" do
      task = %{opts: [virtual_node: true], result: {:ok, %{"vct" => %{"point" => @point}}}}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: nil
             }
    end

    test "the opts point wins over the result's point" do
      task = %{
        opts: [virtual_node: true, vct_point: @other_point],
        result: {:ok, %{"vct" => %{"point" => @point, "commit_sha" => @sha}}}
      }

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @other_point,
               vct_root_commit: @sha
             }
    end

    test "a string-keyed `result` key is read as well" do
      task = %{
        "opts" => [virtual_node: true],
        "result" => {:ok, %{"vct" => %{"point" => @point, "commit_sha" => @sha}}}
      }

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: @sha
             }
    end
  end

  describe "facts/1 — total on garbage results" do
    test "an `{:error, _}` result keeps the opts facts and no root commit" do
      task = %{opts: [virtual_node: true, vct_point: @point], result: {:error, :boom}}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: nil
             }
    end

    test "a scalar result is ignored" do
      task = %{opts: [virtual_node: true, vct_point: @point], result: :garbage}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: @point,
               vct_root_commit: nil
             }
    end

    test "a vct entry that is not a map is ignored" do
      task = %{opts: [virtual_node: true], result: {:ok, %{"vct" => "nope"}}}

      assert VirtualNode.facts(task) == %{
               virtual_node?: true,
               vct_point: nil,
               vct_root_commit: nil
             }
    end
  end

  describe "commit_view_available?/1" do
    test "is false only for a virtual-node scoped page" do
      refute VirtualNode.commit_view_available?(%{virtual_node_task: true})
    end

    test "is true for an ordinary scoped page" do
      assert VirtualNode.commit_view_available?(%{virtual_node_task: false})
    end

    test "is true when the assign is absent (unscoped page)" do
      assert VirtualNode.commit_view_available?(%{})
    end

    test "is true when the assign is nil" do
      assert VirtualNode.commit_view_available?(%{virtual_node_task: nil})
    end
  end

  describe "left_view/2" do
    test "a virtual-node task always shows the spatial agent tree" do
      assert VirtualNode.left_view(:commits, true) == :tree
      assert VirtualNode.left_view(:tree, true) == :tree
    end

    test "an ordinary task keeps the requested view" do
      assert VirtualNode.left_view(:commits, false) == :commits
      assert VirtualNode.left_view(:tree, false) == :tree
    end
  end
end
