defmodule EvoGit.TaskRegistry.TaskExecutorGenesisWorkspaceTest do
  @moduledoc """
  Pins the WORKSPACE ENTRY-POINT fixes of `EvoGit.TaskRegistry.TaskExecutor`.

  * A `:genesis` task admitted on a workspace point must be a CLEAN ordinary
    repository run in the PRIMARY member: `genesis_repo_opts!/1` rewrites
    `:path` to that member's OS path and drops the workspace location facts
    (`:workspace`, `:workspace_point`, `:vct_point`) AND the admission-forced
    `:persistent_state` (a workspace run forces it `false`, but the genesis run
    it becomes is an ordinary repo run and must stay persistent/pausable).
    The resulting runtime opts are byte-identical to a plain genesis run on the
    same path.
  * A `:reflect` task is REPO-LESS: a workspace point cannot be its subject, so
    `execute_task/4` refuses it (`:workspace_not_supported_for_reflect`) instead
    of running the repo-less agent with the workspace silently ignored.

  `async: true`: every function exercised here is pure (or answers the refusal
  before touching the scheduler), so no global state is mutated.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Core.Workspace
  alias EvoGit.TaskRegistry.Pause
  alias EvoGit.TaskRegistry.RuntimeOpts
  alias EvoGit.TaskRegistry.TaskExecutor

  @point "vct:///workspaces/gw"

  setup do
    base = Path.join(System.tmp_dir!(), "evogit_genesis_ws_#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf(base) end)

    primary = Path.join(base, "primary")
    secondary = Path.join(base, "secondary")
    File.mkdir_p!(primary)
    File.mkdir_p!(secondary)

    %{
      workspace_dir: Path.join(base, "workspace-view"),
      facts: facts(primary, secondary),
      primary: primary
    }
  end

  test "a workspace genesis is rewritten into an ordinary primary-member run", %{
    workspace_dir: workspace_dir,
    facts: facts,
    primary: primary
  } do
    admitted = [
      path: workspace_dir,
      mode: "new",
      prompt: "Build it",
      objective: "Build it",
      vct_point: @point,
      workspace: facts,
      workspace_point: @point,
      # Admission FORCES this false for a workspace run.
      persistent_state: false
    ]

    cleaned = TaskExecutor.genesis_repo_opts!(admitted)

    assert cleaned[:path] == primary
    refute Keyword.has_key?(cleaned, :workspace)
    refute Keyword.has_key?(cleaned, :workspace_point)
    refute Keyword.has_key?(cleaned, :vct_point)
    refute Keyword.has_key?(cleaned, :persistent_state)
    # Everything that names the RUN is untouched.
    assert cleaned[:mode] == "new"
    assert cleaned[:prompt] == "Build it"

    # The rewrite yields EXACTLY the runtime opts of an ordinary genesis task on
    # the primary member's path.
    {nil, workspace_runtime} =
      RuntimeOpts.build_common_runtime_opts(cleaned, "gw-1", :genesis)

    {nil, plain_runtime} =
      RuntimeOpts.build_common_runtime_opts(
        [path: primary, mode: "new", prompt: "Build it", objective: "Build it"],
        "gw-1",
        :genesis
      )

    assert workspace_runtime == plain_runtime
    # Not forced non-persistent any more.
    assert Keyword.fetch!(workspace_runtime, :persistent_state) == true

    # …and the pure pause rule admits it, unlike the untouched workspace opts.
    assert Pause.dirty_pausable?(%{id: "gw-1", opts: cleaned}, true)
    refute Pause.dirty_pausable?(%{id: "gw-1", opts: admitted}, true)
  end

  test "an ordinary genesis task's opts are returned unchanged" do
    opts = [path: "/tmp/repo", mode: "new", prompt: "p", persistent_state: false]
    assert TaskExecutor.genesis_repo_opts!(opts) == opts
  end

  test "a :reflect task on a workspace point is refused, never run repo-less", %{
    workspace_dir: workspace_dir,
    facts: facts
  } do
    opts = [
      path: workspace_dir,
      workspace: facts,
      workspace_point: @point,
      objective: "introspect"
    ]

    assert TaskExecutor.execute_task(:reflect, opts, "reflect-ws-1") ==
             {:error, :workspace_not_supported_for_reflect}
  end

  defp facts(primary, secondary) do
    %Workspace{
      point: @point,
      slug: "gw",
      name: "Genesis Workspace",
      path: Path.dirname(primary),
      members: [
        %Workspace.Member{id: "primary", role: "primary", name: "primary", path: primary},
        %Workspace.Member{id: "secondary", role: "member", name: "secondary", path: secondary}
      ]
    }
    |> Workspace.to_map()
  end
end
