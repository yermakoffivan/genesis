defmodule EvoGit.TaskRegistry.RuntimeOptsTest do
  @moduledoc """
  Tests for `EvoGit.TaskRegistry.RuntimeOpts` — the pure runtime-opts builder
  used by `TaskExecutor` when executing genesis, evolve, or skill-extraction
  tasks.

  These functions are pure builders (the only side effect is
  `Application.ensure_all_started(:evo_git)` inside `build_common_runtime_opts/3`,
  which is safe in test env), so no DB/Store setup is needed.
  """

  use ExUnit.Case, async: true

  alias EvoGit.TaskRegistry.RuntimeOpts

  describe "build_common_runtime_opts/3" do
    test "returns {nil, runtime_opts} with minimal opts for an evolve task" do
      {first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-1", :evolve)

      assert first == nil
      assert Keyword.get(runtime_opts, :repo_path) == "/tmp/repo"
      assert Keyword.get(runtime_opts, :mode) == :simple
      assert Keyword.get(runtime_opts, :task_id) == "task-1"

      # Optional keys are absent.
      refute Keyword.has_key?(runtime_opts, :node_path)
      refute Keyword.has_key?(runtime_opts, :starting_commit)
      refute Keyword.has_key?(runtime_opts, :foreign_repos)
      refute Keyword.has_key?(runtime_opts, :archive)
      refute Keyword.has_key?(runtime_opts, :model_id)
      refute Keyword.has_key?(runtime_opts, :build_system)
      refute Keyword.has_key?(runtime_opts, :agent)
      refute Keyword.has_key?(runtime_opts, :model_id_locked)
    end

    test "returns {nil, runtime_opts} with minimal opts for a genesis task" do
      # Genesis tasks require an explicit mode ("new" or "existing"); the
      # default "simple" is invalid for genesis.
      {first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "new"],
          "task-2",
          :genesis
        )

      assert first == nil
      assert Keyword.get(runtime_opts, :repo_path) == "/tmp/repo"
      assert Keyword.get(runtime_opts, :mode) == :new
      assert Keyword.get(runtime_opts, :task_id) == "task-2"
    end

    test "includes all optional keys when present" do
      opts = [
        path: "/tmp/repo",
        mode: "new",
        node_path: "/tmp/repo/lib",
        starting_commit: "abc123",
        archive: [:some_archive],
        model_id: "gpt-4o",
        build_system: :mix
      ]

      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(opts, "task-3", :genesis)

      assert Keyword.get(runtime_opts, :node_path) == "/tmp/repo/lib"
      assert Keyword.get(runtime_opts, :starting_commit) == "abc123"
      assert Keyword.get(runtime_opts, :archive) == [:some_archive]
      assert Keyword.get(runtime_opts, :model_id) == "gpt-4o"
      assert Keyword.get(runtime_opts, :build_system) == :mix
    end

    test "ignores the retired :foreign_repos task opt" do
      # `docs/workspace-model.md` §4: the task opt is gone from admission, so a
      # caller (or an older stored row) still carrying it builds the SAME
      # runtime opts as one without the key.
      {_plain, plain_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-5", :evolve)

      {_stale, stale_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", foreign_repos: [id1: "/tmp/stale"]],
          "task-5",
          :evolve
        )

      refute Keyword.has_key?(stale_opts, :foreign_repos)
      assert stale_opts == plain_opts
    end

    test "includes :model_id when it is a non-empty string" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", model_id: "claude-sonnet"],
          "task-4",
          :evolve
        )

      assert Keyword.get(runtime_opts, :model_id) == "claude-sonnet"
    end

    test "omits :model_id when it is an empty string" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", model_id: ""],
          "task-5",
          :evolve
        )

      refute Keyword.has_key?(runtime_opts, :model_id)
    end

    test "omits :model_id when it is nil" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", model_id: nil],
          "task-6",
          :evolve
        )

      refute Keyword.has_key?(runtime_opts, :model_id)
    end

    test "threads :agent when it is a non-empty string" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", agent: "code_reviewer"],
          "task-6a",
          :evolve
        )

      assert Keyword.get(runtime_opts, :agent) == "code_reviewer"
    end

    test "omits :agent when it is an empty string" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", agent: ""],
          "task-6b",
          :evolve
        )

      refute Keyword.has_key?(runtime_opts, :agent)
    end

    test "omits :agent when it is absent" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-6c", :evolve)

      refute Keyword.has_key?(runtime_opts, :agent)
    end

    test "threads :model_id_locked as true when it is truthy" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", model_id_locked: true],
          "task-6d",
          :evolve
        )

      assert Keyword.get(runtime_opts, :model_id_locked) == true
    end

    test "omits :model_id_locked when it is absent" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-6e", :evolve)

      refute Keyword.has_key?(runtime_opts, :model_id_locked)
    end

    test "omits :model_id_locked when it is false" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", model_id_locked: false],
          "task-6f",
          :evolve
        )

      refute Keyword.has_key?(runtime_opts, :model_id_locked)
    end

    test "forwards :attachments on an evolve valid path" do
      attachments = [
        %{
          "type" => "image",
          "name" => "a.png",
          "media_type" => "image/png",
          "data" => Base.encode64("abc")
        }
      ]

      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", attachments: attachments],
          "task-att-1",
          :evolve
        )

      assert Keyword.get(runtime_opts, :attachments) == attachments
    end

    test "forwards :attachments on a genesis valid path" do
      attachments = [
        %{
          "type" => "audio",
          "name" => "a.mp3",
          "media_type" => "audio/mpeg",
          "data" => Base.encode64("abc")
        }
      ]

      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "new", attachments: attachments],
          "task-att-2",
          :genesis
        )

      assert Keyword.get(runtime_opts, :attachments) == attachments
    end

    test "omits :attachments when nil or []" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-att-3", :evolve)

      refute Keyword.has_key?(runtime_opts, :attachments)

      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", attachments: []],
          "task-att-4",
          :evolve
        )

      refute Keyword.has_key?(runtime_opts, :attachments)
    end

    test "raises a descriptive ArgumentError for a malformed :attachments payload" do
      assert_raise ArgumentError, ~r/attachments/, fn ->
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", attachments: [%{"type" => "video"}]],
          "task-att-5",
          :evolve
        )
      end
    end

    test "threads :quality_level \"fast\" through to runtime_opts" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", quality_level: "fast"],
          "task-q-1",
          :evolve
        )

      assert Keyword.get(runtime_opts, :quality_level) == "fast"
    end

    test "threads :quality_level \"high_quality\" through to runtime_opts" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "new", quality_level: "high_quality"],
          "task-q-2",
          :genesis
        )

      assert Keyword.get(runtime_opts, :quality_level) == "high_quality"
    end

    test "omits :quality_level for the default (absent, \"balanced\", nil, unknown)" do
      for opts <- [
            [path: "/tmp/repo"],
            [path: "/tmp/repo", quality_level: "balanced"],
            [path: "/tmp/repo", quality_level: nil],
            [path: "/tmp/repo", quality_level: ""],
            [path: "/tmp/repo", quality_level: "turbo"]
          ] do
        {_first, runtime_opts} =
          RuntimeOpts.build_common_runtime_opts(opts, "task-q-3", :evolve)

        refute Keyword.has_key?(runtime_opts, :quality_level)
      end
    end

    test "genesis mode \"new\" maps to :new" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "new"],
          "task-7",
          :genesis
        )

      assert Keyword.get(runtime_opts, :mode) == :new
    end

    test "genesis mode \"existing\" maps to :existing" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "existing"],
          "task-8",
          :genesis
        )

      assert Keyword.get(runtime_opts, :mode) == :existing
    end

    test "evolve mode \"simple\" maps to :simple" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "simple"],
          "task-9",
          :evolve
        )

      assert Keyword.get(runtime_opts, :mode) == :simple
    end

    test "evolve mode \"custom\" maps to :custom and threads :agent" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "custom", agent: "some_id"],
          "task-12",
          :evolve
        )

      assert Keyword.get(runtime_opts, :mode) == :custom
      assert Keyword.get(runtime_opts, :agent) == "some_id"
    end

    test "first tuple element is always nil" do
      {first, _runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-10", :evolve)

      assert first == nil
    end

    test "crashes when :path is missing" do
      assert_raise KeyError, fn ->
        RuntimeOpts.build_common_runtime_opts([], "task-11", :evolve)
      end
    end
  end

  describe "persistent_state/1" do
    test "nil means the default true" do
      assert RuntimeOpts.persistent_state(nil) == true
    end

    test "passes booleans through" do
      assert RuntimeOpts.persistent_state(true) == true
      assert RuntimeOpts.persistent_state(false) == false
    end

    test "raises a descriptive ArgumentError for non-boolean values" do
      for value <- ["true", :yes, 1, [], %{}] do
        assert_raise ArgumentError, ~r/invalid persistent_state/, fn ->
          RuntimeOpts.persistent_state(value)
        end
      end
    end
  end

  describe "admit_persistent_state/1" do
    test "an absent opt returns the opts unchanged (no key added)" do
      opts = [path: "/tmp/repo"]

      assert {:ok, result} = RuntimeOpts.admit_persistent_state(opts)
      assert result == opts
      refute Keyword.has_key?(result, :persistent_state)
    end

    test "a present nil opt returns the opts unchanged with the key still present" do
      opts = [path: "/tmp/repo", persistent_state: nil]

      assert {:ok, result} = RuntimeOpts.admit_persistent_state(opts)
      assert result == opts
      assert Keyword.has_key?(result, :persistent_state)
      assert Keyword.fetch!(result, :persistent_state) == nil
    end

    test "booleans are kept as booleans" do
      assert {:ok, result} = RuntimeOpts.admit_persistent_state(persistent_state: true)
      assert Keyword.fetch!(result, :persistent_state) == true

      assert {:ok, result} = RuntimeOpts.admit_persistent_state(persistent_state: false)
      assert Keyword.fetch!(result, :persistent_state) == false
    end

    test "non-boolean values answer an error tuple without raising" do
      for value <- ["true", :yes, 1, [], %{}] do
        assert RuntimeOpts.admit_persistent_state(persistent_state: value) ==
                 {:error, :invalid_persistent_state}
      end
    end

    test "a WORKSPACE run forces persistent_state false — it can never claim restorability" do
      # A workspace run (a task on a workspace point) owns one worktree PER
      # member and no single restorable run, so there is nothing to restore;
      # admission records that honestly whatever the caller asked for.
      workspace = workspace_map("vct:///workspaces/foo")

      for opts <- [
            [path: "/physical/ws", vct_point: "vct:///workspaces/foo", workspace: workspace],
            [
              path: "/physical/ws",
              vct_point: "vct:///workspaces/foo",
              workspace: workspace,
              workspace_point: "vct:///workspaces/foo",
              persistent_state: true
            ],
            # The defensive STRING spelling of the location keys (`:workspace` /
            # `:workspace_point` are atomized in `EvoGit.Store.Codec`; both
            # shapes are accepted).
            [
              {:path, "/physical/ws"},
              {"vct_point", "vct:///workspaces/foo"},
              {"workspace", workspace},
              {"workspace_point", "vct:///workspaces/foo"}
            ]
          ] do
        assert {:ok, result} = RuntimeOpts.admit_persistent_state(opts)
        assert Keyword.fetch!(result, :persistent_state) == false

        # A workspace run's forced false beats an invalid value too: the honest
        # answer is "not restorable", never a validation error.
        assert {:ok, result} =
                 RuntimeOpts.admit_persistent_state(opts ++ [persistent_state: "yes"])

        assert Keyword.fetch!(result, :persistent_state) == false
      end
    end

    test "a bare :workspace_point (no workspace facts) does NOT force false" do
      # Only the workspace MAP marks a run; a stray point opt alone must not
      # silently turn an ordinary repo task non-persistent.
      assert {:ok, result} =
               RuntimeOpts.admit_persistent_state(
                 path: "/tmp/repo",
                 workspace_point: "vct:///workspaces/foo",
                 persistent_state: true
               )

      assert Keyword.fetch!(result, :persistent_state) == true
    end
  end

  describe "build_common_runtime_opts/3 — :session_mode" do
    test "carries an interactive session mode from the atom spelling" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", session_mode: "interactive"],
          "task-sm-1",
          :evolve
        )

      assert runtime_opts[:session_mode] == "interactive"
    end

    test "carries an interactive session mode from the decoded STRING spelling" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [{"session_mode", "interactive"}, path: "/tmp/repo"],
          "task-sm-2",
          :evolve
        )

      assert runtime_opts[:session_mode] == "interactive"
    end

    test "omits :session_mode when absent (the one-shot default)" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-sm-3", :evolve)

      refute Keyword.has_key?(runtime_opts, :session_mode)
    end

    test "omits an explicit \"oneshot\" because it is the default" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", session_mode: "oneshot"],
          "task-sm-4",
          :evolve
        )

      refute Keyword.has_key?(runtime_opts, :session_mode)
    end

    test "a workspace run reads the decoded STRING spelling too" do
      # The minimal STRING-keyed shape `EvoGit.Core.Workspace.to_map/1` produces.
      workspace = %{
        "point" => "vct:///workspaces/foo",
        "slug" => "foo",
        "name" => "Foo",
        "path" => "/tmp/ws-view",
        "members" => [
          %{
            "id" => "one",
            "role" => "primary",
            "name" => "one",
            "path" => "/tmp/ws-view/one",
            "point" => "vct:///projects/one"
          }
        ]
      }

      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [
            {:path, "/tmp/ws-view"},
            {"session_mode", "interactive"},
            {"workspace", workspace}
          ],
          "task-sm-5",
          :evolve
        )

      assert runtime_opts[:session_mode] == "interactive"
      assert is_map(runtime_opts[:workspace])
      assert runtime_opts[:persistent_state] == false
    end
  end

  describe "build_common_runtime_opts/3 — :persistent_state" do
    test "an absent opt yields :persistent_state true (present, never omitted)" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-ps-1", :evolve)

      assert Keyword.fetch!(runtime_opts, :persistent_state) == true
    end

    test "an explicit false opt is threaded as false" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", persistent_state: false],
          "task-ps-2",
          :evolve
        )

      assert Keyword.fetch!(runtime_opts, :persistent_state) == false
    end

    test "an explicit true opt is threaded as true" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", persistent_state: true],
          "task-ps-3",
          :evolve
        )

      assert Keyword.fetch!(runtime_opts, :persistent_state) == true
    end

    test "an explicit nil opt falls back to the default true" do
      {_first, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", persistent_state: nil],
          "task-ps-4",
          :evolve
        )

      assert Keyword.fetch!(runtime_opts, :persistent_state) == true
    end

    test "raises a descriptive ArgumentError for an invalid evolve value" do
      assert_raise ArgumentError, ~r/invalid persistent_state/, fn ->
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", persistent_state: "true"],
          "task-ps-5",
          :evolve
        )
      end
    end

    test "raises a descriptive ArgumentError for an invalid genesis value" do
      assert_raise ArgumentError, ~r/invalid persistent_state/, fn ->
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", mode: "new", persistent_state: :yes],
          "task-ps-6",
          :genesis
        )
      end
    end
  end

  describe "build_common_runtime_opts/3 — pause-resume facts" do
    test "forwards all five resume facts when the caller supplies them" do
      facts = [
        pause_commit: "pause_sha",
        resume_agent_id: 4,
        resume_current_commit: "cur_sha",
        resume_branch: "evogit-agent_resume",
        resume_anchor_ref: "refs/genesis/agent-state/task-resume/4"
      ]

      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"] ++ facts, "task-r1", :evolve)

      for {key, value} <- facts do
        assert Keyword.has_key?(runtime_opts, key), "expected #{inspect(key)} to be present"
        assert Keyword.get(runtime_opts, key) == value
      end
    end

    test "forwards a NIL fact as present (resolved-to-nothing is not 'never resolved')" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", pause_commit: nil, resume_agent_id: 2],
          "task-r2",
          :evolve
        )

      assert Keyword.has_key?(runtime_opts, :pause_commit)
      assert Keyword.get(runtime_opts, :pause_commit) == nil
      assert Keyword.get(runtime_opts, :resume_agent_id) == 2
      # Absent facts stay absent, so a partial resume payload forwards only itself.
      refute Keyword.has_key?(runtime_opts, :resume_branch)
    end

    test "a NON-resume run carries NONE of the resume facts" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-r3", :evolve)

      assert RuntimeOpts.resume_fact_keys() == [
               :pause_commit,
               :resume_agent_id,
               :resume_current_commit,
               :resume_branch,
               :resume_anchor_ref
             ]

      for key <- RuntimeOpts.resume_fact_keys() do
        refute Keyword.has_key?(runtime_opts, key),
               "expected #{inspect(key)} to be ABSENT for a normal run"
      end
    end
  end

  describe "build_common_runtime_opts/3 — VCT location keys" do
    test "threads the workspace facts from an admitted run (both spellings)" do
      atom_keyed = [
        path: "/physical/ws",
        vct_point: "vct:///workspaces/foo",
        workspace: workspace_map("vct:///workspaces/foo"),
        workspace_point: "vct:///workspaces/foo"
      ]

      # `:vct_point` / `:workspace` / `:workspace_point` are atomized in
      # `EvoGit.Store.Codec`; the decoded row really arrives atom-keyed, and the
      # STRING shape is accepted defensively.
      decoded = [
        {:path, "/physical/ws"},
        {"vct_point", "vct:///workspaces/bar"},
        {"workspace", workspace_map("vct:///workspaces/bar")},
        {"workspace_point", "vct:///workspaces/bar"}
      ]

      for {opts, point} <- [
            {atom_keyed, "vct:///workspaces/foo"},
            {decoded, "vct:///workspaces/bar"}
          ] do
        {nil, runtime_opts} = RuntimeOpts.build_common_runtime_opts(opts, "task-vct-1", :evolve)

        assert runtime_opts[:repo_path] == "/physical/ws"
        assert runtime_opts[:vct_point] == point
        assert runtime_opts[:workspace_point] == point
        assert runtime_opts[:workspace] == workspace_map(point)
        # A workspace run is never restorable, so the builder forces the opt.
        assert Keyword.fetch!(runtime_opts, :persistent_state) == false
      end
    end

    test "a workspace map alone (no explicit point opt) still yields its own point" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/physical/ws", workspace: workspace_map("vct:///workspaces/solo")],
          "task-vct-1a",
          :evolve
        )

      assert runtime_opts[:workspace_point] == "vct:///workspaces/solo"
      assert runtime_opts[:workspace]["point"] == "vct:///workspaces/solo"
      assert Keyword.fetch!(runtime_opts, :persistent_state) == false
    end

    test "a project link carries :vct_point and NO workspace keys" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", vct_point: "vct:///projects/foo"],
          "task-vct-2",
          :evolve
        )

      assert runtime_opts[:vct_point] == "vct:///projects/foo"
      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
      assert Keyword.fetch!(runtime_opts, :persistent_state) == true
    end

    test "a plain run carries neither key" do
      {nil, runtime_opts} =
        RuntimeOpts.build_common_runtime_opts([path: "/tmp/repo"], "task-vct-3", :evolve)

      refute Keyword.has_key?(runtime_opts, :vct_point)
      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
    end

    test "a workspace run DROPS :starting_commit while a repo run still threads it" do
      # Each member bases on its own seeded/HEAD commit, so a single path-less
      # caller-supplied SHA is meaningless for a workspace run.
      {nil, workspace_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [
            path: "/physical/ws",
            starting_commit: "abc123",
            vct_point: "vct:///workspaces/foo",
            workspace: workspace_map("vct:///workspaces/foo"),
            workspace_point: "vct:///workspaces/foo"
          ],
          "task-sc-ws",
          :evolve
        )

      refute Keyword.has_key?(workspace_opts, :starting_commit)

      {nil, repo_opts} =
        RuntimeOpts.build_common_runtime_opts(
          [path: "/tmp/repo", starting_commit: "abc123"],
          "task-sc-repo",
          :evolve
        )

      assert repo_opts[:starting_commit] == "abc123"
    end
  end

  describe "session_mode_opt/1" do
    test "prefers the STRING spelling when both are present" do
      assert RuntimeOpts.session_mode_opt([
               {"session_mode", "interactive"},
               {:session_mode, "oneshot"}
             ]) == "interactive"

      assert RuntimeOpts.session_mode_opt([
               {:session_mode, "oneshot"},
               {"session_mode", "interactive"}
             ]) == "interactive"
    end

    test "falls back to the atom spelling when it is the only one" do
      assert RuntimeOpts.session_mode_opt(session_mode: "interactive") == "interactive"
    end

    test "answers nil when the key is absent" do
      assert RuntimeOpts.session_mode_opt([]) == nil
    end

    test "answers nil for an explicit nil value" do
      assert RuntimeOpts.session_mode_opt(session_mode: nil) == nil
    end

    test "is total on non-lists" do
      assert RuntimeOpts.session_mode_opt(%{session_mode: "interactive"}) == nil
      assert RuntimeOpts.session_mode_opt(nil) == nil
      assert RuntimeOpts.session_mode_opt("interactive") == nil
    end
  end

  describe "evolution_mode_atom/1" do
    test "converts \"simple\" to :simple" do
      assert RuntimeOpts.evolution_mode_atom("simple") == :simple
    end

    test "converts \"custom\" to :custom" do
      assert RuntimeOpts.evolution_mode_atom("custom") == :custom
    end

    test "raises ArgumentError for invalid string values" do
      assert_raise ArgumentError, fn -> RuntimeOpts.evolution_mode_atom("fast") end
    end

    test "raises ArgumentError for non-string values" do
      assert_raise ArgumentError, fn -> RuntimeOpts.evolution_mode_atom(:simple) end
      assert_raise ArgumentError, fn -> RuntimeOpts.evolution_mode_atom(123) end
      assert_raise ArgumentError, fn -> RuntimeOpts.evolution_mode_atom(nil) end
    end
  end

  describe "genesis_mode_atom/1" do
    test "converts \"new\" to :new" do
      assert RuntimeOpts.genesis_mode_atom("new") == :new
    end

    test "converts \"existing\" to :existing" do
      assert RuntimeOpts.genesis_mode_atom("existing") == :existing
    end

    test "raises the evolve-only error for \"custom\"" do
      assert_raise ArgumentError, ~r/custom mode is evolve-only/, fn ->
        RuntimeOpts.genesis_mode_atom("custom")
      end
    end

    test "raises ArgumentError for invalid string values" do
      assert_raise ArgumentError, fn -> RuntimeOpts.genesis_mode_atom("fast") end
    end

    test "raises ArgumentError for non-string values" do
      assert_raise ArgumentError, fn -> RuntimeOpts.genesis_mode_atom(:new) end
      assert_raise ArgumentError, fn -> RuntimeOpts.genesis_mode_atom(123) end
      assert_raise ArgumentError, fn -> RuntimeOpts.genesis_mode_atom(nil) end
    end
  end

  describe "mode_atom/2" do
    test "dispatches genesis + \"new\" to :new" do
      assert RuntimeOpts.mode_atom(:genesis, "new") == :new
    end

    test "dispatches genesis + \"existing\" to :existing" do
      assert RuntimeOpts.mode_atom(:genesis, "existing") == :existing
    end

    test "dispatches evolve + \"simple\" to :simple" do
      assert RuntimeOpts.mode_atom(:evolve, "simple") == :simple
    end

    test "dispatches evolve + \"custom\" to :custom" do
      assert RuntimeOpts.mode_atom(:evolve, "custom") == :custom
    end

    test "raises the evolve-only error for genesis + \"custom\"" do
      assert_raise ArgumentError, ~r/custom mode is evolve-only/, fn ->
        RuntimeOpts.mode_atom(:genesis, "custom")
      end
    end

    test "propagates ArgumentError for invalid genesis modes" do
      assert_raise ArgumentError, fn -> RuntimeOpts.mode_atom(:genesis, "fast") end
    end

    test "propagates ArgumentError for invalid evolve modes" do
      assert_raise ArgumentError, fn -> RuntimeOpts.mode_atom(:evolve, "fast") end
    end
  end

  # The canonical STRING-keyed workspace map admission puts on the task opts.
  defp workspace_map(point) do
    EvoGit.Core.Workspace.to_map(%EvoGit.Core.Workspace{
      point: point,
      slug: point |> String.split("/", trim: true) |> List.last(),
      name: "WS",
      path: "/physical/ws",
      members: [
        %EvoGit.Core.Workspace.Member{
          id: "alpha",
          role: "primary",
          name: "alpha",
          path: "/repos/alpha",
          point: "vct:///projects/alpha"
        }
      ]
    })
  end
end
