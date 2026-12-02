defmodule EvoGit.Agent.SubagentProcessingTest do
  @moduledoc """
  `async: true` — every `build_subagent_specs/2` describe inserts and deletes
  its own parent `AgentState` row in the app-owned BEAM-global
  `:evogit_agent_summary` ETS table, under a per-test unique agent id from this
  file's own id range (deleted on exit). Nothing is asserted about either table
  as a whole, so the writes are concurrent-safe; the remaining tests use
  per-test `:tmp_dir` git repos.
  """

  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Completion
  alias EvoGit.Agent.ContextMerge.Report
  alias EvoGit.Agent.Result
  alias EvoGit.Agent.SubagentProcessing
  alias EvoGit.AgentSpec
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Agent.Usage

  setup_all do
    template = git_template!()
    on_exit(fn -> File.rm_rf!(template) end)
    # The merge-wiring describes start from the SAME imported git graphs. They
    # are snapshotted ONCE here and COPIED per test — each test still owns an
    # independent repo (its own path, its own `.git`), it just no longer pays
    # `git add` + `git commit` for content every test reproduces identically.
    %{
      git_template: template,
      merge_fixtures: merge_fixtures!(template)
    }
  end

  describe "resolve_subagent_path/3" do
    setup do
      %{repo_path: "/home/user/primary-repo"}
    end

    test "an absolute path inside the parent's repo carries the PARENT's repo id",
         %{repo_path: repo_path} do
      assert {:ok, "primary", "/home/user/primary-repo", "./lib/app.ex"} =
               SubagentProcessing.resolve_subagent_path(
                 "/home/user/primary-repo/lib/app.ex",
                 repo_path,
                 "primary"
               )
    end

    test "an absolute path outside the repo returns an error tuple with a helpful message",
         %{repo_path: repo_path} do
      assert {:error, msg} =
               SubagentProcessing.resolve_subagent_path(
                 "/tmp/unknown/project",
                 repo_path,
                 "primary"
               )

      assert msg =~ "Absolute path"
      assert msg =~ "/tmp/unknown/project"
      assert msg =~ "not within"
    end

    test "a relative path stays in the parent's repo and carries the PARENT's repo id",
         %{repo_path: repo_path} do
      assert {:ok, "member-a", "/home/user/primary-repo", "./src/lib"} =
               SubagentProcessing.resolve_subagent_path("src/lib", repo_path, "member-a")
    end

    test "nil path raises because normalize_relpath does not accept nil",
         %{repo_path: repo_path} do
      assert_raise FunctionClauseError, fn ->
        SubagentProcessing.resolve_subagent_path(nil, repo_path, "primary")
      end
    end

    test "dot-slash relative path is normalized", %{repo_path: repo_path} do
      assert {:ok, "primary", "/home/user/primary-repo", "./src/lib"} =
               SubagentProcessing.resolve_subagent_path("./src/lib", repo_path, "primary")
    end

    test "an absolute path exactly at the repo root resolves to \"./\"",
         %{repo_path: repo_path} do
      assert {:ok, "primary", "/home/user/primary-repo", "./"} =
               SubagentProcessing.resolve_subagent_path(
                 "/home/user/primary-repo",
                 repo_path,
                 "primary"
               )
    end

    test "a UNC-rooted repo and a UNC absolute path resolve the relative path" do
      repo_path = "//wsl.localhost/Ubuntu-22.04/home/user/primary-repo"

      assert {:ok, "primary", "//wsl.localhost/Ubuntu-22.04/home/user/primary-repo",
              "./src/main.py"} =
               SubagentProcessing.resolve_subagent_path(
                 "//wsl.localhost/Ubuntu-22.04/home/user/primary-repo/src/main.py",
                 repo_path,
                 "primary"
               )
    end

    test "a backslash-form UNC repo resolves its relative path and keeps the marker" do
      repo_path = "\\\\wsl.localhost\\Ubuntu-22.04\\home\\user\\primary-repo"

      assert {:ok, "primary", ^repo_path, "./lib/app.ex"} =
               SubagentProcessing.resolve_subagent_path(
                 "\\\\wsl.localhost\\Ubuntu-22.04\\home\\user\\primary-repo\\lib\\app.ex",
                 repo_path,
                 "primary"
               )
    end
  end

  describe "format_subagent_result/1" do
    test "path_ignored error mentions ignored folder and gitignore hint" do
      result = SubagentProcessing.format_subagent_result({:error, :path_ignored})

      assert result =~ "Cannot spawn subagent in an ignored folder"
      assert result =~ "gitignore"
    end

    test "path_not_exist error mentions does not exist and tool hints" do
      result = SubagentProcessing.format_subagent_result({:error, :path_not_exist})

      assert result =~ "does not exist"
      assert result =~ "make_dir"
      assert result =~ "create_files"
    end

    test "generic error includes unexpected error and retry suggestion" do
      result = SubagentProcessing.format_subagent_result({:error, :some_other_reason})

      assert result =~ "unexpected error"
      assert result =~ "retry"
    end

    test "spatial_contract_violation error returns the custom message exactly" do
      msg = "some rich remediation message"

      result =
        SubagentProcessing.format_subagent_result({:error, {:spatial_contract_violation, msg}})

      assert result == "Error: some rich remediation message"
      refute result =~ "{:spatial"
      refute result =~ "spatial_contract_violation"
    end

    test "max_depth_exceeded error mentions recursion depth and a suggestion" do
      result = SubagentProcessing.format_subagent_result({:error, :max_depth_exceeded})

      assert result =~ "recursion depth"
      assert result =~ "current level"
    end

    test "recovery_failed error mentions execution limit and smaller sub-tasks hint" do
      result = SubagentProcessing.format_subagent_result({:error, :recovery_failed})

      assert result =~ "execution limit" or result =~ "ran out of turns"
      assert result =~ "smaller"
      refute result =~ "unexpected"
    end

    # NOTE: :worktree_creation_failed is never returned by the runtime — worktree
    # failures raise and become :agent_max_retries_exceeded. It is dead code with
    # no dedicated clause, so it falls through to the generic catch-all below.
    # A dedicated test was therefore removed.

    test "agent_max_retries_exceeded error mentions retry and report" do
      result = SubagentProcessing.format_subagent_result({:error, :agent_max_retries_exceeded})

      assert result =~ "retry"
      assert result =~ "report"
    end

    test "unknown_error mentions retry" do
      result = SubagentProcessing.format_subagent_result({:error, :unknown_error})

      assert result =~ "retry"
    end

    test "ok result with commit_sha includes result text and commit info" do
      agent_result = %Result{result: "Done successfully", commit_sha: "abc123def456"}

      result = SubagentProcessing.format_subagent_result({:ok, agent_result})

      assert result =~ "Done successfully"
      assert result =~ "abc123def456"
      assert result =~ "# Result"
      assert result =~ "# Final Commit"
    end

    test "ok result is properly trimmed" do
      agent_result = %Result{result: "Hello", commit_sha: "sha1"}

      result = SubagentProcessing.format_subagent_result({:ok, agent_result})

      refute String.ends_with?(result, "\n")
    end

    test "plain string returns the string as-is" do
      text = "Just a plain result string"

      assert SubagentProcessing.format_subagent_result(text) == text
    end

    test "non-standard value returns inspected representation" do
      result = SubagentProcessing.format_subagent_result(:atom)

      assert result == inspect(:atom)
    end
  end

  describe "build_subagent_specs/2 — model_id inheritance" do
    alias EvoGit.Agent.State
    alias EvoGit.AgentSpec
    alias EvoGit.AgentScheduler.AgentState
    alias EvoGit.Agents.Investigator
    alias EvoGit.Core.ContextNode
    alias EvoGit.Core.PhyloGraphNode

    # A dummy agent module that lists Investigator as a subagent module,
    # so subagent_module_for/2 can resolve the tool name.
    defmodule DummyAgentModule do
      def subagent_modules, do: [Investigator]
    end

    setup do
      # Ensure the ETS table exists (app may already create it)
      if :ets.whereis(:evogit_agent_summary) == :undefined do
        :ets.new(:evogit_agent_summary, [:set, :public, :named_table])
      end

      agent_id = 9_900_000 + :erlang.unique_integer([:positive])

      # Insert a parent AgentState with a specific model_id
      parent_state = %AgentState{
        context_node: %ContextNode{path: "./", repo: "/test/repo"},
        current_commit: "abc123",
        llm_model: "test-model",
        max_retries: 3,
        max_depth: 5,
        model_id: "claude-sonnet"
      }

      :ets.insert(:evogit_agent_summary, {agent_id, parent_state})

      # Set the repo_path in the process dictionary
      previous_repo_path = Process.get(:repo_path)
      Process.put(:repo_path, "/test/repo")

      on_exit(fn ->
        :ets.delete(:evogit_agent_summary, agent_id)
        # Restore previous repo_path
        if previous_repo_path do
          Process.put(:repo_path, previous_repo_path)
        else
          Process.delete(:repo_path)
        end
      end)

      %{agent_id: agent_id}
    end

    test "child spec inherits parent's model_id", %{agent_id: agent_id} do
      # The parent's model identity is OWNED by `%State{}` (P2); the registered
      # row is only registration/phylo metadata now.
      state = %State{
        agent_id: agent_id,
        agent_module: DummyAgentModule,
        depth: 0,
        node_path: "./",
        context: nil,
        model_id: "claude-sonnet"
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./src","objective":"investigate src"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      assert spec.model_id == "claude-sonnet"
    end

    test "child spec inherits default model_id when parent uses default", %{agent_id: agent_id} do
      # Override the parent state to use the default model_id
      parent_state = %AgentState{
        context_node: %ContextNode{path: "./", repo: "/test/repo"},
        current_commit: "abc123",
        llm_model: "test-model",
        max_retries: 3,
        max_depth: 5,
        model_id: "default"
      }

      :ets.insert(:evogit_agent_summary, {agent_id, parent_state})

      state = %State{
        agent_id: agent_id,
        agent_module: DummyAgentModule,
        depth: 0,
        node_path: "./",
        context: nil,
        model_id: "default"
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./lib","objective":"investigate lib"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      assert spec.model_id == "default"
    end

    test "child spec inherits the parent's repo_notes", %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: DummyAgentModule,
        depth: 0,
        node_path: "./",
        context: nil,
        repo_notes: "## Git Submodules\n\nThis repository has git submodules at:\n- `vendor/Sub`"
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./src","objective":"investigate src"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      assert spec.repo_notes == state.repo_notes
    end

    test "child spec repo_notes is nil when the parent has none", %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: DummyAgentModule,
        depth: 0,
        node_path: "./",
        context: nil
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./src","objective":"investigate src"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      assert spec.repo_notes == nil
    end
  end

  describe "build_subagent_specs/2 — persistent_state inheritance" do
    alias EvoGit.Agent.State
    alias EvoGit.AgentSpec
    alias EvoGit.AgentScheduler.AgentState
    alias EvoGit.Core.ContextNode

    # `DummyAgentModule` is defined ONCE, inside the model_id-inheritance
    # describe above it: a `defmodule` inside `describe` is still a module-level
    # definition, so its full name is file-wide and is REUSED here instead of
    # redefined (a second definition would be a redefinition warning).
    @dummy_agent_module EvoGit.Agent.SubagentProcessingTest.DummyAgentModule

    setup do
      # Ensure the ETS table exists (app may already create it)
      if :ets.whereis(:evogit_agent_summary) == :undefined do
        :ets.new(:evogit_agent_summary, [:set, :public, :named_table])
      end

      agent_id = 9_900_000 + :erlang.unique_integer([:positive])

      parent_state = %AgentState{
        context_node: %ContextNode{path: "./", repo: "/test/repo"},
        current_commit: "abc123",
        llm_model: "test-model",
        max_retries: 3,
        max_depth: 5,
        model_id: "claude-sonnet"
      }

      :ets.insert(:evogit_agent_summary, {agent_id, parent_state})

      previous_repo_path = Process.get(:repo_path)
      Process.put(:repo_path, "/test/repo")

      on_exit(fn ->
        :ets.delete(:evogit_agent_summary, agent_id)

        if previous_repo_path do
          Process.put(:repo_path, previous_repo_path)
        else
          Process.delete(:repo_path)
        end
      end)

      %{agent_id: agent_id}
    end

    test "child spec inherits persistent_state: true from the parent", %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: @dummy_agent_module,
        depth: 0,
        node_path: "./",
        context: nil,
        persistent_state: true
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./src","objective":"investigate src"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      assert Keyword.fetch!(spec.opts, :persistent_state) == true
    end

    test "child spec inherits persistent_state: false from the parent", %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: @dummy_agent_module,
        depth: 0,
        node_path: "./",
        context: nil,
        persistent_state: false
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./src","objective":"investigate src"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      # The key must be PRESENT and false — not merely absent/defaulted.
      assert Keyword.fetch!(spec.opts, :persistent_state) == false
    end

    test "child spec follows the struct DEFAULT (false) when the parent never set the flag",
         %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: @dummy_agent_module,
        depth: 0,
        node_path: "./",
        context: nil
      }

      call =
        ReqLLM.ToolCall.new(
          "call_1",
          "subagent_investigator",
          ~s({"path":"./src","objective":"investigate src"})
        )

      [spec] = SubagentProcessing.build_subagent_specs([{call, 0}], state)

      assert %AgentSpec{} = spec
      # Inheritance follows the state VALUE, not a hardcoded `true`.
      assert Keyword.fetch!(spec.opts, :persistent_state) == false
    end

    test "every child of a two-subagent batch inherits persistent_state: true",
         %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: @dummy_agent_module,
        depth: 0,
        node_path: "./",
        context: nil,
        persistent_state: true
      }

      calls = [
        {ReqLLM.ToolCall.new(
           "call_1",
           "subagent_investigator",
           ~s({"path":"./src","objective":"investigate src"})
         ), 0},
        {ReqLLM.ToolCall.new(
           "call_2",
           "subagent_investigator",
           ~s({"path":"./lib","objective":"investigate lib"})
         ), 1}
      ]

      specs = SubagentProcessing.build_subagent_specs(calls, state)

      assert length(specs) == 2
      assert Enum.all?(specs, &match?(%AgentSpec{}, &1))

      # The flag is threaded PER CHILD, not only for the first one.
      assert Enum.map(specs, &Keyword.fetch!(&1.opts, :persistent_state)) == [true, true]
    end
  end

  describe "build_subagent_specs/2 — spawn facts" do
    alias EvoGit.Agent.State
    alias EvoGit.AgentSpec
    alias EvoGit.AgentScheduler.AgentState
    alias EvoGit.Core.ContextNode
    # `DummyAgentModule` is defined once above (see the note there).
    @dummy_agent_module EvoGit.Agent.SubagentProcessingTest.DummyAgentModule
    setup do
      if :ets.whereis(:evogit_agent_summary) == :undefined do
        :ets.new(:evogit_agent_summary, [:set, :public, :named_table])
      end

      agent_id = 9_900_000 + :erlang.unique_integer([:positive])

      parent_state = %AgentState{
        context_node: %ContextNode{path: "./", repo: "/test/repo"},
        current_commit: "abc123",
        llm_model: "test-model",
        max_retries: 3,
        max_depth: 5,
        model_id: "claude-sonnet"
      }

      :ets.insert(:evogit_agent_summary, {agent_id, parent_state})
      previous_repo_path = Process.get(:repo_path)
      Process.put(:repo_path, "/test/repo")

      on_exit(fn ->
        :ets.delete(:evogit_agent_summary, agent_id)

        if previous_repo_path do
          Process.put(:repo_path, previous_repo_path)
        else
          Process.delete(:repo_path)
        end
      end)

      %{agent_id: agent_id}
    end

    test "each child spec carries the parent's CURRENT turn as spawn_turn",
         %{agent_id: agent_id} do
      state = %State{
        agent_id: agent_id,
        agent_module: @dummy_agent_module,
        depth: 0,
        node_path: "./",
        context: nil,
        turn: 3
      }

      calls = [
        {ReqLLM.ToolCall.new(
           "call_1",
           "subagent_investigator",
           ~s({"path":"./src","objective":"investigate src"})
         ), 0},
        {ReqLLM.ToolCall.new(
           "call_2",
           "subagent_investigator",
           ~s({"path":"./lib","objective":"investigate lib"})
         ), 1}
      ]

      specs = SubagentProcessing.build_subagent_specs(calls, state)

      # The PARENT's turn (the same one the pre-batch tool-batch marker carries)
      # is threaded onto EVERY child spec of the batch — never the child's own.
      assert Enum.map(specs, &Keyword.fetch!(&1.opts, :spawn_turn)) == [3, 3]
    end
  end

  describe "format_subagent_result/1 with repo_id" do
    test "ok result with repo_id formats the same as without repo_id" do
      agent_result = %Result{
        result: "Foreign investigation done",
        commit_sha: "abc123",
        repo_id: "original"
      }

      result = SubagentProcessing.format_subagent_result({:ok, agent_result})

      assert result =~ "Foreign investigation done"
      assert result =~ "abc123"
      assert result =~ "# Result"
      assert result =~ "# Final Commit"
    end
  end

  describe "accumulate_subagent_usages/1" do
    test "returns zero usage for empty list" do
      assert SubagentProcessing.accumulate_subagent_usages([]) == Usage.zero()
    end

    test "accumulates a single subagent's usage correctly" do
      usage = %Usage{
        input_tokens: 100,
        output_tokens: 50,
        total_tokens: 150,
        input_cost: 0.01,
        output_cost: 0.02,
        total_cost: 0.03,
        cached_tokens: 20,
        cache_creation_tokens: 5
      }

      result = %Result{result: "done", commit_sha: "abc123", usage: usage}

      accumulated = SubagentProcessing.accumulate_subagent_usages([{:ok, result}])

      assert accumulated.input_tokens == 100
      assert accumulated.output_tokens == 50
      assert accumulated.total_tokens == 150
      assert accumulated.input_cost == 0.01
      assert accumulated.output_cost == 0.02
      assert accumulated.total_cost == 0.03
      assert accumulated.cached_tokens == 20
      assert accumulated.cache_creation_tokens == 5
    end

    test "sums usages from multiple subagents" do
      usage1 = %Usage{
        input_tokens: 100,
        output_tokens: 50,
        total_tokens: 150,
        input_cost: 0.01,
        output_cost: 0.02,
        total_cost: 0.03,
        cached_tokens: 10,
        cache_creation_tokens: 2
      }

      usage2 = %Usage{
        input_tokens: 200,
        output_tokens: 100,
        total_tokens: 300,
        input_cost: 0.02,
        output_cost: 0.04,
        total_cost: 0.06,
        cached_tokens: 15,
        cache_creation_tokens: 3
      }

      result1 = %Result{result: "done1", commit_sha: "abc", usage: usage1}
      result2 = %Result{result: "done2", commit_sha: "def", usage: usage2}

      accumulated =
        SubagentProcessing.accumulate_subagent_usages([{:ok, result1}, {:ok, result2}])

      assert accumulated.input_tokens == 300
      assert accumulated.output_tokens == 150
      assert accumulated.total_tokens == 450
      assert accumulated.input_cost == 0.03
      assert accumulated.output_cost == 0.06
      assert accumulated.total_cost == 0.09
      assert accumulated.cached_tokens == 25
      assert accumulated.cache_creation_tokens == 5
    end

    test "skips {:error, _} results gracefully" do
      usage = %Usage{
        input_tokens: 100,
        output_tokens: 50,
        total_tokens: 150,
        input_cost: 0.01,
        output_cost: 0.02,
        total_cost: 0.03,
        cached_tokens: 0,
        cache_creation_tokens: 0
      }

      ok_result = %Result{result: "ok", commit_sha: "abc", usage: usage}
      error_result = {:error, :some_reason}

      accumulated =
        SubagentProcessing.accumulate_subagent_usages([{:ok, ok_result}, error_result])

      # Only the ok result's usage should be counted
      assert accumulated.input_tokens == 100
      assert accumulated.output_tokens == 50
      assert accumulated.total_tokens == 150
    end

    test "handles nil usage in Result gracefully" do
      result_with_nil_usage = %Result{result: "done", commit_sha: "abc123", usage: nil}

      accumulated =
        SubagentProcessing.accumulate_subagent_usages([{:ok, result_with_nil_usage}])

      # Should return zero usage, not crash
      assert accumulated == Usage.zero()
    end

    test "handles mixed nil and valid usages" do
      valid_usage = %Usage{
        input_tokens: 100,
        output_tokens: 50,
        total_tokens: 150,
        input_cost: 0.01,
        output_cost: 0.02,
        total_cost: 0.03,
        cached_tokens: 0,
        cache_creation_tokens: 0
      }

      ok_with_usage = %Result{result: "ok", commit_sha: "abc", usage: valid_usage}
      ok_with_nil = %Result{result: "nil", commit_sha: "def", usage: nil}
      error = {:error, :some_error}

      accumulated =
        SubagentProcessing.accumulate_subagent_usages([
          {:ok, ok_with_usage},
          {:ok, ok_with_nil},
          error
        ])

      # Only the valid usage should be counted
      assert accumulated.input_tokens == 100
      assert accumulated.output_tokens == 50
      assert accumulated.total_tokens == 150
    end

    test "preserves cached_tokens and cache_creation_tokens" do
      usage = %Usage{
        input_tokens: 500,
        output_tokens: 200,
        total_tokens: 700,
        input_cost: 0.05,
        output_cost: 0.04,
        total_cost: 0.09,
        cached_tokens: 300,
        cache_creation_tokens: 50
      }

      result = %Result{result: "done", commit_sha: "abc", usage: usage}

      accumulated = SubagentProcessing.accumulate_subagent_usages([{:ok, result}])

      assert accumulated.cached_tokens == 300
      assert accumulated.cache_creation_tokens == 50

      # Also verify the cache hit rate calculation still works
      # (cached_tokens / input_tokens * 100 = 300/500 * 100 = 60.0)
      assert_in_delta Usage.cache_hit_rate(accumulated), 60.0, 0.01
    end
  end

  describe "workspace parents (delegation by MEMBER, merged per member)" do
    alias EvoGit.Agent.State
    @workspace_point "vct:///workspaces/demo"
    @parent_branch "evogit-agent-T1-A1"

    test "children inherit ONLY the member worktrees their node path reaches", %{
      tmp_dir: tmp_dir,
      git_template: template
    } do
      # REAL member repositories: a member's phylo node is its own worktree HEAD,
      # so a plain directory (which would resolve the ENCLOSING repository) is not
      # a valid fixture.
      alpha = member_repo!(template, Path.join(tmp_dir, "alpha"), "alpha")
      beta = member_repo!(template, Path.join(tmp_dir, "beta"), "beta")
      view = outside_repo_dir!("view")
      File.mkdir_p!(view)
      Process.put(:repo_path, view)
      on_exit(fn -> Process.delete(:repo_path) end)
      state = workspace_state(view, %{"alpha" => alpha, "beta" => beta})

      # `"./"` reaches EVERY member: the child is born at the WORKSPACE directory
      # (the only directory holding one entry per member).
      all = spec_for(state, "./")
      assert %AgentSpec{} = all
      assert member_ids(all.opts[:workspace]) == ["alpha", "beta"]
      assert all.opts[:workspace] == state.workspace
      assert all.context_node.repo == view
      assert all.repo_id == "primary"
      # The read-only linked-project roster still rides along.
      assert Keyword.fetch!(all.opts, :vct_point) == @workspace_point

      # `"./<member-id>/src"` reaches exactly THAT member: the child is born in
      # that member's own worktree, and its workspace facts are narrowed to it.
      one = spec_for(state, "./alpha/src")
      assert member_ids(one.opts[:workspace]) == ["alpha"]
      assert [%{"id" => "alpha", "role" => "primary"}] = one.opts[:workspace]["members"]
      assert one.context_node.repo == alpha
      assert one.context_node.path == "./src"
      assert one.repo_id == "primary"
      # The narrowed workspace keeps the workspace identity, only its roster
      # shrinks.
      assert one.opts[:workspace]["point"] == @workspace_point

      second = spec_for(state, "./beta/lib")
      assert member_ids(second.opts[:workspace]) == ["beta"]
      assert second.context_node.repo == beta
      # A member without a worktree in this run is refused with a message, not
      # silently spawned somewhere else.
      missing = %{workspace_state(view, %{"alpha" => alpha}) | member_worktrees: %{}}
      assert {:error, {_call, 0, message}} = build_specs([{call("./alpha/src"), 0}], missing)
      assert message =~ "Workspace member 'alpha'"
      assert message =~ "has no worktree in this agent's run"
    end

    test "an ABSOLUTE request outside the workspace is refused with the member table", %{
      tmp_dir: tmp_dir,
      git_template: template
    } do
      alpha = member_repo!(template, Path.join(tmp_dir, "alpha"), "alpha")
      view = outside_repo_dir!("view")
      File.mkdir_p!(view)
      Process.put(:repo_path, view)
      on_exit(fn -> Process.delete(:repo_path) end)
      state = workspace_state(view, %{"alpha" => alpha})

      assert {:error, {_call, 0, message}} =
               build_specs([{call(Path.join(tmp_dir, "elsewhere/src")), 0}], state)

      assert message =~ "is not inside this workspace"
      assert message =~ "alpha (primary): #{alpha}"
      assert message =~ "Use a WORKSPACE-RELATIVE path instead"
    end

    test "the result path MERGES per member: changed member only, merged HEADs recorded, landed branch deleted",
         %{tmp_dir: tmp_dir, git_template: template} do
      fixture = workspace_member_fixture!(tmp_dir, template)
      view = outside_repo_dir!("view")
      member_worktrees = %{"alpha" => fixture.parent_alpha, "beta" => fixture.parent_beta}
      state = workspace_state(view, member_worktrees)
      install_workspace_process!(view)

      base_alpha = rev_parse!(fixture.parent_alpha)
      base_beta = rev_parse!(fixture.parent_beta)
      test_pid = self()

      # Child 0 committed its ONLY change in member ALPHA (member `beta` is
      # recorded as unchanged — the `nil` spelling `Agent.Completion` uses);
      # child 1 changed nothing at all.
      results = [
        {:ok,
         %Result{
           result: "child 0 done",
           commit_sha: nil,
           branch: "evogit-agent-T1-A2",
           member_commits: %{"alpha" => fixture.child_alpha, "beta" => nil}
         }},
        {:ok, %Result{result: "child 1 done", commit_sha: nil, member_commits: %{}}}
      ]

      spawn_fun = fn specs, :infinity ->
        send(test_pid, {:spawned, length(specs)})
        results
      end

      calls = [
        {call("./src", "collect src", "call_1"), 0},
        {call("./doc", "collect doc", "call_2"), 1}
      ]

      assert {indexed_results, note, %Usage{}} =
               SubagentProcessing.process_subagent_calls(
                 calls,
                 state,
                 sync_commit_fn: fn _state -> send(test_pid, :sync_called) end,
                 spawn_sub_agents_fun: spawn_fun
               )

      assert_received {:spawned, 2}
      assert length(indexed_results) == 2

      # The child's work was merged into member ALPHA's PARENT worktree (a
      # fast-forward here, so the merged HEAD IS the child's commit) ...
      head_alpha = rev_parse!(fixture.parent_alpha)
      assert head_alpha == fixture.child_alpha
      refute head_alpha == base_alpha
      assert File.read!(Path.join(fixture.parent_alpha, "feature.txt")) == "from child\n"

      # ... and its merged HEAD is recorded for the run's report. Member BETA
      # was not changed by any child: no merge there, nothing recorded for it.
      assert Process.get(:workspace_member_commits) == %{"alpha" => head_alpha}
      assert rev_parse!(fixture.parent_beta) == base_beta
      refute File.exists?(Path.join(fixture.parent_beta, "feature.txt"))

      # ONLY the branch whose work LANDED was deleted — inside member ALPHA's
      # own repository. The shared parent branch (one per member) is untouched.
      refute Git.branch_exists?(fixture.alpha, "evogit-agent-T1-A2")
      assert Git.branch_exists?(fixture.alpha, @parent_branch)
      assert Git.branch_exists?(fixture.beta, @parent_branch)

      # The note names exactly the member the work landed in.
      assert note =~ "merged PER MEMBER"
      assert note =~ "Member 'alpha':"
      refute note =~ "Member 'beta':"

      # The checkpoint is synced ONCE, because something merged.
      assert_received :sync_called
      refute_received :sync_called
    end

    test "a batch whose children changed no member is a no-op: no merge, no checkpoint sync",
         %{tmp_dir: tmp_dir, git_template: template} do
      fixture = workspace_member_fixture!(tmp_dir, template)
      view = outside_repo_dir!("view")
      member_worktrees = %{"alpha" => fixture.parent_alpha, "beta" => fixture.parent_beta}
      state = workspace_state(view, member_worktrees)
      install_workspace_process!(view)

      base_alpha = rev_parse!(fixture.parent_alpha)
      base_beta = rev_parse!(fixture.parent_beta)
      test_pid = self()

      results = [
        {:ok,
         %Result{result: "child 0 done", commit_sha: nil, member_commits: %{"alpha" => nil}}},
        {:ok, %Result{result: "child 1 done", commit_sha: nil, member_commits: %{}}}
      ]

      assert {_indexed, nil, %Usage{}} =
               SubagentProcessing.process_subagent_calls(
                 [
                   {call("./src", "noop src", "call_1"), 0},
                   {call("./doc", "noop doc", "call_2"), 1}
                 ],
                 state,
                 sync_commit_fn: fn _state -> send(test_pid, :sync_called) end,
                 spawn_sub_agents_fun: fn _specs, :infinity -> results end
               )

      # Nothing merged anywhere: both member worktrees keep their HEADs, the
      # member-commit slot stays empty and the checkpoint is never synced.
      assert rev_parse!(fixture.parent_alpha) == base_alpha
      assert rev_parse!(fixture.parent_beta) == base_beta
      assert (Process.get(:workspace_member_commits) || %{}) == %{}
      refute_received :sync_called
    end

    test "the collected member commits reach the parent's completion report", %{
      tmp_dir: tmp_dir,
      git_template: template
    } do
      fixture = workspace_member_fixture!(tmp_dir, template)
      view = outside_repo_dir!("view")
      member_worktrees = %{"alpha" => fixture.parent_alpha, "beta" => fixture.parent_beta}
      state = workspace_state(view, member_worktrees)
      install_workspace_process!(view)

      # ONE child per member, each committing only inside its OWN member
      # repository — the shape a workspace parent's batch produces.
      results = [
        {:ok,
         %Result{
           result: "alpha child done",
           commit_sha: nil,
           branch: "evogit-agent-T1-A2",
           member_commits: %{"alpha" => fixture.child_alpha}
         }},
        {:ok,
         %Result{
           result: "beta child done",
           commit_sha: nil,
           branch: "evogit-agent-T1-A3",
           member_commits: %{"beta" => fixture.child_beta}
         }}
      ]

      assert {_indexed, note, %Usage{}} =
               SubagentProcessing.process_subagent_calls(
                 [
                   {call("./src", "alpha src", "call_1"), 0},
                   {call("./doc", "beta doc", "call_2"), 1}
                 ],
                 state,
                 sync_commit_fn: fn _state -> :ok end,
                 spawn_sub_agents_fun: fn _specs, :infinity -> results end
               )

      head_alpha = rev_parse!(fixture.parent_alpha)
      head_beta = rev_parse!(fixture.parent_beta)
      assert head_alpha == fixture.child_alpha
      assert head_beta == fixture.child_beta

      # EVERY member the batch landed work in is recorded on the parent ...
      assert Process.get(:workspace_member_commits) == %{
               "alpha" => head_alpha,
               "beta" => head_beta
             }

      assert note =~ "Member 'alpha':"
      assert note =~ "Member 'beta':"

      # ... and the completion step reads that slot into the report it returns —
      # the per-member facts the run's `repos` report is projected FROM.
      result = Completion.complete(state.agent_id, "workspace done", head_alpha)
      assert result.member_commits == %{"alpha" => head_alpha, "beta" => head_beta}

      # Each landed child branch was deleted inside its OWN member repository.
      refute Git.branch_exists?(fixture.alpha, "evogit-agent-T1-A2")
      refute Git.branch_exists?(fixture.beta, "evogit-agent-T1-A3")
    end

    # The process-dictionary fact a WORKSPACE run's agent process carries into
    # the collection path: its cwd is the WORKSPACE directory (never a repository).
    # The collection step records the merged member HEADs on this same process.
    defp install_workspace_process!(view) do
      Process.put(:repo_path, view)

      on_exit(fn ->
        for key <- [
              :repo_path,
              :workspace_dir,
              :workspace,
              :member_worktrees,
              :workspace_primary_worktree,
              :workspace_member_commits
            ] do
          Process.delete(key)
        end
      end)
    end

    # A REAL workspace-member fixture: two member repositories, each carrying the
    # PARENT's worktree on the run's shared branch plus a CHILD commit on its own
    # branch — the shape `WorktreeManager` provisions for a workspace run.
    defp workspace_member_fixture!(tmp_dir, template) do
      alpha = member_repo!(template, Path.join(tmp_dir, "alpha"), "alpha")
      beta = member_repo!(template, Path.join(tmp_dir, "beta"), "beta")

      %{
        alpha: alpha,
        beta: beta,
        parent_alpha: parent_member_worktree!(alpha, tmp_dir, "parent_alpha"),
        parent_beta: parent_member_worktree!(beta, tmp_dir, "parent_beta"),
        child_alpha: child_commit!(alpha, "evogit-agent-T1-A2", "feature.txt", "from child\n"),
        child_beta: child_commit!(beta, "evogit-agent-T1-A3", "lib/b.txt", "from beta child\n")
      }
    end

    defp parent_member_worktree!(member_repo, tmp_dir, name) do
      path = Path.join([tmp_dir, "worktrees", name])
      File.mkdir_p!(Path.dirname(path))

      {:ok, _output} =
        Git.add_worktree(member_repo, path, rev_parse!(member_repo), @parent_branch)

      path
    end

    # Commits the CHILD's work on its own branch INSIDE the member repository,
    # then returns that repository to its base branch: git refuses to delete a
    # branch checked out in a worktree, so the child's branch must be FREE before
    # the merge lands and the landed branch is deleted.
    defp child_commit!(member_repo, branch, file, content) do
      base = rev_parse!(member_repo)
      {:ok, default_branch} = Git.run(["symbolic-ref", "--short", "HEAD"], member_repo)
      {:ok, _output} = Git.run(["checkout", "-q", "-B", branch, base], member_repo)
      sha = commit_files(member_repo, [{file, content}], "child edit #{file}")
      {:ok, _output} = Git.run(["checkout", "-q", default_branch], member_repo)
      sha
    end

    # A WORKSPACE parent state: its own (already restricted) member facts, the
    # members' worktrees and its private workspace directory.
    defp workspace_state(view, member_worktrees) do
      %State{
        agent_id: 9_950_000 + :erlang.unique_integer([:positive]),
        agent_module: EvoGit.Agent.SubagentProcessingTest.DummyAgentModule,
        depth: 0,
        node_path: "./",
        context: ReqLLM.Context.new(),
        repo_id: "primary",
        vct_point: @workspace_point,
        workspace: workspace_facts(view, member_worktrees),
        workspace_dir: view,
        member_worktrees: member_worktrees
      }
    end

    defp workspace_facts(view, member_worktrees) do
      members =
        member_worktrees
        |> Map.keys()
        |> Enum.sort()
        |> Enum.with_index()
        |> Enum.map(fn {id, index} ->
          %{
            "id" => id,
            "role" => if(index == 0, do: "primary", else: "member"),
            "name" => id,
            "path" => Map.fetch!(member_worktrees, id),
            "point" => "vct:///projects/#{id}"
          }
        end)

      %{
        "point" => @workspace_point,
        "slug" => "demo",
        "name" => "demo",
        "description" => nil,
        "path" => view,
        "members" => members
      }
    end

    # A scratch directory OUTSIDE the project checkout: a plain directory INSIDE
    # it would make any `git` call walk up to the checkout's own repository.
    defp outside_repo_dir!(label) do
      dir =
        Path.join(
          System.tmp_dir!(),
          "evogit_ws_#{label}_#{System.pid()}_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      dir
    end

    # A REAL member repository (one commit) — the shape a workspace member has.
    defp member_repo!(template, dir, label) do
      repo = init_repo(template, dir)
      commit_files(repo, [{"README.md", "# #{label}\n"}], "initial")
      repo
    end

    defp member_ids(workspace) do
      workspace
      |> Map.get("members")
      |> Enum.map(&Map.get(&1, "id"))
    end

    defp call(path, objective \\ "inspect", id \\ "call_1") do
      ReqLLM.ToolCall.new(
        id,
        "subagent_investigator",
        ~s({"path":#{Jason.encode!(path)},"objective":#{Jason.encode!(objective)}})
      )
    end

    defp spec_for(state, path) do
      assert {:ok, [spec]} = build_specs([{call(path), 0}], state)
      spec
    end

    # `build_subagent_specs/2` answers ONE entry per call, in order: an
    # `%AgentSpec{}` or `{:error, {call, index, message}}` (the shape the collect
    # path turns into LLM feedback).
    defp build_specs(indexed_calls, state) do
      case SubagentProcessing.build_subagent_specs(indexed_calls, state) do
        [{:error, _} = error] -> error
        specs when is_list(specs) -> {:ok, specs}
      end
    end
  end

  describe "subagent result merging (ContextMerge wiring)" do
    test "clean multi-child merge: success note and merged branches deleted", %{
      tmp_dir: tmp_dir,
      merge_fixtures: fixtures
    } do
      %{dir: dir, children: children} =
        merge_repo!(fixtures, :clean, Path.join(tmp_dir, "clean_merge"))

      report = SubagentProcessing.perform_merge(dir, children, "./")

      assert %Report{status: :clean} = report
      assert Enum.map(report.entries, & &1.status) == [:merged, :merged]
      assert report.genuine_conflicts == []

      note = SubagentProcessing.build_merge_message(report, children, "", [])

      assert note =~ "System Note: Successfully auto-merged changes from subagents."
      assert File.read!(Path.join(dir, "src/b.ex")) =~ "defmodule B"
      assert File.read!(Path.join(dir, "doc/x.md")) == "# Doc\n"

      assert Git.branch_exists?(dir, "evogit-agent-T1-A0")
      assert Git.branch_exists?(dir, "evogit-agent-T1-A1")

      assert SubagentProcessing.delete_merged_branches(report, dir) == :ok

      refute Git.branch_exists?(dir, "evogit-agent-T1-A0")
      refute Git.branch_exists?(dir, "evogit-agent-T1-A1")
    end

    test "out-of-scope CONTEXT.md edit is dropped in favour of the parent", %{
      tmp_dir: tmp_dir,
      merge_fixtures: fixtures
    } do
      # A child spawned at ./doc edits ./src/CONTEXT.md (out of scope).
      %{dir: dir, children: children} =
        merge_repo!(fixtures, :out_of_scope, Path.join(tmp_dir, "out_of_scope"))

      [%{commit_sha: child_sha}] = children

      report = SubagentProcessing.perform_merge(dir, children, "./src")

      assert report.status == :clean

      assert [%{status: :auto_resolved, node_path: "./doc", commit_sha: ^child_sha}] =
               report.entries

      note = SubagentProcessing.build_merge_message(report, children, "", [])

      assert note =~ "Dropped out-of-scope edit"
      assert note =~ "child node: ./doc"
      assert note =~ "child src context"

      assert File.read!(Path.join(dir, "src/CONTEXT.md")) == "parent src context\n"
      assert File.read!(Path.join(dir, "doc/x.md")) == "# Doc\n"
      assert clean_worktree?(dir)
    end

    test "in-scope child beats an ancestor-level parent edit", %{
      tmp_dir: tmp_dir,
      merge_fixtures: fixtures
    } do
      %{dir: dir, children: children} =
        merge_repo!(fixtures, :in_scope, Path.join(tmp_dir, "in_scope"))

      report = SubagentProcessing.perform_merge(dir, children, "./")

      assert report.status == :clean
      assert [%{status: :auto_resolved}] = report.entries
      assert report.genuine_conflicts == []

      note = SubagentProcessing.build_merge_message(report, children, "", [])

      assert note =~ "System Note: Successfully auto-merged changes from subagents."
      assert note =~ "src/CONTEXT.md: kept theirs (node ./src)"
      assert File.read!(Path.join(dir, "src/CONTEXT.md")) == "child src context\n"
      assert clean_worktree?(dir)
    end

    test "same-node CONTEXT.md conflict: reported, worktree clean, no branch deleted",
         %{tmp_dir: tmp_dir, merge_fixtures: fixtures} do
      %{dir: dir, children: children} =
        merge_repo!(fixtures, :same_node, Path.join(tmp_dir, "same_node"))

      [child_one, child_two] = Enum.map(children, & &1.commit_sha)

      report = SubagentProcessing.perform_merge(dir, children, "./")

      assert report.status == :conflict

      note = SubagentProcessing.build_merge_message(report, children, "", [])

      assert note =~ "System Note: Auto-merging subagent changes hit conflicts."
      assert note =~ "your worktree is clean at HEAD"
      assert note =~ child_one
      assert note =~ child_two
      assert note =~ "./src"
      assert note =~ "unresolved: both sides own this node"
      refute note =~ "Branches of merged children were deleted"
      assert porcelain(dir) == ""

      assert SubagentProcessing.delete_merged_branches(report, dir) == :ok

      assert Git.branch_exists?(dir, "evogit-agent-T1-A0")
      assert Git.branch_exists?(dir, "evogit-agent-T1-A1")
    end

    test "non-CONTEXT.md conflict is never auto-resolved and keeps both branches",
         %{tmp_dir: tmp_dir, merge_fixtures: fixtures} do
      %{dir: dir, children: children} =
        merge_repo!(fixtures, :source_conflict, Path.join(tmp_dir, "source_conflict"))

      report = SubagentProcessing.perform_merge(dir, children, "./")

      assert report.status == :conflict
      assert report.auto_resolutions == []
      assert [conflict] = report.genuine_conflicts
      assert conflict.file == "src/a.ex"

      note = SubagentProcessing.build_merge_message(report, children, "", [])

      assert note =~ "src/a.ex"
      refute note =~ "Auto-resolutions applied"
      refute note =~ "Branches of merged children were deleted"
      assert porcelain(dir) == ""

      assert SubagentProcessing.delete_merged_branches(report, dir) == :ok

      assert Git.branch_exists?(dir, "evogit-agent-T1-A0")
      assert Git.branch_exists?(dir, "evogit-agent-T1-A1")
    end

    test "cross-repo results only: the cross-repo note is the whole message", %{
      tmp_dir: tmp_dir,
      git_template: template
    } do
      dir = init_repo(template, Path.join(tmp_dir, "cross_repo_only"))

      specs = [{0, subagent_spec(0, "./", repo_id: "original")}]
      results = [{:ok, %Result{result: "done", commit_sha: "abc123", branch: "worker-branch"}}]

      {children, cross_repo_details} =
        SubagentProcessing.collect_mergeable_results(specs, results, "primary")

      assert children == []
      assert cross_repo_details == [{"original", "abc123"}]

      report = SubagentProcessing.perform_merge(dir, children, "./")
      assert report == nil

      cross_repo_note =
        "\nSystem Note: 1 subagent(s) committed to another repository and were NOT merged into this one:\n  - original: abc123"

      assert SubagentProcessing.build_merge_message(
               report,
               children,
               cross_repo_note,
               cross_repo_details
             ) == cross_repo_note
    end

    test "no results at all yields no message" do
      assert SubagentProcessing.build_merge_message(nil, [], "", []) == nil
      assert SubagentProcessing.perform_merge("/nonexistent", [], "./") == nil
    end

    test "collect_mergeable_results/3 keeps spawn order and separates cross-repo children" do
      specs = [
        {7, subagent_spec(7, "./src", objective: "seven")},
        {3, subagent_spec(3, "./doc", agent_module: EvoGit.Agents.Investigator)},
        {5, subagent_spec(5, "./", repo_id: "original")},
        {9, subagent_spec(9, "./lib")}
      ]

      results = [
        {:ok, %Result{result: "a", commit_sha: "sha7", branch: "branch7"}},
        {:ok, %Result{result: "b", commit_sha: "sha3", branch: "branch3"}},
        {:ok, %Result{result: "c", commit_sha: "sha5", branch: "branch5"}},
        {:error, :failed}
      ]

      {children, cross_repo_details} =
        SubagentProcessing.collect_mergeable_results(specs, results, "primary")

      assert children == [
               %{
                 index: 7,
                 commit_sha: "sha7",
                 branch: "branch7",
                 node_path: "./src",
                 agent_module: EvoGit.Agents.Executor,
                 objective: "seven"
               },
               %{
                 index: 3,
                 commit_sha: "sha3",
                 branch: "branch3",
                 node_path: "./doc",
                 agent_module: EvoGit.Agents.Investigator,
                 objective: "objective 3"
               }
             ]

      assert cross_repo_details == [{"original", "sha5"}]

      # nil commit shas are skipped; a nil branch is carried through untouched.
      assert {[%{commit_sha: "sha1", branch: nil}], []} =
               SubagentProcessing.collect_mergeable_results(
                 [{1, subagent_spec(1, "./")}],
                 [{:ok, %Result{result: "x", commit_sha: "sha1"}}],
                 "primary"
               )

      assert SubagentProcessing.collect_mergeable_results(
               [{1, subagent_spec(1, "./")}],
               [{:ok, %Result{result: "x", commit_sha: nil}}],
               "primary"
             ) == {[], []}
    end
  end

  # ---------------------------------------------------------------------------
  # Merge-test helpers — real git repos under the ExUnit tmp dir.
  #
  # EVERY repo starts as a copy of the module's `.git` template (built once in
  # `setup_all/1`), so `git init` + the fixture identity config cost 4
  # subprocesses per MODULE rather than per test. The template's identity is
  # also PRIMED into `EvoGit.GitEnv`'s per-repo memo on every copy
  # (`prime_identity!/1`) — the first git invocation in a fresh repo would
  # otherwise spend two extra `git config` subprocesses re-reading the very
  # values the template already pins.
  # ---------------------------------------------------------------------------

  # A module-wide scratch directory (ExUnit's `:tmp_dir` is per test, and these
  # fixtures must outlive a single test).
  defp module_scratch_dir!(prefix) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    dir
  end

  # Builds the per-module repository template: `git init` with an EMPTY template
  # dir (no hook samples / description boilerplate), the fixture commit identity
  # + `commit.gpgsign=false`, and `core.abbrev=40` so `git commit` prints the new
  # commit's FULL sha (see `commit_files/3`).
  defp git_template! do
    root =
      Path.join(
        System.tmp_dir!(),
        "evogit_git_template_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    empty_template = Path.join(root, "empty_template")
    File.mkdir_p!(empty_template)
    seed = Path.join(root, "seed")

    {_output, 0} =
      System.cmd("git", ["init", "-q", "--template=#{empty_template}", seed],
        stderr_to_stdout: true
      )

    for {key, value} <- [
          {"user.email", "test@example.com"},
          {"user.name", "Test User"},
          {"commit.gpgsign", "false"},
          {"core.abbrev", "40"}
        ] do
      {_output, 0} =
        System.cmd("git", ["config", key, value], cd: seed, stderr_to_stdout: true)
    end

    seed
  end

  defp init_repo(template, dir) do
    File.mkdir_p!(dir)
    File.cp_r!(Path.join(template, ".git"), Path.join(dir, ".git"))
    prime_identity!(dir)
    dir
  end

  # Seeds `EvoGit.GitEnv`'s per-repo identity memo with the values the template's
  # config pins, so the repo's first git invocation skips the two `git config`
  # subprocesses. The resolved env is byte-identical to what a real read
  # produces (the template config holds exactly these values).
  defp prime_identity!(dir) do
    EvoGit.GitEnv.prime_config_identity_cache(dir, "Test User", "test@example.com")
  end

  # ---------------------------------------------------------------------------
  # Merge fixtures — one `git fast-import` per MODULE, one `File.cp_r!/2` per
  # test (`merge_repo!/3`).
  #
  # Every ContextMerge test needs the same tiny commit graph: a merge-target
  # ("parent") tree plus one commit per child, laid out on named branches.
  # Building it per test with `git add` + `git commit` + `git checkout` cost 8-9
  # subprocesses PER TEST — the bulk of each test's body time. The whole graph
  # (3 bases + 10 child/parent commits, ~1 KB of loose objects) is therefore
  # imported in a SINGLE `git fast-import` subprocess, each scenario's
  # repository (parent checked out, child branches already in place) is
  # snapshotted ONCE in `setup_all/1` — that snapshot does pay ONE `git
  # checkout` — and a test then only COPIES its snapshot, with no git
  # subprocess at all. Identities and timestamps are pinned, so the fixture
  # SHAs are identical on every run.
  # ---------------------------------------------------------------------------

  # Named commits, PARENTS FIRST: `from <mark>` may only reference a commit
  # declared earlier. `parent: nil` marks a root commit.
  @merge_commits [
    base_root: %{
      parent: nil,
      message: "base",
      files: [{"CONTEXT.md", "# Root\n"}, {"src/a.ex", "defmodule A do\nend\n"}]
    },
    base_src: %{
      parent: nil,
      message: "base",
      files: [{"src/CONTEXT.md", "base src context\n"}, {"src/a.ex", "defmodule A do\nend\n"}]
    },
    base_src_only: %{
      parent: nil,
      message: "base",
      files: [{"src/CONTEXT.md", "base src context\n"}]
    },
    parent_src_edit: %{
      parent: :base_src,
      message: "parent work",
      files: [{"src/CONTEXT.md", "parent src context\n"}]
    },
    parent_root_edit: %{
      parent: :base_src_only,
      message: "parent work",
      files: [{"src/CONTEXT.md", "root parent context\n"}]
    },
    clean_src: %{
      parent: :base_root,
      message: "child one",
      files: [{"src/b.ex", "defmodule B do\nend\n"}]
    },
    clean_doc: %{parent: :base_root, message: "child two", files: [{"doc/x.md", "# Doc\n"}]},
    out_of_scope_child: %{
      parent: :base_src,
      message: "child work",
      files: [{"src/CONTEXT.md", "child src context\n"}, {"doc/x.md", "# Doc\n"}]
    },
    in_scope_child: %{
      parent: :base_src_only,
      message: "child work",
      files: [{"src/CONTEXT.md", "child src context\n"}]
    },
    same_node_one: %{
      parent: :base_root,
      message: "child one",
      files: [{"src/CONTEXT.md", "child one\n"}]
    },
    same_node_two: %{
      parent: :base_root,
      message: "child two",
      files: [{"src/CONTEXT.md", "child two\n"}]
    },
    source_one: %{parent: :base_root, message: "child one", files: [{"src/a.ex", "one\n"}]},
    source_two: %{parent: :base_root, message: "child two", files: [{"src/a.ex", "two\n"}]}
  ]

  # Scenario => %{parent: <commit key>, children: [{index, <commit key>, node_path}]}
  # — the child list is in SPAWN order, which is what `perform_merge/3` wants.
  @merge_scenarios [
    clean: %{
      parent: :base_root,
      children: [{0, :clean_src, "./src"}, {1, :clean_doc, "./doc"}]
    },
    out_of_scope: %{parent: :parent_src_edit, children: [{0, :out_of_scope_child, "./doc"}]},
    in_scope: %{parent: :parent_root_edit, children: [{0, :in_scope_child, "./src"}]},
    same_node: %{
      parent: :base_root,
      children: [{0, :same_node_one, "./src"}, {1, :same_node_two, "./src"}]
    },
    source_conflict: %{
      parent: :base_root,
      children: [{0, :source_one, "./src"}, {1, :source_two, "./src"}]
    }
  ]

  # Pinned commit identity/timestamp for the fast-import graph: identical on
  # every run (and on every host), so fixture SHAs never drift.
  @fixture_epoch 1_600_000_000

  defp merge_fixtures!(template) do
    scratch = module_scratch_dir!("subagent_processing_merge_fixtures")
    on_exit(fn -> File.rm_rf!(scratch) end)

    object_store = Path.join(scratch, "objects")
    init_repo(template, object_store)
    shas = import_merge_graph!(object_store)

    Map.new(@merge_scenarios, fn {name, scenario} ->
      dir = Path.join(scratch, "scenario_#{name}")
      File.mkdir_p!(dir)
      File.cp_r!(Path.join(object_store, ".git"), Path.join(dir, ".git"))
      prime_identity!(dir)

      Enum.each(scenario.children, fn {index, commit, _node_path} ->
        write_branch_ref!(dir, branch_name(index), Map.fetch!(shas, commit))
      end)

      # The ONE `git checkout` a scenario pays: write the merge target into the
      # index + worktree (what `git checkout -B` did in the old per-test setup).
      {:ok, _output} =
        Git.run(["checkout", "-q", "-B", "parent", Map.fetch!(shas, scenario.parent)], dir)

      children =
        Enum.map(scenario.children, fn {index, commit, node_path} ->
          {index, Map.fetch!(shas, commit), node_path}
        end)

      {name, %{dir: dir, children: children}}
    end)
  end

  # One snapshot COPY per test: `File.cp_r!/2` reproduces the whole repository
  # (objects, refs, index, checked-out files), so the test owns an independent
  # repo in exactly the state the scenario describes, at zero git subprocesses.
  defp merge_repo!(fixtures, scenario, dir) do
    snapshot = Map.fetch!(fixtures, scenario)
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(snapshot.dir, dir)
    prime_identity!(dir)

    children =
      Enum.map(snapshot.children, fn {index, sha, node_path} ->
        child(index, sha, node_path, [])
      end)

    %{dir: dir, children: children}
  end

  defp branch_name(index), do: "evogit-agent-T1-A#{index}"

  defp write_branch_ref!(dir, branch, sha) do
    path = Path.join([dir, ".git", "refs", "heads", branch])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, sha <> "\n")
  end

  # Imports `@merge_commits` into `dir`'s object store, returning
  # `%{commit_key => sha}` (read back from the `--export-marks` report, so no
  # `git rev-parse` per commit).
  defp import_merge_graph!(dir) do
    marks_by_name = @merge_commits |> Keyword.keys() |> Enum.with_index(1) |> Map.new()
    marks_path = Path.join(dir, "fixture.marks")

    stream =
      Enum.map(@merge_commits, fn {name, commit} ->
        fixture_commit_stream(name, commit, marks_by_name)
      end)

    run_fast_import!(dir, stream, marks_path)

    by_mark =
      marks_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Map.new(fn line ->
        [":" <> mark, sha] = String.split(line, " ")
        {String.to_integer(mark), sha}
      end)

    Map.new(marks_by_name, fn {name, mark} -> {name, Map.fetch!(by_mark, mark)} end)
  end

  defp fixture_commit_stream(name, commit, marks_by_name) do
    parent =
      case commit.parent do
        nil -> []
        parent -> ["from :", Integer.to_string(Map.fetch!(marks_by_name, parent)), "\n"]
      end

    files =
      Enum.map(commit.files, fn {path, content} ->
        ["M 100644 inline ", path, "\n", fixture_data(content)]
      end)

    [
      "commit refs/fixtures/",
      Atom.to_string(name),
      "\n",
      "mark :",
      Integer.to_string(Map.fetch!(marks_by_name, name)),
      "\n",
      "author Test User <test@example.com> #{@fixture_epoch} +0000\n",
      "committer Test User <test@example.com> #{@fixture_epoch} +0000\n",
      fixture_data(commit.message),
      parent,
      files,
      "\n"
    ]
  end

  # fast-import's counted `data <n>` form: the byte count frames content with or
  # without a trailing newline exactly, and costs no escaping.
  defp fixture_data(content) do
    ["data ", Integer.to_string(byte_size(content)), "\n", content, "\n"]
  end

  # `git fast-import` reads its command stream from STDIN, which `System.cmd/3`
  # cannot write — this Port is the file's only stdin-driven git call. `done`
  # ends the stream; a non-zero exit raises with git's own diagnostics.
  defp run_fast_import!(dir, stream, marks_path) do
    git = System.find_executable("git") || raise "git is not available on PATH"

    port =
      Port.open({:spawn_executable, git}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["fast-import", "--quiet", "--export-marks=#{marks_path}"],
        cd: dir
      ])

    Port.command(port, stream)
    Port.command(port, "done\n")
    await_fast_import!(port, "")
  end

  defp await_fast_import!(port, output) do
    receive do
      {^port, {:data, data}} ->
        await_fast_import!(port, output <> data)

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, code}} ->
        raise "git fast-import failed (exit #{code}): #{output}"
    after
      30_000 -> raise "git fast-import timed out: #{output}"
    end
  end

  defp commit_files(dir, files, message) do
    Enum.each(files, fn {path, content} ->
      full_path = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(full_path))
      File.write!(full_path, content)
    end)

    {:ok, _output} = Git.add(dir, ".")
    {:ok, output} = Git.commit(dir, message)
    committed_sha(dir, output)
  end

  # `git commit` prints "[<branch> <sha>] <subject>" — the template pins
  # `core.abbrev=40`, so that sha is complete and usable as a merge target
  # without an extra `rev-parse` spawn. If the output shape ever changes, fall
  # back to resolving HEAD (correct, only slower).
  defp committed_sha(dir, commit_output) do
    case Regex.run(~r/^\[[^\]]* ([0-9a-f]{40})\]/m, commit_output) do
      [_, sha] -> sha
      _ -> rev_parse!(dir)
    end
  end

  defp rev_parse!(dir) do
    {:ok, sha} = Git.rev_parse(dir)
    sha
  end

  defp clean_worktree?(dir), do: porcelain(dir) == ""

  defp porcelain(dir) do
    {:ok, output} = Git.status(dir)
    output
  end

  defp child(index, commit_sha, node_path, opts) do
    %{
      index: index,
      commit_sha: commit_sha,
      branch: Keyword.get(opts, :branch, "evogit-agent-T1-A#{index}"),
      node_path: node_path,
      agent_module: Keyword.get(opts, :agent_module, EvoGit.Agents.Executor),
      objective: Keyword.get(opts, :objective, "child #{index}")
    }
  end

  defp subagent_spec(index, node_path, opts \\ []) do
    %AgentSpec{
      context_node: %ContextNode{path: node_path, repo: "/repo"},
      phylo_node: %PhyloGraphNode{repo: "/repo", base_commit: "base", current_commit: "base"},
      agent_module: Keyword.get(opts, :agent_module, EvoGit.Agents.Executor),
      objective: Keyword.get(opts, :objective, "objective #{index}"),
      repo_id: Keyword.get(opts, :repo_id, "primary")
    }
  end
end
