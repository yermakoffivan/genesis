# Fake connection manager: registering it under the target id in
# `EvoGit.RemoteConnection.Registry` is how the production `status/1` read is
# answered (same pattern as the LiveView suites). Defined ABOVE the async test
# module because an `async: true` module is handed to the runner as soon as its
# `defmodule` is evaluated — anything it `start_supervised!`s at runtime must
# already be compiled.
defmodule EvoDashWeb.TaskExportControllerTest.ConnectionManager do
  use GenServer

  def start_link(args) do
    GenServer.start_link(__MODULE__, args)
  end

  @impl true
  def init({target_id, status}) do
    Registry.register(EvoGit.RemoteConnection.Registry, target_id, :status)
    {:ok, status}
  end

  @impl true
  def handle_call(:status, _from, status), do: {:reply, status, status}
end

defmodule EvoDashWeb.TaskExportControllerTest do
  # async: true — this suite mutates NO process-global state that an async peer
  # reads:
  #
  #   * the `?node=` describe SAVES a connection target with
  #     `EvoGit.RemoteConnections.save/1` — a TOML file under the config dir.
  #     That dir is isolated PER TEST through the test-only `:config_dir_fun`
  #     seam (`EvoDash.Test.ConfigDir.isolate!/1` in `setup` below, installed by
  #     test/test_helper.exs), never a BEAM-global `XDG_CONFIG_HOME` write, and
  #     the request runs in the TEST process, so the override applies directly.
  #     A concurrent async mount therefore resolves its OWN config dir and can
  #     never observe this suite's temp dir (the reverse holds too) — and no
  #     test here writes into the run-wide config dir.
  #   * the two runner seams (`:task_export_task_runner` /
  #     `:task_export_archive_runner`) live in the shared `:evo_dash` app env but
  #     are read ONLY by this controller, which no other suite exercises (grep:
  #     both keys appear in no other test file), and each test restores the
  #     previous value in `on_exit`.
  #   * it writes NOTHING to the shared Store: the task and the archive pages
  #     come from the injected runners.
  use EvoDashWeb.ConnCase, async: true

  # The controller logs a warning for every degraded page; capture it so the
  # suite output stays readable (captured logs are printed on failure).
  @moduletag :capture_log

  alias EvoGit.TaskInfo

  @archive_runner :task_export_archive_runner
  @task_runner :task_export_task_runner

  setup do
    # Per-test config dir (see the module comment). `isolate!/1` creates a unique
    # temp dir, activates it for this process and registers the `File.rm_rf!`
    # cleanup itself; the layout is `<temp dir>/genesis`, the shape
    # `EvoGit.Platform.config_dir/0` resolves for this process.
    EvoDash.Test.ConfigDir.isolate!("evogit_test_config_export")
    :ok
  end

  describe "GET /tasks/:task_id/export" do
    test "returns 404 when the task is missing or its archive is empty", %{conn: conn} do
      # Case 1: the task runner keeps its DEFAULT (the real lite read) here — a
      # nonexistent id must resolve to nil through the real store path, and the
      # archive must never be paged.
      stub_archive_runner(fn node, task_id, opts ->
        send(self(), {:archive_page, node, task_id, opts})
        %{entries: [], total: 0}
      end)

      conn = get(conn, ~p"/tasks/nonexistent-task-id/export")

      assert response(conn, 404) =~ "Task not found"
      refute_received {:archive_page, _, _, _}

      # Case 2: the task exists but has no archive entries.
      task = task_fixture()
      stub_task_runner(fn _node, _task_id -> task end)

      conn = get(conn, ~p"/tasks/#{task.id}/export")

      assert response(conn, 404) =~ "No archive data"
      assert tmp_archive_files(task.id) == []
    end

    test "returns a downloadable JSON attachment with the flat envelope", %{conn: conn} do
      task = task_fixture()

      records = [
        %{
          agent_id: "T1_A1",
          parent_id: nil,
          objective: "Build the feature",
          role: :manager,
          status: :completed,
          # The export-only settings columns are requested from the store AND
          # shipped verbatim in the document, next to a plain mapped column.
          # Per-agent columns only — repository facts never come from here
          # (`docs/workspace-model.md` §3/§4: the document head's
          # `workspace.repos` is the ONE repo source).
          llm_settings: %{model: "test-model"},
          agent_settings: %{max_turns: 10},
          compression_count: 2
        },
        %{
          agent_id: "T2_A1",
          parent_id: "T1_A1",
          objective: "Implement module X",
          role: :executor,
          status: :completed
        }
      ]

      stub_task_runner(fn _node, _task_id -> task end)
      stub_archive_runner(fn _node, _task_id, _opts -> %{entries: records, total: 2} end)

      conn = get(conn, ~p"/tasks/#{task.id}/export")

      body = response(conn, 200)

      [content_disposition] = get_resp_header(conn, "content-disposition")
      assert content_disposition =~ "attachment"
      assert content_disposition =~ "archive-#{task.id}.json"

      [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "application/json"

      decoded = Jason.decode!(body)
      assert is_map(decoded)

      assert MapSet.new(Map.keys(decoded)) ==
               MapSet.new(
                 ~w(task_id task_type repo_path status started_at finished_at agent_count usage archive_records)
               )

      # A LEGACY task (no `:workspace` opt) adds NO workspace key: the document
      # keeps exactly its historical shape (`docs/workspace-model.md` §3).
      refute Map.has_key?(decoded, "workspace")

      assert decoded["task_id"] == task.id
      assert decoded["task_type"] == "genesis"
      assert decoded["repo_path"] == "/tmp/test"
      assert decoded["status"] == "completed"
      assert decoded["started_at"] == "2026-01-01T00:00:00Z"
      assert decoded["finished_at"] == "2026-01-01T00:10:00Z"
      assert decoded["agent_count"] == 3
      assert decoded["usage"] == nil

      exported = decoded["archive_records"]
      assert is_list(exported)
      assert length(exported) == 2

      first = Enum.find(exported, fn record -> record["agent_id"] == "T1_A1" end)
      assert first["objective"] == "Build the feature"
      assert first["role"] == "manager"
      assert first["parent_id"] == nil
      assert first["llm_settings"] == %{"model" => "test-model"}
      assert first["agent_settings"] == %{"max_turns" => 10}
      assert first["compression_count"] == 2

      second = Enum.find(exported, fn record -> record["agent_id"] == "T2_A1" end)
      assert second["parent_id"] == "T1_A1"
      assert second["objective"] == "Implement module X"

      # The temp file is deleted once the adapter has written the body.
      assert tmp_archive_files(task.id) == []
    end

    # `docs/workspace-model.md` §1/§3: a task admitted on a
    # `vct:///workspaces/<slug>` point is a WORKSPACE run — one git repository
    # per member, one result `repos` entry per member and a workspace-context
    # commit in the VCT root repository. The export head carries that as ONE
    # `workspace` block: display name, point, context commit and ONE repo entry
    # per member IN MEMBER ORDER (primary first).
    test "a workspace run exports one repo entry per member, in member order", %{conn: conn} do
      {task, expected} = workspace_task_fixture()

      stub_task_runner(fn _node, _task_id -> task end)

      # Per-agent archive rows NEVER supply repo facts (§4): the retired
      # repo-column values below are deliberately contradictory and must not
      # leak into the workspace block.
      stub_archive_runner(fn _node, _task_id, _opts ->
        %{
          entries: [
            %{
              agent_id: "T1_A1",
              branch_name: "archive-branch-must-not-leak",
              repo_path: "/archive/path/must-not-leak",
              repo_id: "archive-repo-must-not-leak"
            }
          ],
          total: 1
        }
      end)

      decoded = Jason.decode!(response(get(conn, ~p"/tasks/#{task.id}/export"), 200))

      # The workspace facts are ADDED to the flat head, never replace it.
      assert MapSet.new(Map.keys(decoded)) ==
               MapSet.new(
                 ~w(task_id task_type repo_path status started_at finished_at agent_count usage workspace archive_records)
               )

      assert decoded["task_id"] == task.id
      # A workspace owns no OS path of its own: only its members do (§1).
      assert decoded["repo_path"] == nil

      workspace = decoded["workspace"]
      assert is_map(workspace)
      assert MapSet.new(Map.keys(workspace)) == MapSet.new(~w(name point context_commit repos))

      assert workspace["name"] == expected.name
      assert workspace["point"] == expected.point
      assert workspace["context_commit"] == expected.context_commit

      entries = workspace["repos"]
      assert is_list(entries)

      # ONE entry per member, in MEMBER order (primary first) — the fixture ids
      # are deliberately NOT alphabetical, so a sort would fail this.
      assert Enum.map(entries, & &1["id"]) == expected.member_ids
      assert Enum.map(entries, & &1["role"]) == ["primary", "member", "member"]

      for entry <- entries do
        assert MapSet.new(Map.keys(entry)) ==
                 MapSet.new(~w(id name role point path commit_sha branch_name base_sha changed))
      end

      [primary, unchanged, unresolved] = entries

      # The changed member: a branch exists, so `changed` is true.
      assert primary["name"] == "Zeta Core"
      assert primary["point"] == expected.primary_point
      assert primary["path"] == "/repos/zeta-core"
      assert primary["commit_sha"] == expected.primary_commit
      assert primary["branch_name"] == expected.primary_branch
      assert primary["base_sha"] == expected.primary_base
      assert primary["changed"] == true

      # An UNCHANGED member keeps its entry with a nil branch; its commit is
      # the base it started from (nothing was committed there).
      assert unchanged["name"] == "Alpha Docs"
      assert unchanged["path"] == "/repos/alpha-docs"
      assert unchanged["branch_name"] == nil
      assert unchanged["commit_sha"] == expected.unchanged_base
      assert unchanged["base_sha"] == expected.unchanged_base
      assert unchanged["changed"] == false

      # An UNRESOLVED member (its repository ref no longer resolves) keeps its
      # entry with a nil path and no repo facts at all.
      assert unresolved["name"] == "Mid Lib"
      assert unresolved["path"] == nil
      assert unresolved["point"] == nil
      assert unresolved["commit_sha"] == nil
      assert unresolved["branch_name"] == nil
      assert unresolved["base_sha"] == nil
      assert unresolved["changed"] == false

      # The archive still streams verbatim — the record's repo columns are
      # carried as data, and the workspace block above is unchanged by them.
      [record] = decoded["archive_records"]
      assert record["agent_id"] == "T1_A1"
      assert record["branch_name"] == "archive-branch-must-not-leak"

      assert tmp_archive_files(task.id) == []
    end

    test "streams every page in order and asks for the full-fidelity projection",
         %{conn: conn} do
      task = task_fixture()

      page_one = for index <- 1..200, do: %{agent_id: "A#{index}"}
      page_two = for index <- 201..350, do: %{agent_id: "A#{index}"}

      stub_task_runner(fn _node, _task_id -> task end)

      stub_archive_runner(fn _node, _task_id, opts ->
        send(self(), {:archive_page, opts})

        case opts[:offset] do
          0 -> %{entries: page_one, total: 350}
          200 -> %{entries: page_two, total: 350}
        end
      end)

      conn = get(conn, ~p"/tasks/#{task.id}/export")

      decoded = Jason.decode!(response(conn, 200))

      assert Enum.map(decoded["archive_records"], & &1["agent_id"]) ==
               Enum.map(page_one ++ page_two, & &1.agent_id)

      assert_received {:archive_page, first_opts}
      assert first_opts[:offset] == 0
      assert first_opts[:limit] == 200
      assert first_opts[:include_results] == true
      # The export is the full-fidelity consumer: the export-only settings
      # columns are requested too, on EVERY page (not just the first).
      assert first_opts[:include_settings] == true
      # The `total` default is kept — the paging loop stops early on it.
      refute Keyword.has_key?(first_opts, :include_total)

      assert_received {:archive_page, second_opts}
      assert second_opts[:offset] == 200
      assert second_opts[:include_results] == true
      assert second_opts[:include_settings] == true

      refute_received {:archive_page, _opts}
      assert tmp_archive_files(task.id) == []
    end

    test "paging stops on the reported total, a short page or an empty page", %{conn: conn} do
      full = for index <- 1..200, do: %{agent_id: "A#{index}"}
      short = for index <- 201..260, do: %{agent_id: "A#{index}"}

      cases = [
        # A page source that would return a FULL page forever: only the
        # reported `total` (350) can stop the loop.
        {:total, fn _offset -> %{entries: full, total: 350} end, 350, [0, 200]},
        # A lean roster projection reports NO per-page COUNT(*): the short
        # second page is complete data — nothing truncated, no third RPC.
        {:short_second, fn offset -> %{entries: if(offset == 0, do: full, else: short)} end, 260,
         [0, 200]},
        # An empty page ends the loop — it can never spin without a total.
        {:empty_second, fn offset -> %{entries: if(offset == 0, do: full, else: [])} end, 200,
         [0, 200]},
        # A short FIRST page is already complete.
        {:short_first, fn _offset -> %{entries: short} end, 60, [0]}
      ]

      for {label, page_fun, expected_count, expected_offsets} <- cases do
        task = task_fixture()
        stub_task_runner(fn _node, _task_id -> task end)

        stub_archive_runner(fn _node, _task_id, opts ->
          send(self(), {:archive_page, opts[:offset]})
          page_fun.(opts[:offset])
        end)

        decoded = Jason.decode!(response(get(conn, ~p"/tasks/#{task.id}/export"), 200))
        assert length(decoded["archive_records"]) == expected_count, inspect(label)

        for expected_offset <- expected_offsets do
          assert_received {:archive_page, offset}
          assert offset == expected_offset, inspect(label)
        end

        # Exactly these pages — never one more.
        refute_received {:archive_page, _}, inspect(label)
        assert tmp_archive_files(task.id) == []
      end
    end

    test "normalizes non-JSON terms inside archive records", %{conn: conn} do
      task = task_fixture()
      naive = ~N[2026-02-03 04:05:06]
      pid = self()

      stub_task_runner(fn _node, _task_id -> task end)

      stub_archive_runner(fn _node, _task_id, _opts ->
        %{
          entries: [
            %{agent_id: "T1_A1", finished_at: naive, role: :manager, tags: {:a, 1}, pid: pid}
          ],
          total: 1
        }
      end)

      conn = get(conn, ~p"/tasks/#{task.id}/export")

      decoded = Jason.decode!(response(conn, 200))
      [record] = decoded["archive_records"]

      # NaiveDateTime -> ISO-8601 string
      assert record["finished_at"] == "2026-02-03T04:05:06"
      # atom values are encoded as strings (atom keys were stringified too)
      assert record["role"] == "manager"
      # tuples -> lists
      assert record["tags"] == ["a", 1]
      # PIDs -> inspect/1 string
      assert record["pid"] == inspect(pid)
      assert record["agent_id"] == "T1_A1"
    end

    test "a failing page mid-pagination degrades to a truncated but valid document",
         %{conn: conn} do
      task = task_fixture()

      stub_task_runner(fn _node, _task_id -> task end)

      stub_archive_runner(fn _node, _task_id, opts ->
        case opts[:offset] do
          0 -> %{entries: [%{agent_id: "A1"}, %{agent_id: "A2"}], total: 4}
          # A dead store / RPC exit: SafeCall turns this into an error value.
          2 -> raise "store went away"
        end
      end)

      conn = get(conn, ~p"/tasks/#{task.id}/export")

      # Chosen degradation: stop paging, keep what was already written, answer
      # 200 with a valid (truncated) JSON document.
      decoded = Jason.decode!(response(conn, 200))

      assert Enum.map(decoded["archive_records"], & &1["agent_id"]) == ["A1", "A2"]
      assert tmp_archive_files(task.id) == []
    end

    test "a failing first page or an unexpected page shape yields the empty-archive 404",
         %{conn: conn} do
      task = task_fixture()
      stub_task_runner(fn _node, _task_id -> task end)

      for page_fun <- [fn _opts -> raise "store went away" end, fn _opts -> :not_a_page end] do
        stub_archive_runner(fn _node, _task_id, opts -> page_fun.(opts) end)

        conn = get(conn, ~p"/tasks/#{task.id}/export")

        assert response(conn, 404) =~ "No archive data"
        assert tmp_archive_files(task.id) == []
      end
    end

    test "an unencodable record or head field yields a 500 and leaves no temp file",
         %{conn: conn} do
      # Invalid UTF-8 cannot be encoded by Jason. Two shapes: inside a record,
      # and in the document head (`repo_path` from the task's `:path` opt).
      for {task, entries} <- [
            {task_fixture(), [%{agent_id: <<0xFF>>}]},
            {task_fixture(opts: [path: <<0xFF>>]), [%{agent_id: "T1_A1"}]}
          ] do
        stub_task_runner(fn _node, _task_id -> task end)
        stub_archive_runner(fn _node, _task_id, _opts -> %{entries: entries, total: 1} end)

        conn = get(conn, ~p"/tasks/#{task.id}/export")

        assert response(conn, 500) =~ "Archive export failed"
        assert tmp_archive_files(task.id) == []
      end
    end
  end

  describe "GET /tasks/:task_id/export with ?node= param" do
    # The node-aware export resolves `?node=` through EvoGit.RemoteConnections
    # (a TOML file under the config dir); the module-level `setup` already
    # isolates that dir per test through the per-process `:config_dir_fun` seam
    # — the same idiom as page_controller_test / appearance_test.

    test "returns 404 without any read for an unknown or disconnected node", %{conn: conn} do
      stub_task_runner(fn node, task_id ->
        send(self(), {:task_read, node, task_id})
        nil
      end)

      stub_archive_runner(fn node, task_id, opts ->
        send(self(), {:archive_page, node, task_id, opts})
        %{entries: [], total: 0}
      end)

      # Case 1: the target id is not configured at all.
      conn = get(conn, "/tasks/nonexistent-task-id/export?node=unknown-target-id")

      assert response(conn, 404) =~ "Task not found"
      refute_received {:task_read, _, _}
      refute_received {:archive_page, _, _, _}

      # Case 2: the target exists but no connection manager is registered for
      # it, so connection_status/1 degrades to :disconnected → the export must
      # 404 exactly like the local not-found path, without any read.
      id = "export-test-target-#{System.unique_integer([:positive])}"

      {:ok, _target} =
        EvoGit.RemoteConnections.save(%{
          ssh_target: "user@host",
          id: id,
          name: "Export Test Target"
        })

      conn = get(conn, "/tasks/nonexistent-task-id/export?node=" <> id)

      assert response(conn, 404) =~ "Task not found"
      refute_received {:task_read, _, _}
      refute_received {:archive_page, _, _, _}
    end

    test "?node=<connected target> propagates the remote node to both runners", %{conn: conn} do
      id = "export-node-target-#{System.unique_integer([:positive])}"

      {:ok, _target} =
        EvoGit.RemoteConnections.save(%{
          ssh_target: "user@host",
          id: id,
          name: "Export Node Target"
        })

      start_supervised!(
        {EvoDashWeb.TaskExportControllerTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote_export@127.0.0.1", last_error: nil}}}
      )

      task = task_fixture()

      stub_task_runner(fn node, task_id ->
        send(self(), {:task_read, node, task_id})
        task
      end)

      stub_archive_runner(fn node, task_id, opts ->
        send(self(), {:archive_page, node, task_id, opts})
        %{entries: [%{agent_id: "T1_A1"}], total: 1}
      end)

      conn = get(conn, "/tasks/#{task.id}/export?node=" <> id)

      decoded = Jason.decode!(response(conn, 200))
      assert length(decoded["archive_records"]) == 1

      remote_node = :"genesis_remote_export@127.0.0.1"

      assert_received {:task_read, ^remote_node, task_id}
      assert task_id == task.id

      assert_received {:archive_page, ^remote_node, archive_task_id, opts}
      assert archive_task_id == task.id
      assert opts[:include_results] == true
      assert opts[:include_settings] == true
    end

    test "?node=local keeps the local path working", %{conn: conn} do
      task = task_fixture()

      stub_task_runner(fn node, _task_id ->
        send(self(), {:task_read, node})
        task
      end)

      stub_archive_runner(fn _node, _task_id, _opts ->
        %{entries: [%{agent_id: "T1_A1", objective: "Build the feature"}], total: 1}
      end)

      conn = get(conn, "/tasks/#{task.id}/export?node=local")

      assert response(conn, 200)
      assert_received {:task_read, read_node}
      assert read_node == node()
    end
  end

  # ── helpers ────────────────────────────────────────────────────────

  # Injects a runner seam and restores the previous value on exit, so no
  # `:evo_dash` app-env state leaks into another suite.
  defp put_seam(key, fun) do
    previous = Application.get_env(:evo_dash, key)
    Application.put_env(:evo_dash, key, fun)

    on_exit(fn ->
      case previous do
        nil -> Application.delete_env(:evo_dash, key)
        value -> Application.put_env(:evo_dash, key, value)
      end
    end)

    :ok
  end

  defp stub_task_runner(fun), do: put_seam(@task_runner, fun)
  defp stub_archive_runner(fun), do: put_seam(@archive_runner, fun)

  defp task_fixture(overrides \\ []) do
    defaults = [
      id: "export_task_#{System.unique_integer([:positive])}",
      type: :genesis,
      status: :completed,
      opts: [path: "/tmp/test"],
      started_at: ~U[2026-01-01 00:00:00Z],
      finished_at: ~U[2026-01-01 00:10:00Z],
      agent_count: 3
    ]

    struct(TaskInfo, Keyword.merge(defaults, overrides))
  end

  # A completed WORKSPACE run (`docs/workspace-model.md` §1, §3), in the shape
  # a real task row DECODES to:
  #
  #   * `opts[:workspace]` is the STRING-keyed `EvoGit.Core.Workspace.to_map/1`
  #     value (`:workspace` is one of the atomized opt keys), whose members are
  #     ordered — primary first — and whose ids are deliberately NOT alphabetical
  #     so an accidental sort is caught;
  #   * the result's `repos` / `vct` keys stay STRING-keyed (they are not in the
  #     result-field whitelist), exactly like the decoded store row.
  #
  # Returns `{task, expected}` where `expected` is the fixture's own ground
  # truth, so the assertions never restate a value they also built.
  defp workspace_task_fixture do
    unique = System.unique_integer([:positive])

    slug = "export-ws-#{unique}"
    point = "vct:///workspaces/#{slug}"
    context_commit = "context#{unique}"

    primary_commit = "zeta-commit-#{unique}"
    primary_branch = "evogit-agent-export-#{unique}"
    primary_base = "zeta-base-#{unique}"
    unchanged_base = "alpha-base-#{unique}"

    workspace = %{
      "point" => point,
      "slug" => slug,
      "name" => "Export Workspace #{unique}",
      "description" => "Two repositories and one missing member",
      "path" => nil,
      "members" => [
        %{
          "id" => "zeta-core",
          "role" => "primary",
          "name" => "Zeta Core",
          "path" => "/repos/zeta-core",
          "point" => "vct:///projects/zeta-core"
        },
        %{
          "id" => "alpha-docs",
          "role" => "member",
          "name" => "Alpha Docs",
          "path" => "/repos/alpha-docs",
          "point" => "vct:///projects/alpha-docs"
        },
        # A member whose repository ref no longer resolves: kept in the roster
        # with a nil path, contributing NO repo facts.
        %{
          "id" => "mid-lib",
          "role" => "member",
          "name" => "Mid Lib",
          "path" => nil,
          "point" => nil
        }
      ]
    }

    task =
      task_fixture(
        type: :evolve,
        # A workspace run has NO `:path` opt — the workspace itself owns no OS
        # path, only its members do.
        opts: [
          workspace: workspace,
          workspace_point: point,
          vct_point: point
        ],
        result:
          {:ok,
           %{
             # The result's `repos` / `vct` keys stay STRING-keyed (they are not
             # in the decoded result-data whitelist); the top-level facts are
             # atoms, exactly like a decoded row.
             "repos" => %{
               # The changed member: its own branch at its own commit.
               "zeta-core" => %{
                 "commit_sha" => primary_commit,
                 "branch_name" => primary_branch,
                 "base_sha" => primary_base
               },
               # The unchanged member: a nil branch and the base sha as its head.
               "alpha-docs" => %{
                 "commit_sha" => unchanged_base,
                 "branch_name" => nil,
                 "base_sha" => unchanged_base
               }
             },
             "vct" => %{"point" => point, "commit_sha" => context_commit},
             commit_sha: primary_commit,
             branch_name: primary_branch
           }}
      )

    expected = %{
      name: workspace["name"],
      point: point,
      context_commit: context_commit,
      member_ids: ["zeta-core", "alpha-docs", "mid-lib"],
      primary_point: "vct:///projects/zeta-core",
      primary_commit: primary_commit,
      primary_branch: primary_branch,
      primary_base: primary_base,
      unchanged_base: unchanged_base
    }

    {task, expected}
  end

  # The controller's temp-file name is `archive-<task_id>-<unique>.json`; a
  # task id is unique per test, so this glob is test-private.
  defp tmp_archive_files(task_id) do
    Path.wildcard(Path.join(System.tmp_dir!(), "archive-#{task_id}-*.json"))
  end
end
