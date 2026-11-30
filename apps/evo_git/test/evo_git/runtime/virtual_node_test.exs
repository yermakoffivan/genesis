defmodule EvoGit.Runtime.VirtualNodeTest do
  @moduledoc """
  `async: false` — the task-selection test installs the global
  `:virtual_node_run_fun` app-env seam (read by `VirtualNode.run/2`) so no live
  LLM is ever called.
  """
  use ExUnit.Case, async: false

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.Agent.Usage
  alias EvoGit.Core.ForeignRepo
  alias EvoGit.Core.LinkedRoot
  alias EvoGit.Runtime.VirtualNode
  alias EvoGit.TaskRegistry.TaskExecutor

  describe "build_spec/2" do
    test "produces the virtual-node spec shape (nil phylo, Manager root, physical dir)" do
      repo_path = tmp_dir!("vn-spec")
      File.mkdir_p!(repo_path)
      on_exit(fn -> File.rm_rf!(repo_path) end)

      point = "vct:///workspaces/spec"

      spec =
        VirtualNode.build_spec("do the thing",
          repo_path: repo_path,
          vct_point: point,
          task_id: "task-9",
          persistent_state: false
        )

      assert spec.phylo_node == nil
      assert spec.agent_module == EvoGit.Agents.Manager
      assert spec.objective == "do the thing"
      assert spec.virtual_node == true

      assert spec.opts[:virtual_node] == true
      assert spec.opts[:vct_point] == point
      assert spec.opts[:task_id] == "task-9"
      assert spec.opts[:persistent_state] == false
      assert spec.opts[:linked_roots] == []
      assert spec.opts[:linked_missing] == []

      # The physical directory is the context repo; the node path defaults to
      # "./", and the runtime-only locator keys never leak into the spec opts.
      assert %EvoGit.Core.ContextNode{} = spec.context_node
      assert spec.context_node.path == "./"
      assert spec.context_node.repo == repo_path
      assert spec.context_node.repo_id == "primary"
      refute Keyword.has_key?(spec.opts, :repo_path)
    end

    test "explicit :node_path is normalised relative to the physical directory" do
      repo_path = tmp_dir!("vn-node-path")
      File.mkdir_p!(repo_path)
      on_exit(fn -> File.rm_rf!(repo_path) end)

      spec =
        VirtualNode.build_spec("x",
          repo_path: repo_path,
          vct_point: "vct:///workspaces/x",
          node_path: "sub"
        )

      assert spec.context_node.path == "./sub"
      assert spec.context_node.repo == repo_path
    end

    test "linked_roots funnels the task's foreign repos even without a VCT member" do
      repo_path = tmp_dir!("vn-linked")
      File.mkdir_p!(repo_path)
      on_exit(fn -> File.rm_rf!(repo_path) end)

      foreign = %ForeignRepo{id: "legacy", root: Path.join(repo_path, "legacy")}

      spec =
        VirtualNode.build_spec("x",
          repo_path: repo_path,
          vct_point: "vct:///workspaces/linked",
          foreign_repos: [foreign]
        )

      assert [%LinkedRoot{id: "legacy", kind: :foreign_repo}] = spec.opts[:linked_roots]
      assert spec.opts[:linked_missing] == []
    end
  end

  describe "TaskExecutor selection" do
    test "routes an atom-keyed virtual_node task to VirtualNode.run/2" do
      repo_path = tmp_dir!("vn-route")
      File.mkdir_p!(repo_path)
      on_exit(fn -> File.rm_rf!(repo_path) end)

      point = "vct:///workspaces/route"

      with_run_seam(
        fn objective, runtime_opts ->
          send(self(), {:seam, objective, runtime_opts})
          {:ok, %{result: "seam", vct: %{point: point, commit_sha: nil}}}
        end,
        fn ->
          result =
            TaskExecutor.execute_task(
              :evolve,
              [path: repo_path, virtual_node: true, vct_point: point, objective: "do it"],
              "route-task"
            )

          assert {:ok, %{result: "seam"}} = result
          assert_received {:seam, "do it", runtime_opts}
          assert runtime_opts[:repo_path] == repo_path
          assert runtime_opts[:virtual_node] == true
          assert runtime_opts[:vct_point] == point
        end
      )
    end

    test "routes a STRING-keyed (decoded row) virtual_node task to VirtualNode.run/2" do
      repo_path = tmp_dir!("vn-route-string")
      File.mkdir_p!(repo_path)
      on_exit(fn -> File.rm_rf!(repo_path) end)

      point = "vct:///workspaces/route-string"

      with_run_seam(
        fn objective, runtime_opts ->
          send(self(), {:seam, objective, runtime_opts})
          {:ok, %{result: "seam"}}
        end,
        fn ->
          result =
            TaskExecutor.execute_task(
              :evolve,
              [
                {:path, repo_path},
                {:objective, "string keyed"},
                {"virtual_node", true},
                {"vct_point", point}
              ],
              "route-task-string"
            )

          assert {:ok, %{result: "seam"}} = result
          assert_received {:seam, "string keyed", runtime_opts}
          assert runtime_opts[:repo_path] == repo_path
          assert runtime_opts[:virtual_node] == true
          assert runtime_opts[:vct_point] == point
        end
      )
    end
  end

  describe "complete/4 — best-effort VCT commit" do
    test "commits the node's own directory and records vct.point + short sha" do
      root = init_vct_root!()
      point = "vct:///workspaces/foo"
      node_dir = Path.join(root, "workspaces/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo workspace\n")

      usage = %Usage{}
      result = %Result{result: "done", commit_sha: nil, usage: usage, agent_count: 2}

      assert {:ok, map} = VirtualNode.complete(result, point, node_dir, vct_root: root)

      assert map.result == "done"
      assert map.commit_sha == nil
      assert map.branch_name == nil
      assert map.tag == nil
      assert map.repos == %{}
      assert map.usage == usage
      assert map.agent_count == 2

      assert map.vct.point == point
      assert is_binary(map.vct.commit_sha)
      assert String.length(map.vct.commit_sha) == 12

      # The commit landed in the VCT root repository and touches ONLY the node.
      assert {:ok, subject} = Git.log(root, ["-1", "--pretty=%s"])
      assert subject == "vct: update context for #{point}"
      assert {:ok, files} = Git.log(root, ["-1", "--name-only", "--pretty=format:"])
      assert files == "workspaces/foo/CONTEXT.md"
    end

    test "an unchanged node records a nil commit sha and still returns {:ok, _}" do
      root = init_vct_root!()
      point = "vct:///workspaces/foo"
      node_dir = Path.join(root, "workspaces/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo workspace\n")

      result = %Result{result: "read only", commit_sha: nil}

      assert {:ok, first} = VirtualNode.complete(result, point, node_dir, vct_root: root)
      assert is_binary(first.vct.commit_sha)

      # Nothing changed → the no-op commit is normal and records nil.
      assert {:ok, second} = VirtualNode.complete(result, point, node_dir, vct_root: root)
      assert second.vct.point == point
      assert second.vct.commit_sha == nil
    end

    test "a non-git root never fails the task" do
      base = tmp_dir!("vn-nogit")
      node_dir = Path.join(base, "workspaces/foo")
      File.mkdir_p!(node_dir)
      File.write!(Path.join(node_dir, "CONTEXT.md"), "# Foo\n")
      on_exit(fn -> File.rm_rf!(base) end)

      point = "vct:///workspaces/foo"
      result = %Result{result: "x", commit_sha: nil}

      assert {:ok, map} = VirtualNode.complete(result, point, node_dir, vct_root: base)
      assert map.vct.point == point
      assert map.vct.commit_sha == nil
    end

    test "a node outside the VCT root is skipped" do
      root = init_vct_root!()
      outside = tmp_dir!("vn-outside")
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)

      assert VirtualNode.commit_context("vct:///workspaces/foo", outside, vct_root: root) == nil
    end

    test "a non-workspace point is skipped" do
      root = init_vct_root!()
      node_dir = Path.join(root, "projects/foo")
      File.mkdir_p!(node_dir)

      assert VirtualNode.commit_context("vct:///projects/foo", node_dir, vct_root: root) == nil
    end
  end

  # --- Helpers -------------------------------------------------------------

  defp tmp_dir!(label) do
    Path.join(System.tmp_dir!(), "#{label}-#{System.unique_integer([:positive])}")
  end

  defp init_vct_root! do
    root = tmp_dir!("vn-vct-root")
    File.mkdir_p!(root)
    assert {:ok, _output} = Git.init(root)
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  # Installs the app-env seam for the duration of `fun` (the seam is read at
  # CALL time by `VirtualNode.run/2`), then removes it.
  defp with_run_seam(seam, fun) do
    original = Application.get_env(:evo_git, :virtual_node_run_fun)
    Application.put_env(:evo_git, :virtual_node_run_fun, seam)

    try do
      fun.()
    after
      restore_run_seam(original)
    end
  end

  defp restore_run_seam(nil), do: Application.delete_env(:evo_git, :virtual_node_run_fun)

  defp restore_run_seam(value),
    do: Application.put_env(:evo_git, :virtual_node_run_fun, value)
end
