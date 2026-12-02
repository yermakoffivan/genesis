defmodule EvoDashWeb.ProjectsLive.FixIssueTest do
  @moduledoc """
  `EvoDashWeb.ProjectsLive.FixIssue.start/3` is the ONE shared `:evolve` start
  path of a GitHub "Fix this issue" launch, callable from the
  `EvoDashWeb.WorkbenchGitHub` LiveComponent and from any LiveView — so a fix
  started on `/processes` or `/system` behaves EXACTLY like one started on
  `/projects`.

  These are UNIT tests of that boundary: `start/3` answers
  `{:ok, task, destination_url}` | `{:error, message}` (the message is already
  translated, the caller only flashes it). They pin

    * the admitted path — `DraftScope.exec_path/1` of the SELECTION, so a
      repository selection admits its OS path and a WORKSPACE selection admits
      its own `vct:///workspaces/<slug>` point (never a member's OS path);
    * the launch policy — `LaunchOptions.apply/2` (the same policy task submit
      uses) and the `mode: "simple"` / `objective: "Fix <title>\\n\\n<markdown>"`
      payload, which is an agent prompt and never translated;
    * the destination — `WorkbenchComponent.navigation_path("/projects", …)`
      with the selection AND the viewed node preserved;
    * every refusal as a VALUE, nothing swallowed: no selection, an unusable
      remote node, `:no_task_model`, a guarded start failure.

  SEAMS (hermetic, no network, no real gh/git, no sleeps):
  `EvoGit.TaskRegistry.server/0` resolves the `:evogit_task_registry_server`
  process-dictionary key at CALL time, and `FixIssue.start/3` calls it in the
  caller's process, so a stub GenServer installed here sees the EXACT opts the
  shared path hands to `TaskRegistry.start_task/2` (that is what proves the
  workspace point itself is admitted — the real registry would rewrite it in
  the core). The stub is per-test-process, so this module stays `async: true`.
  The model bundle is built with the production `Project.load_model_selection_from_config/2`
  (the same bundle the page holds), so `LaunchOptions.apply/2` runs for real.
  Remote usability is the `:gate_active?` assign the GitHub component computes
  from `RemoteGateComponents.gate_active?/1`, so a test drives the gate by that
  assign instead of a connection status map.

  KNOWN LIMITATION (production, not this test): the remote branch calls
  `EvoDash.NodeContext.start_task/3` → `EvoGit.RemoteNode.start_task/3`, which
  has no injectable seam — a fake node fails fast in `:erpc` and a real peer
  node is out of reach of a hermetic test. The remote test therefore pins that
  the REMOTE call is taken (the local registry stub is never touched) and that
  the real transport reason is surfaced verbatim; a remote SUCCESS — and with
  it the `node=<id>` destination assertion — is unreachable without a seam.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.FixIssue
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoGit.TaskInfo

  @workspace_point "vct:///workspaces/foobar"
  @repo_path "/Source/repo"
  @remote_node :"genesis_remote@127.0.0.1"
  @remote_id "target-a"

  defmodule RegistryStub do
    @moduledoc false
    # Stands in for `EvoGit.TaskRegistry` through its documented
    # `:evogit_task_registry_server` seam: it forwards every `start_task` call
    # (id, type, opts) to the test process and answers with the configured
    # reply, so the test can assert the exact launch payload AND simulate a
    # refused start without touching the shared registry or the store.
    use GenServer

    def start(reply_fun), do: GenServer.start_link(__MODULE__, {self(), reply_fun})

    @impl true
    def init({owner, reply_fun}), do: {:ok, %{owner: owner, reply_fun: reply_fun}}

    @impl true
    def handle_call({:start_task, id, type, opts}, _from, state) do
      send(state.owner, {:registry_start_task, id, type, opts})
      {:reply, state.reply_fun.(id, type, opts), state}
    end
  end

  # Installs the stub as THIS process' task registry (the seam is resolved from
  # the caller's process dictionary, so it cannot leak into another test).
  defp install_registry(reply_fun) do
    {:ok, pid} = RegistryStub.start(reply_fun)
    Process.put(:evogit_task_registry_server, pid)
    pid
  end

  defp install_registry, do: install_registry(&started/3)

  defp started(id, type, opts) do
    {:ok,
     %TaskInfo{id: id, type: type, status: :running, opts: opts, started_at: DateTime.utc_now()}}
  end

  defp configured_bundle do
    Project.load_model_selection_from_config(
      %{
        llm: %{
          providers: [
            %{
              id: "account-a",
              provider: "anthropic",
              models: ["plain-model"],
              default_model: "plain-model"
            }
          ]
        }
      },
      false
    )
  end

  defp assigns, do: assigns(%{})

  defp assigns(overrides) do
    Map.merge(
      %{
        active_project_path: @repo_path,
        current_node_id: nil,
        current_node: node(),
        model_selection: configured_bundle(),
        model_selection_scope: nil,
        model_selection_ready?: true,
        selected_model_spec: %{}
      },
      overrides
    )
  end

  defp query_params(url) do
    url |> URI.parse() |> Map.get(:query) |> URI.decode_query()
  end

  describe "a started fix task" do
    test "a repository selection starts one :evolve task on its OS path" do
      install_registry()

      assert {:ok, task, destination} = FixIssue.start(assigns(), "Broken login", "Body line")

      assert_received {:registry_start_task, id, :evolve, opts}
      # The returned task is the one the registry admitted, and the payload is
      # the launch policy's own: the selection's OS path, the simple mode and an
      # agent prompt (`Fix <title>\n\n<markdown>`, never translated).
      assert task.id == id
      assert opts[:path] == @repo_path
      assert opts[:mode] == "simple"
      assert opts[:objective] == "Fix Broken login\n\nBody line"
      # LaunchOptions.apply/2 ran: an Auto selection threads no model lock but
      # always states the agent-state default explicitly.
      assert opts[:persistent_state] == true
      refute Keyword.has_key?(opts, :model_id_locked)
      # The destination is the started task's own page with the selection
      # preserved and NO node param (a local mount has no viewed target).
      parsed = URI.parse(destination)
      assert parsed.path == "/projects"
      query = query_params(destination)
      assert query["project"] == @repo_path
      assert query["wb_task"] == "1"
      refute Map.has_key?(query, "node")
    end

    test "a workspace selection admits its own point, never a member path" do
      install_registry()

      assigns = assigns(%{active_project_path: @workspace_point})

      assert {:ok, task, destination} = FixIssue.start(assigns, "Broken search", "Body line")

      assert_received {:registry_start_task, id, :evolve, opts}
      assert task.id == id
      # The workspace POINT is the admitted value: the workspace is the project
      # unit and the core resolves the point to the member repositories, so no
      # member OS path is ever invented here.
      assert opts[:path] == @workspace_point
      assert opts[:mode] == "simple"
      assert opts[:objective] == "Fix Broken search\n\nBody line"
      # ...and the point survives into the destination untouched.
      assert query_params(destination)["project"] == @workspace_point
      assert query_params(destination)["wb_task"] == "1"
    end

    test "a guarded start failure carries the real reason, never a fake success" do
      install_registry(fn _id, _type, _opts -> {:error, {:evolve_refused, :no_repo}} end)

      assert FixIssue.start(assigns(), "Broken login", "Body line") ==
               {:error, "Failed to start task: {:evolve_refused, :no_repo}"}

      # The launch WAS attempted (this is a failure, not a refusal)...
      assert_received {:registry_start_task, _id, :evolve, _opts}
    end

    test "a dead registry is reported instead of crashing the caller" do
      Process.put(:evogit_task_registry_server, :missing_fix_issue_registry)

      assert {:error, message} = FixIssue.start(assigns(), "Broken login", "Body line")
      assert message =~ "Failed to start task: {:exit, {:noproc, "
    end
  end

  describe "refusals start nothing" do
    test ":no_task_model names the model settings fix" do
      install_registry()

      bundle = Project.load_model_selection_from_config(%{llm: %{providers: []}}, false)
      # The guard setup itself: an unconfigured picker bundle offers no model.
      assert bundle.model_selections == []

      assert FixIssue.start(assigns(%{model_selection: bundle}), "Broken login", "Body line") ==
               {:error, "Configure a model on this server before launching a task."}

      refute_received {:registry_start_task, _id, _type, _opts}
    end

    test "a nil, blank or absent selection is refused" do
      install_registry()

      for assigns <- [
            assigns(%{active_project_path: nil}),
            assigns(%{active_project_path: ""}),
            assigns(%{active_project_path: "   "}),
            Map.delete(assigns(), :active_project_path)
          ] do
        assert FixIssue.start(assigns, "Broken login", "Body line") ==
                 {:error, "Select a workspace before starting a task."}
      end

      refute_received {:registry_start_task, _id, _type, _opts}
    end

    test "an unusable remote node asks for the connection first" do
      install_registry()

      # Every shape of "a remote target is viewed but not usable": the gate is
      # active (the `:gate_active?` assign the GitHub component computes from
      # `RemoteGateComponents`), the target is also still connecting, and the
      # pending-remote case where the selected target resolves to the LOCAL
      # node (or to nothing yet).
      for assigns <- [
            assigns(%{
              current_node_id: @remote_id,
              current_node: @remote_node,
              gate_active?: true
            }),
            assigns(%{
              current_node_id: @remote_id,
              current_node: @remote_node,
              gate_active?: true,
              remote_status: %{phase: :connecting}
            }),
            assigns(%{current_node_id: @remote_id, current_node: node()}),
            assigns(%{current_node_id: @remote_id, current_node: nil})
          ] do
        assert FixIssue.start(assigns, "Broken login", "Body line") ==
                 {:error, "Connect to the remote node before starting a task."}
      end

      refute_received {:registry_start_task, _id, _type, _opts}
    end
  end

  describe "a viewed remote node" do
    test "uses the remote start, never the local registry" do
      install_registry()

      assigns =
        assigns(%{
          current_node_id: @remote_id,
          current_node: @remote_node,
          remote?: true,
          gate_active?: false,
          model_selection_scope: {@remote_id, @remote_node}
        })

      assert {:error, message} = FixIssue.start(assigns, "Broken login", "Body line")

      # The REMOTE branch ran: the local registry stub was never called, and the
      # node's own transport answer is surfaced verbatim (nothing swallowed, no
      # invented success).
      refute_received {:registry_start_task, _id, _type, _opts}
      assert message =~ "Failed to start task: "
      assert message =~ "{:erpc, "
    end
  end
end
