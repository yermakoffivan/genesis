# Unit tests for the Tasks page's VCT virtual-node physical-path cache.
#
# Pure/unit on purpose (`async: true`, no Phoenix): the module is handed a bare
# `%{assigns: …}` socket and only owns the cache + its node/seq stale guards.
# The spawned lookups run under `EvoDash.TaskSupervisor`, so every test drains
# their tagged results instead of leaking messages.
defmodule EvoDashWeb.TasksLive.VirtualNodePathsTest do
  use ExUnit.Case, async: true

  alias EvoDashWeb.TasksLive.VirtualNodePaths

  @point "vct:///workspaces/demo"
  @other "vct:///workspaces/other"

  defp socket(overrides \\ %{}) do
    assigns =
      Map.merge(
        %{current_node: node(), virtual_node_paths: %{}, virtual_node_path_seq: 0},
        overrides
      )

    %{assigns: assigns}
  end

  defp entry(overrides \\ %{}) do
    Map.merge(%{state: :loading, path: nil, seq: 1, node: node()}, Map.new(overrides))
  end

  # Drops every tagged lookup result the module's spawned tasks send. The
  # bounded tail wait lets a still-running child deliver before this test's
  # process (and its mailbox) goes away.
  defp drain_lookups do
    receive do
      {{:virtual_node_path, _point, _seq, _node}, _result} -> drain_lookups()
    after
      200 -> :ok
    end
  end

  describe "maybe_start/2" do
    test "seeds ONE :loading entry per DISTINCT virtual-node point and bumps the seq per request" do
      tasks = [
        %{id: "a", opts: [virtual_node: true, vct_point: @point]},
        %{id: "b", opts: [virtual_node: true, vct_point: @point]},
        %{id: "c", opts: [virtual_node: true, vct_point: @other]},
        # virtual node WITHOUT a point → nothing to look up
        %{id: "d", opts: [virtual_node: true]},
        # a point on an ORDINARY task is not a virtual node
        %{id: "e", opts: [vct_point: "vct:///workspaces/ignored"]},
        # garbage rows contribute nothing
        %{id: "f"},
        :garbage,
        nil,
        %{id: "g", opts: "not-an-opts-container"}
      ]

      socket = VirtualNodePaths.maybe_start(socket(), tasks)
      cache = socket.assigns.virtual_node_paths

      assert Enum.sort(Map.keys(cache)) == Enum.sort([@point, @other])
      assert %{state: :loading, path: nil, seq: 1, node: entry_node} = cache[@point]
      assert entry_node == node()
      assert %{state: :loading, path: nil, seq: 2, node: entry_node} = cache[@other]
      assert entry_node == node()
      # ONE bump per spawned request, written back to the socket.
      assert socket.assigns.virtual_node_path_seq == 2

      drain_lookups()
    end

    test "a nil/empty/garbage task list spawns nothing" do
      for tasks <- [nil, [], :garbage, %{}] do
        socket = VirtualNodePaths.maybe_start(socket(), tasks)
        assert socket.assigns.virtual_node_paths == %{}
        assert socket.assigns.virtual_node_path_seq == 0
      end
    end

    test "skips a point already in the cache — loaded, loading or failed — and does not bump the seq" do
      for cached_entry <- [
            entry(state: :loading),
            entry(state: :ok, path: "/p"),
            entry(state: :error)
          ] do
        cache = %{@point => cached_entry}
        socket = socket(%{virtual_node_paths: cache, virtual_node_path_seq: 7})

        result =
          VirtualNodePaths.maybe_start(socket, [
            %{id: "a", opts: [virtual_node: true, vct_point: @point]}
          ])

        assert result.assigns.virtual_node_paths == cache
        assert result.assigns.virtual_node_path_seq == 7
      end
    end
  end

  describe "apply_result/5" do
    test "applies a matching node + seq success and keeps the entry's own seq/node" do
      socket = socket(%{virtual_node_paths: %{@point => entry(seq: 3)}})

      result = VirtualNodePaths.apply_result(socket, @point, 3, node(), {:ok, {:ok, "/p"}})

      assert result.assigns.virtual_node_paths[@point] == %{
               state: :ok,
               path: "/p",
               seq: 3,
               node: node()
             }
    end

    test "drops a stale node and a stale seq" do
      socket = socket(%{virtual_node_paths: %{@point => entry(seq: 3)}})

      stale_node =
        VirtualNodePaths.apply_result(socket, @point, 3, :other@host, {:ok, {:ok, "/p"}})

      assert stale_node.assigns.virtual_node_paths[@point] == entry(seq: 3)

      stale_seq = VirtualNodePaths.apply_result(socket, @point, 99, node(), {:ok, {:ok, "/p"}})
      assert stale_seq.assigns.virtual_node_paths[@point] == entry(seq: 3)
    end

    test "drops a result for a point that is not cached (or a garbage point)" do
      socket = socket(%{virtual_node_paths: %{@point => entry(seq: 3)}})

      assert VirtualNodePaths.apply_result(socket, @other, 3, node(), {:ok, {:ok, "/p"}}) ==
               socket

      assert VirtualNodePaths.apply_result(socket, nil, 3, node(), {:ok, {:ok, "/p"}}) == socket

      assert VirtualNodePaths.apply_result(socket, :garbage, 3, node(), {:ok, {:ok, "/p"}}) ==
               socket

      bare = %{assigns: %{}}
      assert VirtualNodePaths.apply_result(bare, @point, 3, node(), {:ok, {:ok, "/p"}}) == bare
    end

    test "drops a result whose node is not the page's CURRENT node" do
      cache = %{@point => entry(seq: 3)}
      socket = socket(%{virtual_node_paths: cache, current_node: :remote@host})

      result = VirtualNodePaths.apply_result(socket, @point, 3, node(), {:ok, {:ok, "/p"}})

      assert result.assigns.virtual_node_paths == cache
    end

    test "maps every unusable result shape to an :error entry with no path" do
      for bad <- [
            {:ok, {:error, :vct_unavailable}},
            {:ok, {:error, :invalid_point}},
            {:error, {:exit, :boom}},
            {:error, {:exception, %RuntimeError{message: "boom"}}},
            {:ok, {:ok, ""}},
            {:ok, {:ok, "   "}},
            {:ok, {:ok, 42}},
            {:ok, :garbage},
            :garbage,
            nil
          ] do
        socket = socket(%{virtual_node_paths: %{@point => entry(seq: 3)}})

        result = VirtualNodePaths.apply_result(socket, @point, 3, node(), bad)

        assert result.assigns.virtual_node_paths[@point] ==
                 %{state: :error, path: nil, seq: 3, node: node()}
      end
    end
  end

  describe "path/2" do
    test "answers the binary only for an :ok entry" do
      cache = %{
        @point => entry(state: :ok, path: "/tmp/vct/workspaces/demo"),
        @other => entry(state: :error)
      }

      assert VirtualNodePaths.path(cache, @point) == "/tmp/vct/workspaces/demo"
      assert VirtualNodePaths.path(cache, @other) == nil
    end

    test "is nil for :loading, a missing point, nil point and a non-map cache" do
      assert VirtualNodePaths.path(%{@point => entry()}, @point) == nil
      assert VirtualNodePaths.path(%{}, @point) == nil
      assert VirtualNodePaths.path(%{@point => entry(state: :ok, path: "/p")}, nil) == nil
      assert VirtualNodePaths.path(nil, @point) == nil
      assert VirtualNodePaths.path(:garbage, @point) == nil
    end

    test "is nil for a garbage entry and for a blank :ok path" do
      assert VirtualNodePaths.path(%{@point => :garbage}, @point) == nil
      assert VirtualNodePaths.path(%{@point => entry(state: :ok, path: "")}, @point) == nil
      assert VirtualNodePaths.path(%{@point => entry(state: :ok, path: 42)}, @point) == nil
    end
  end

  test "reset/0 is the empty cache" do
    assert VirtualNodePaths.reset() == %{}
  end
end
