defmodule EvoDashWeb.VirtualNodeFactsTest do
  use ExUnit.Case, async: true

  alias EvoDashWeb.VirtualNodeFacts

  @vct_point "vct:///workspaces/docs"

  describe "opts/1" do
    test "reads a summary map, a struct-like map and a keyword list" do
      assert VirtualNodeFacts.opts(%{opts: [virtual_node: true]}) == [virtual_node: true]
      assert VirtualNodeFacts.opts(%{"opts" => [virtual_node: true]}) == [virtual_node: true]
      assert VirtualNodeFacts.opts(virtual_node: true) == [virtual_node: true]
    end

    test "is total over a legacy task without opts" do
      assert VirtualNodeFacts.opts(%{id: "t1"}) == nil
      assert VirtualNodeFacts.opts(nil) == nil
      assert VirtualNodeFacts.opts("nope") == nil
    end
  end

  describe "virtual_node?/1 and vct_point/1" do
    test "detects the virtual-node opt on a summary map" do
      task = %{opts: [virtual_node: true, vct_point: @vct_point]}

      assert VirtualNodeFacts.virtual_node?(task)
      assert VirtualNodeFacts.vct_point(task) == @vct_point
    end

    test "reads string-keyed opts after a store round trip" do
      task = %{"opts" => %{"virtual_node" => true, "vct_point" => @vct_point}}

      assert VirtualNodeFacts.virtual_node?(task)
      assert VirtualNodeFacts.vct_point(task) == @vct_point
    end

    test "a project-point task is not a virtual node" do
      task = %{opts: [vct_point: "vct:///projects/genesis"]}

      refute VirtualNodeFacts.virtual_node?(task)
      assert VirtualNodeFacts.vct_point(task) == "vct:///projects/genesis"
    end

    test "is total over legacy and odd shapes" do
      refute VirtualNodeFacts.virtual_node?(%{id: "legacy"})
      refute VirtualNodeFacts.virtual_node?(nil)
      refute VirtualNodeFacts.virtual_node?(%{opts: nil})
      refute VirtualNodeFacts.virtual_node?(%{opts: [virtual_node: "true"]})
      assert VirtualNodeFacts.vct_point(%{opts: [vct_point: 42]}) == nil
    end
  end

  describe "vct_root_result/1, vct_root_commit/1 and vct_root_point/1" do
    test "reads the vct entry from a stored {:ok, data} result" do
      result =
        {:ok, %{"vct" => %{"point" => @vct_point, "commit_sha" => "abc1234"}}}

      assert VirtualNodeFacts.vct_root_result(result) ==
               %{point: @vct_point, commit_sha: "abc1234"}

      assert VirtualNodeFacts.vct_root_commit(result) == "abc1234"
      assert VirtualNodeFacts.vct_root_point(result) == @vct_point
    end

    test "reads an atom-keyed in-memory result" do
      result = %{vct: %{point: @vct_point, commit_sha: "def5678"}}

      assert VirtualNodeFacts.vct_root_commit(result) == "def5678"
      assert VirtualNodeFacts.vct_root_point(result) == @vct_point
    end

    test "keeps a partial vct entry and normalizes blanks" do
      assert VirtualNodeFacts.vct_root_result(%{"vct" => %{"commit_sha" => "  "}}) == nil

      assert VirtualNodeFacts.vct_root_result(%{"vct" => %{"point" => @vct_point}}) ==
               %{point: @vct_point, commit_sha: nil}
    end

    test "is total over legacy results" do
      assert VirtualNodeFacts.vct_root_result({:error, :boom}) == nil
      assert VirtualNodeFacts.vct_root_result(%{"result" => "done"}) == nil
      assert VirtualNodeFacts.vct_root_result(nil) == nil
      assert VirtualNodeFacts.vct_root_commit(:nope) == nil
      assert VirtualNodeFacts.vct_root_point(%{vct: "not-a-map"}) == nil
    end
  end
end
