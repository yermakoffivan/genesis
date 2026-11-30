defmodule EvoGit.Agent.Tools.WorkspaceReadOnlyGateTest do
  @moduledoc """
  Pins the TOOL GATES for a READ-ONLY PROJECT-SCOPED Assistant: a repo-less
  `EvoGit.Agents.SelfReflective` session started on a VCT workspace point.

  Such a session is workspace-scoped and READ-ONLY toward its member
  repositories (spec: `docs/workspace-model.md` §3 "Interactive sessions" +
  "Write authority"): it sees the point, the member table and READ access to
  the member repositories, spawns tasks for changes, and gets NO worktrees of
  its own. Its ONE write is the workspace's own `CONTEXT.md` through
  `write_context`/`edit_context`, confined to the workspace point.

  The facts installed here mirror what `EvoGit.ToolRuntime.Executor` puts on a
  workspace tool task — `:workspace`, `:workspace_context_root`,
  `:workspace_point` — MINUS `:member_worktrees`, because this agent owns no
  member worktree (that absence is exactly what makes it read-only, and the
  repo-less gate must not depend on it: see `maybe_block_repo_less/5`).

  What this module OWNS (nothing here duplicates the writable-workspace cases
  in `../tools_test.exs` or the pure scope math in
  `workspace_scope_test.exs`):
    * every member write tool is refused by the REPO-LESS gate and touches
      nothing in the member repository — file writers, `make_dir`, the shell in
      foreground AND the detached `run_in_background` start, and `run_git`;
    * `write_context`/`edit_context` ARE allowed and confined to the workspace
      point: inside succeeds, outside the point is refused, and a target
      reached THROUGH the member symlink is refused (it resolves outside);
    * the task-control (`genesis_*`) tools that spawn tasks for changes are NOT
      blocked by the repo-less gate — they reach their own authorization
      boundary;
    * the workspace facts are REQUIRED: a plain repo-less process (no
      `:workspace`/`:workspace_context_root`) still refuses `write_context`.

  `async: true` — every test runs in its own `:tmp_dir` with process-local
  state only: no BEAM-global env var, no app-global singleton, no shared ETS
  table, and no git subprocess (`commit: false` everywhere).
  """
  use ExUnit.Case, async: true

  alias EvoGit.Agent.ToolNames
  alias EvoGit.Agent.Tools

  @moduletag :tmp_dir

  @point "vct:///workspaces/demo"

  # Every process-dictionary key the setup installs, so `on_exit` leaves the
  # test process clean (belt-and-braces, each test process is otherwise fresh).
  @pd_keys [
    :repo_less,
    :workspace,
    :workspace_context_root,
    :workspace_point,
    :repo_path,
    :repo_root,
    :evogit_repo_id,
    :foreign_repos
  ]

  setup %{tmp_dir: tmp_dir} do
    ws_dir = Path.join(tmp_dir, "workspace")
    member_dir = Path.join(tmp_dir, "member")
    File.mkdir_p!(ws_dir)
    File.mkdir_p!(member_dir)
    # The workspace's physical dir holds ONE symlink per member, NAMED BY THE
    # MEMBER `id` — the shape `EvoGit.VCT.Materialize` produces. Resolving it
    # lands OUTSIDE the workspace root, which is what the context scope check
    # must refuse.
    :ok = File.ln_s(member_dir, Path.join(ws_dir, "m1"))

    Process.put(:repo_less, true)

    Process.put(:workspace, %{
      "point" => @point,
      "slug" => "demo",
      "name" => "Demo",
      "path" => ws_dir,
      "members" => [
        %{
          "id" => "m1",
          "role" => "primary",
          "name" => "m1",
          "path" => member_dir,
          "point" => nil
        }
      ]
    })

    Process.put(:workspace_context_root, ws_dir)
    Process.put(:workspace_point, @point)
    Process.put(:repo_path, ws_dir)
    Process.put(:repo_root, ws_dir)
    Process.put(:evogit_repo_id, "primary")
    Process.put(:foreign_repos, [])
    # Deliberately NO :member_worktrees — this agent owns none.

    on_exit(fn -> Enum.each(@pd_keys, &Process.delete/1) end)

    %{ws_dir: ws_dir, member_dir: member_dir}
  end

  defp execute(tool, args, ws_dir), do: Tools.execute(tool, args, ws_dir, ws_dir, "./")

  describe "member writes are refused (repo-less gate)" do
    test "every member write tool is refused and creates nothing", %{
      ws_dir: ws_dir,
      member_dir: member_dir
    } do
      calls = [
        {"write", %{"file_path" => "./m1/x.ex", "content" => "x"}},
        {"edit", %{"file_path" => "./m1/x.ex", "old_string" => "a", "new_string" => "b"}},
        {"create_files", %{"paths" => [%{"path" => "./m1/created.ex", "content" => "x"}]}},
        {"make_dir", %{"paths" => ["./m1/newdir"]}},
        {ToolNames.shell_tool_name(),
         %{"command" => "touch #{Path.join(member_dir, "foreground.txt")}"}},
        {"run_git", %{"args" => ["status"]}}
      ]

      for {tool, args} <- calls do
        result = execute(tool, args, ws_dir)
        assert is_binary(result)

        assert result =~ "read-only access to the system",
               "expected #{tool} to be refused by the repo-less gate, got: #{inspect(result)}"

        assert result =~ "is disabled"
      end

      for name <- ["x.ex", "created.ex", "newdir", "foreground.txt"] do
        refute File.exists?(Path.join(member_dir, name)),
               "expected the member repository to stay untouched, found #{name}"
      end
    end

    test "an existing member file is never modified", %{
      ws_dir: ws_dir,
      member_dir: member_dir
    } do
      target = Path.join(member_dir, "keep.ex")
      File.write!(target, "original\n")

      result =
        execute("write", %{"file_path" => "./m1/keep.ex", "content" => "clobbered\n"}, ws_dir)

      assert result =~ "read-only access to the system"
      assert File.read!(target) == "original\n"
    end

    test "a detached shell start is refused with the dedicated background message", %{
      ws_dir: ws_dir,
      member_dir: member_dir
    } do
      marker = Path.join(member_dir, "background.txt")

      result =
        execute(
          ToolNames.shell_tool_name(),
          %{"command" => "touch #{marker}", "run_in_background" => true},
          ws_dir
        )

      assert result =~ "read-only access to the system"
      assert result =~ "BACKGROUND"
      assert result =~ "run_in_background"
      refute File.exists?(marker)
    end
  end

  describe "the workspace's own CONTEXT.md is the ONE write" do
    test "write_context inside the workspace point succeeds", %{ws_dir: ws_dir} do
      result =
        execute(
          "write_context",
          %{"dir_path" => ".", "content" => "# Demo\n", "commit" => false},
          ws_dir
        )

      assert result =~ "Successfully updated CONTEXT.md"
      assert File.read!(Path.join(ws_dir, "CONTEXT.md")) == "# Demo\n"
    end

    test "write_context outside the workspace point is refused", %{
      ws_dir: ws_dir,
      tmp_dir: tmp_dir
    } do
      sibling = Path.join(tmp_dir, "sibling")
      File.mkdir_p!(sibling)

      result =
        execute(
          "write_context",
          %{"dir_path" => sibling, "content" => "# Elsewhere\n", "commit" => false},
          ws_dir
        )

      assert result =~ "may only maintain the workspace's own context"
      refute File.exists?(Path.join(sibling, "CONTEXT.md"))
    end

    test "write_context THROUGH a member symlink is refused and writes nothing", %{
      ws_dir: ws_dir,
      member_dir: member_dir
    } do
      result =
        execute(
          "write_context",
          %{"dir_path" => "./m1", "content" => "# Member\n", "commit" => false},
          ws_dir
        )

      assert result =~ "may only maintain the workspace's own context"
      refute File.exists?(Path.join(member_dir, "CONTEXT.md"))
    end

    test "edit_context inside the workspace point succeeds", %{ws_dir: ws_dir} do
      File.write!(Path.join(ws_dir, "CONTEXT.md"), "# Demo\n\nBody.\n")

      result =
        execute(
          "edit_context",
          %{
            "dir_path" => ".",
            "old_string" => "# Demo",
            "new_string" => "# Demo Renamed",
            "commit" => false
          },
          ws_dir
        )

      assert result =~ "updated successfully"

      content = File.read!(Path.join(ws_dir, "CONTEXT.md"))
      assert content =~ "# Demo Renamed"
      assert content =~ "Body."
    end

    test "without workspace facts write_context stays refused (plain repo-less session)", %{
      ws_dir: ws_dir
    } do
      Process.delete(:workspace)
      Process.delete(:workspace_context_root)

      result =
        execute(
          "write_context",
          %{"dir_path" => ".", "content" => "# Demo\n", "commit" => false},
          ws_dir
        )

      assert result =~ "read-only access to the system"
      refute File.exists?(Path.join(ws_dir, "CONTEXT.md"))

      # An EMPTY workspace map is not enough either: the facts must be real.
      Process.put(:workspace, %{})

      result =
        execute(
          "write_context",
          %{"dir_path" => ".", "content" => "# Demo\n", "commit" => false},
          ws_dir
        )

      assert result =~ "read-only access to the system"
      refute File.exists?(Path.join(ws_dir, "CONTEXT.md"))
    end
  end

  describe "read access and task spawning" do
    test "READ access to the member repositories is kept", %{
      ws_dir: ws_dir,
      member_dir: member_dir
    } do
      File.write!(Path.join(member_dir, "notes.txt"), "member notes\n")

      result = execute("read", %{"file_path" => "./m1/notes.txt"}, ws_dir)

      assert result =~ "member notes"
    end

    test "task-spawning genesis_* tools are NOT blocked by the repo-less gate", %{
      ws_dir: ws_dir
    } do
      for name <- EvoGit.Agent.Tools.GenesisTools.names() do
        result = execute(name, %{}, ws_dir)
        assert is_binary(result)

        refute result =~ "read-only access to the system",
               "expected #{name} to reach its own boundary instead of the repo-less gate, " <>
                 "got: #{inspect(result)}"
      end

      # `genesis_start_task` is THE tool that spawns a task for changes; here it
      # stops at its own (fail-closed) authorization boundary, which proves the
      # call reached the task-control dispatcher.
      spawner = execute("genesis_start_task", %{}, ws_dir)
      assert spawner =~ "Error:"
      refute spawner =~ "read-only access to the system"
    end
  end
end
