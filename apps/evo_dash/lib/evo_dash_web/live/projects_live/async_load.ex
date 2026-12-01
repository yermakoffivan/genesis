defmodule EvoDashWeb.ProjectsLive.AsyncLoad do
  @moduledoc """
  Async node-aware loads for `EvoDashWeb.ProjectsLive`.

  Coordinator for the node-aware loads that must NOT run in the LiveView
  process (custom agents, canonical provider/model selections, the workspace
  roster, remote project config and the notified-terminal-id seed). All loads
  run in ONE supervised `EvoDash.TaskSupervisor` task per connected
  handle_params run so the LiveView process never blocks on cross-node RPCs or
  on the task store — the remote path would otherwise serialize several `:erpc`
  round-trips on every navigation, and even the LOCAL store reads can take
  seconds.

  Under the phase-2 workspace-as-project model (`docs/workspace-model.md`) a
  project IS a workspace, so the roster this batch seeds is the core's flat
  `t:EvoGit.VCT.workspace_entry/0` list (`EvoDash.NodeContext.workspace_entries/1`)
  — the ONE project list the page holds.

  This batch is the SINGLE seed for that list and the notified-id set:
  `mount/3` seeds those assigns EMPTY (`projects: []`,
  `notified_task_ids: MapSet.new()`, `notified_task_ids_ready?: false`) so the
  first paint never touches the store, and the continuation fills them a frame
  later (the mount's project auto-activation is likewise deferred to the
  continuation — see `ProjectsLive.maybe_auto_activate_project/1`).
  `terminal_ids` is loaded only for a LOCAL context that has not been seeded
  yet; a remote/pending context or an already-seeded socket leaves it nil.

  Results arrive as a single `{:async_project_load, node, prev_node_id, path,
  results}` message; `handle_result/5` drops stale results using node, target
  id, active path and monotonic generation. A selection snapshot prevents a
  delayed batch from replacing a newer user choice. It reports whether it
  applied anything, so the caller only runs post-apply follow-ups
  (auto-activation, GitHub detection) for results that actually landed.

  The batch BODY is resolved from the `:projects_async_load_runner` seam AT
  SPAWN TIME through `EvoDash.Seam.get/2` (a 0-arity fun; default
  `fn -> default_batch(node, remote?, current_node_id, path, seed_terminal_ids?,
  auto_activate?) end`) and runs inside `EvoDash.SafeCall.run/1`, so an injected
  batch that exits/raises (e.g. `fn -> exit(:boom) end`) cannot crash anything.
  Failure is reported through the same scoped message and invalidates picker
  readiness without reconciling or persisting the selected/pending choice.
  Because the seam is chain-scoped, an override installed by one test never
  reaches a page mounted by another.
  """

  alias EvoDash.NodeContext
  alias EvoDashWeb.LLMSelection
  alias EvoDashWeb.ProjectsLive.Notifications
  alias EvoDashWeb.ProjectsLive.ModelSelectionScope
  alias EvoDashWeb.ProjectsLive.Project
  alias EvoDashWeb.ProjectsLive.StatePersistence
  alias EvoDashWeb.ProjectsLive.Workspace

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  @doc """
  Spawns the grouped async node-aware load for the current handle_params run
  and returns the socket with its new load-generation token.

  Captures the resolved node, target id, generation, current selection,
  pre-`assign_node` node id, remote state, and active project path at spawn
  time. The task body runs OUTSIDE the LiveView process; dead renders
  skip the spawn entirely (the assigns are seeded in mount/3 and filled by the
  connected run).

  Two extra result keys ride along:

    * `terminal_ids` — the notified-task-id SEED, computed inside the task and
      only when this is a LOCAL context whose set has not been seeded yet
      (`nil` otherwise, so a remote/pending context and any later refresh
      never re-seed it).
    * `auto_activate?` — whether the caller's auto-activation continuation
      should run, so the continuation may auto-activate the newest-opened
      project.
  """
  def maybe_spawn(socket, prev_node_id) do
    if connected?(socket) do
      %{current_node: node} = socket.assigns
      remote? = socket.assigns[:remote?] == true
      current_node_id = socket.assigns[:current_node_id]
      path = socket.assigns[:active_project_path]

      seed_terminal_ids? =
        current_node_id == nil and socket.assigns[:notified_task_ids_ready?] != true

      auto_activate? = socket.assigns[:auto_activate_candidate?] == true
      seq = System.unique_integer([:positive, :monotonic])
      selection_snapshot = selection_candidate(socket.assigns)

      socket =
        socket
        |> assign(:projects_load_seq, seq)
        |> assign(:model_selection_ready?, false)
        # A new load generation retires the previous failure: readiness alone
        # gates the form's "Loading models…" state, so a stale error would
        # otherwise keep the error banner up while the fresh batch is running.
        |> assign(:model_selection_error, nil)

      parent = self()

      # Resolved at spawn time so runner failures use the same scoped delivery
      # path as production store/RPC failures.
      runner =
        EvoDash.Seam.get(:projects_async_load_runner, fn ->
          default_batch(
            node,
            remote?,
            current_node_id,
            path,
            seed_terminal_ids?,
            auto_activate?
          )
        end)

      scope = %{seq: seq, node_id: current_node_id, selection: selection_snapshot}

      deliver = fn results ->
        send(
          parent,
          {:async_project_load, node, prev_node_id, path, Map.put(results, :load_scope, scope)}
        )
      end

      case EvoDash.SafeCall.run(fn ->
             Task.Supervisor.start_child(EvoDash.TaskSupervisor, fn ->
               # Store/RPC exits must always settle the picker, never leave the
               # old bundle launchable or a loading flag stuck.
               results =
                 case EvoDash.SafeCall.run(runner) do
                   {:ok, results} when is_map(results) -> results
                   {:ok, _invalid} -> %{batch_error: :invalid_batch_result}
                   {:error, reason} -> %{batch_error: reason}
                 end

               deliver.(results)
             end)
           end) do
        {:ok, {:ok, _pid}} -> :ok
        {:ok, {:error, reason}} -> deliver.(%{batch_error: reason})
        {:error, reason} -> deliver.(%{batch_error: reason})
      end

      socket
    else
      socket
    end
  end

  @doc """
  The DEFAULT async batch body — today's grouped node-aware loads.

  Runs OFF the LiveView process (inside the supervised task spawned by
  `maybe_spawn/2`). Returns the `results` map carried by the
  `{:async_project_load, node, prev_node_id, path, results}` message. Public so
  the `:projects_async_load_runner` seam's default can reference it and tests
  can call it directly.
  """
  def default_batch(node, remote?, current_node_id, path, seed_terminal_ids?, auto_activate?)

  # A pending remote target still resolves to the dashboard's local BEAM node.
  # Do not read its agents/config or consume a pending remote model restore.
  # The batch stays self-describing: the pending guard DROPS it downstream, and
  # an applied-but-keyless map would otherwise look like a silent picker load.
  def default_batch(target_node, _remote?, current_node_id, _path, _seed?, _auto?)
      when not is_nil(current_node_id) and (is_nil(target_node) or target_node == node()) do
    %{
      projects: [],
      terminal_ids: nil,
      auto_activate?: false,
      model_selection: {:error, :model_selection_pending_remote}
    }
  end

  def default_batch(node, remote?, current_node_id, path, seed_terminal_ids?, auto_activate?) do
    {custom_agents, model_selection_enabled} = load_custom_agents(node)
    model_selection = Project.load_model_selection(node, model_selection_enabled)
    projects = load_projects(remote?, current_node_id, node)
    primary_path = primary_member_path(projects, path)

    %{
      custom_agents: custom_agents,
      model_selection_enabled: model_selection_enabled,
      model_selection: model_selection,
      projects: projects,
      terminal_ids: if(seed_terminal_ids?, do: Notifications.load_terminal_ids()),
      auto_activate?: auto_activate?
    }
    |> Map.merge(remote_extras(node, remote?, path, primary_path))
  end

  @doc """
  Applies an async load result, dropping stale results (the captured node or
  active project path no longer matches the current socket).

  Returns `{socket, applied?}` — `applied?` is false for a dropped result, so
  the caller can skip every post-apply follow-up (project auto-activation,
  GitHub upstream detection) for a result that never landed.

  Canonical model selections are reconciled against the current node's picker
  bundle on every refresh, including same-node profile/model/effort removal.
  The shared helper also migrates a carried legacy profile id and resolves
  defaults. An explicit Auto is an empty map; nil means uninitialized/default.
  A pending browser restore is applied when the bundle arrives; a user choice
  made after the load started is left alone and validated again at submission.
  Unstamped legacy profile payloads remain supported for old callers.

  `terminal_ids` (when present as a `MapSet`) seeds/merges the notified-task-id
  set and marks it READY — the notification scan is skipped entirely until
  then, so an empty set can never fire a notification for every historical
  task. `auto_activate?` is not assigned here; the caller reads it.

  After a roster lands, a LOCAL context whose selected workspace has a resolved
  primary member re-reads that member's `genesis.toml`
  (`Project.refresh_config/2`): this is the deep-link follow-up that fills
  `project_config` when the selection settled without an activation of its own.
  """
  def handle_result(socket, node, prev_node_id, path, results) do
    %{active_project_path: active_path, current_node: current_node} = socket.assigns

    pending_remote? = ModelSelectionScope.pending_remote?(socket.assigns)

    cond do
      # A dropped result must never leave `ready? == false` with no error (the
      # form would render "Loading models…" forever): `settle_dropped/2` keeps
      # an already-applied valid bundle launchable and otherwise records a
      # typed, retryable outcome.
      pending_remote? ->
        {ModelSelectionScope.settle_dropped(socket, :model_selection_pending_remote), false}

      node != current_node or path != active_path or stale_scope?(socket, results) ->
        {ModelSelectionScope.settle_dropped(socket, :model_selection_superseded), false}

      Map.has_key?(results, :batch_error) ->
        {ModelSelectionScope.invalidate(socket, results.batch_error), false}

      true ->
        socket = apply_model_selection(socket, prev_node_id, results)

        socket =
          case Map.get(results, :terminal_ids) do
            %MapSet{} = terminal_ids ->
              socket
              |> assign(
                :notified_task_ids,
                MapSet.union(socket.assigns[:notified_task_ids] || MapSet.new(), terminal_ids)
              )
              |> assign(:notified_task_ids_ready?, true)

            _ ->
              socket
          end

        # Apply every remaining key the task included. Remote-only keys
        # (`project_config`, `worktree_script`, `commands`, `task_mode`,
        # `task_mode_info`) are absent from the results map for local nodes and
        # are skipped here — the local activation / `Project.refresh_config/2`
        # path owns those assigns. `:terminal_ids` / `:auto_activate?` are
        # consumed above (not assign names).
        socket =
          Enum.reduce(results, socket, fn
            {:model_selection, _}, sock -> sock
            {:load_scope, _}, sock -> sock
            {:model_profiles, _}, sock -> sock
            {:default_selected_model_id, _}, sock -> sock
            {:terminal_ids, _}, sock -> sock
            {:auto_activate?, _}, sock -> sock
            {:projects, _}, sock -> assign(sock, :projects, results.projects)
            {key, value}, sock -> assign(sock, key, value)
          end)

        {maybe_refresh_config(socket), true}
    end
  end

  @doc """
  Loads the node's custom agents (agents.toml) and whether its model-selection
  script is configured, for the task form's agent select and the model
  select's "Auto (by rules)" option. Node-aware via `EvoDash.NodeContext`,
  which degrades to empty agents on transport failure. A
  configured-but-broken script still counts as enabled (script non-nil),
  matching `EvoGit.CustomAgents.ModelSelector.enabled?/0` semantics.
  """
  def load_custom_agents(node) do
    case NodeContext.list_custom_agents(node) do
      {:ok, %{agents: agents, model_selection_script: script}} ->
        {agents, is_binary(script) and script != ""}

      _ ->
        {[], false}
    end
  end

  @doc """
  The node's WORKSPACE roster (the project list): the core's flat
  `t:EvoGit.VCT.workspace_entry/0` maps in stored order (first member =
  primary), read in ONE batched call.

  A pending/error remote context (`remote? == false` with a `current_node_id`
  set) answers `[]` — another node's projects must never render — and a failed
  read degrades to `[]`.

  Callers must run this OUTSIDE the LiveView process (it is used by the async
  load batch here and by `ProjectsLive`'s `{:vct_updated, node}` handler task).
  """
  def load_projects(remote?, current_node_id, node) do
    if not remote? and is_binary(current_node_id) do
      []
    else
      case EvoDash.SafeCall.run(fn -> NodeContext.workspace_entries(node) end) do
        {:ok, list} when is_list(list) -> Enum.filter(list, &is_map/1)
        _ -> []
      end
    end
  end

  # The selected workspace's resolved PRIMARY member path (the legacy
  # single-repo root for genesis.toml / worktree / dev commands), or nil when
  # the selection is not (yet) a known workspace.
  defp primary_member_path(projects, point) when is_list(projects) and is_binary(point) do
    projects |> Workspace.entry(point) |> Workspace.primary_path()
  end

  defp primary_member_path(_projects, _point), do: nil

  # A LOCAL context with a selected workspace whose primary member resolves to a
  # real OS path re-reads that member's genesis.toml. A remote context keeps the
  # RPC-loaded config that `remote_extras/4` delivered, and a workspace without a
  # resolved member has nothing to read.
  defp maybe_refresh_config(socket) do
    assigns = socket.assigns

    if Map.get(assigns, :remote?, false) != true and
         DraftScopePoint.workspace?(assigns[:active_project_path]) and
         is_binary(Workspace.primary_path(Workspace.selected(assigns))) do
      Project.refresh_config(socket, true)
    else
      socket
    end
  end

  defmodule DraftScopePoint do
    @moduledoc false
    # Thin indirection so the point test stays a pure predicate without
    # aliasing the draft-scope module into every clause above.
    def workspace?(value), do: EvoDashWeb.DraftScope.workspace_point?(value)
  end

  # Remote-only extras: when a remote workspace/project is active — its
  # genesis.toml config / worktree script / commands (read from the PRIMARY
  # MEMBER's repository, since a workspace owns no genesis.toml of its own) and
  # the auto-detected task mode + info message. Omitted entirely for local
  # nodes so the continuation never touches those assigns. A workspace with no
  # resolved member answers the empty/nil shape honestly instead of reading
  # another project's config.
  defp remote_extras(_node, false, _value, _primary_path), do: %{}
  defp remote_extras(_node, nil, _value, _primary_path), do: %{}

  defp remote_extras(node, true, _value, primary_path) do
    cond do
      not is_binary(primary_path) ->
        mode = "evolve_simple"

        %{
          project_config: nil,
          project_config_mtime: nil,
          worktree_script: nil,
          commands: %{},
          task_mode: mode,
          task_mode_info: EvoDashWeb.Helpers.mode_info_message(mode)
        }

      true ->
        config = NodeContext.read_project_config(node, primary_path)

        {project_config, worktree_script, commands} =
          Project.load_project_config(node, primary_path, config)

        mode = Project.detect_mode(node, primary_path)

        %{
          project_config: project_config,
          # Mtime is a local-filesystem freshness gate. The remote path could
          # also exist on this host, so never stat it here.
          project_config_mtime: nil,
          worktree_script: worktree_script,
          commands: commands,
          task_mode: mode,
          task_mode_info: EvoDashWeb.Helpers.mode_info_message(mode)
        }
    end
  end

  defp stale_scope?(socket, %{load_scope: scope}) when is_map(scope) do
    scope.seq != socket.assigns[:projects_load_seq] or
      scope.node_id != socket.assigns[:current_node_id]
  end

  # Legacy test/transport payloads have no scope stamp; actual spawned batches
  # always carry it. The node/path guard still applies to unstamped payloads.
  defp stale_scope?(_socket, _results), do: false

  defp apply_model_selection(socket, _prev_node_id, %{model_selection: {:error, reason}}) do
    ModelSelectionScope.invalidate(socket, reason)
  end

  defp apply_model_selection(socket, _prev_node_id, %{model_selection: data} = results) do
    scope = Map.get(results, :load_scope)

    owned? =
      is_map(scope) or ModelSelectionScope.current(socket.assigns) == {nil, node()}

    if ModelSelectionScope.bundle?(data) and owned? do
      candidate = selection_candidate(socket.assigns)

      socket =
        socket
        |> assign(:model_selection, data)
        |> assign(:model_selection_scope, ModelSelectionScope.current(socket.assigns))
        |> assign(:model_selection_ready?, true)
        |> assign(:model_selection_error, nil)
        |> assign(:provider_profiles, data.provider_profiles)
        |> assign(:model_selections, data.model_selections)

      # Reconcile on EVERY refresh, but never overwrite a newer user choice.
      # Pending restores take precedence and are consumed only after ownership
      # has been established by the guarded load envelope.
      if is_nil(scope) or scope.selection == candidate or
           not is_nil(socket.assigns[:pending_model_selection]) do
        socket
        |> assign(:selected_model_spec, LLMSelection.reconcile(data, candidate))
        |> assign(:pending_model_selection, nil)
        |> StatePersistence.maybe_persist_model_selection()
      else
        socket
      end
    else
      reason =
        if ModelSelectionScope.bundle?(data),
          do: :model_selection_scope_mismatch,
          else: :invalid_model_selection_bundle

      ModelSelectionScope.invalidate(socket, reason)
    end
  end

  # Compatibility for existing page/test callers while the parent migrates
  # from the flat profile picker. Canonical batches never enter this branch.
  defp apply_model_selection(socket, prev_node_id, %{model_profiles: profiles} = results) do
    socket
    |> assign(:model_profiles, profiles)
    |> assign(:selected_model_id, resolve_selected_model_id(socket, prev_node_id, results))
  end

  # A batch WITHOUT a `:model_selection` key is an explicit outcome, not a
  # silent no-op: the picker records a retryable error instead of staying in
  # `ready? == false` / no-error (the endless "Loading models…" state).
  defp apply_model_selection(socket, _prev_node_id, _results),
    do: ModelSelectionScope.invalidate(socket, :model_selection_missing)

  defp selection_candidate(assigns) do
    cond do
      not is_nil(assigns[:pending_model_selection]) -> assigns.pending_model_selection
      Map.has_key?(assigns, :selected_model_spec) -> assigns.selected_model_spec
      true -> assigns[:selected_model_id]
    end
  end

  # Legacy-only selection validation; new batches use the shared canonical
  # reconciler above so provider/model/reasoning validation is never copied.
  defp resolve_selected_model_id(socket, prev_node_id, results) do
    if prev_node_id != socket.assigns[:current_node_id] do
      carried = socket.assigns[:selected_model_id]

      if is_binary(carried) and carried != "" and
           Enum.any?(results.model_profiles, &(Map.get(&1, :id) == carried)) do
        carried
      else
        results.default_selected_model_id
      end
    else
      socket.assigns[:selected_model_id]
    end
  end

  # Kept for the optimistic-forget continuation: only map-shaped roster rows
  # are renderable, so anything else is dropped rather than crashing a render.
  def filter_absolute_projects(projects) when is_list(projects),
    do: Enum.filter(projects, &is_map/1)

  def filter_absolute_projects(_projects), do: []
end
