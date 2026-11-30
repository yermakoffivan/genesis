defmodule EvoGit.Runtime.HelpersTest do
  use ExUnit.Case, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.Agent.Result
  alias EvoGit.Runtime.Helpers
  alias EvoGit.Store.Codec

  # --------------------------------------------------------------------------
  # Shared temp git-repo setup (mirrors test/evo_git/adapters/git_test.exs)
  # --------------------------------------------------------------------------
  setup do
    tmp_dir = unique_tmp_dir!("evogit_helpers")

    File.mkdir_p!(tmp_dir)
    Git.init(tmp_dir)

    on_exit(fn -> rm_tmp_dir(tmp_dir) end)

    {:ok, %{tmp_dir: tmp_dir}}
  end

  # --------------------------------------------------------------------------
  # Scratch-directory helpers
  #
  # `System.unique_integer/0` is only unique WITHIN one BEAM instance: its
  # sequence starts at a fresh-VM-dependent base, so two `mix test` BEAMs
  # running at the same time (separate worktrees, one shared
  # `System.tmp_dir!()`) can mint the SAME integer — and therefore the same
  # absolute path — inside overlapping windows of a few hundred calls.
  # `File.rm_rf!/1` then raises `:eexist` when one process recreates an entry
  # while the other is deleting the directory (`rmdir(2)` returns ENOTEMPTY,
  # which Erlang maps to `:eexist`), or when a `git` child orphaned by a killed
  # run is still writing into it.
  # Naming from the owning BEAM's OS pid plus a positive monotonic integer
  # makes every path process-unique; `Path.expand/1` pins it absolute so
  # equality assertions hold on all platforms (e.g. macOS /var -> /private/var).
  # --------------------------------------------------------------------------
  defp unique_tmp_dir!(prefix) do
    Path.expand(
      Path.join(
        System.tmp_dir!(),
        "#{prefix}_#{System.pid()}_#{System.unique_integer([:positive, :monotonic])}"
      )
    )
  end

  # Teardown must never fail a test over scratch state: `File.rm_rf/1` reports
  # (instead of raising) a deletion a concurrent writer raced. The pid-scoped
  # name above means such a writer can never be this test's own git children.
  defp rm_tmp_dir(dir), do: File.rm_rf(dir)

  # Sets up the standard "primary repo with agent changes" shape used by the
  # merge_and_report tests: two commits, HEAD reset back to the first so the
  # repo's base differs from the agent's final_sha. Returns {final_sha, base_sha}.
  defp setup_primary_with_changes!(tmp_dir) do
    File.write!(Path.join(tmp_dir, "test.txt"), "initial")
    {:ok, _} = Git.add(tmp_dir, "test.txt")
    {:ok, _} = Git.commit(tmp_dir, "Initial commit")

    File.write!(Path.join(tmp_dir, "test.txt"), "updated")
    {:ok, _} = Git.add(tmp_dir, "test.txt")
    {:ok, _} = Git.commit(tmp_dir, "Second commit")
    {:ok, final_sha} = Git.rev_parse(tmp_dir)

    assert match?({:ok, _}, Git.reset_hard(tmp_dir, "HEAD~1"))
    {:ok, base_sha} = Git.rev_parse(tmp_dir)
    refute base_sha == final_sha

    {final_sha, base_sha}
  end

  # ==========================================================================
  # generate_branch_name/1
  # ==========================================================================
  describe "generate_branch_name/1" do
    test "starts with the expected prefix" do
      name = Helpers.generate_branch_name("genesis")

      assert String.starts_with?(name, "genesis/agent_")
    end

    test "suffix after the last underscore is exactly 8 lowercase hex chars" do
      name = Helpers.generate_branch_name("evolve")
      suffix = name |> String.split("_") |> List.last()

      assert Regex.match?(~r/^[0-9a-f]{8}$/, suffix)
    end

    test "two calls produce different names (randomness)" do
      name1 = Helpers.generate_branch_name("genesis")
      name2 = Helpers.generate_branch_name("genesis")

      refute name1 == name2
    end

    test "does not contain the legacy evogit namespace" do
      name = Helpers.generate_branch_name("genesis")

      refute String.contains?(name, "evogit")
    end
  end

  # ==========================================================================
  # new_codebase?/1
  #
  # NOTE: The bulk of new_codebase?/1 behavior is covered in
  # genesis_test.exs. Here we only add a couple of edge cases.
  # ==========================================================================
  describe "new_codebase?/1 edge cases" do
    test "returns false for a directory containing an unknown subdirectory" do
      tmp_dir = unique_tmp_dir!("evogit_helpers_test")

      File.mkdir_p!(Path.join(tmp_dir, "some_pkg"))

      assert Helpers.new_codebase?(tmp_dir) == false

      rm_tmp_dir(tmp_dir)
    end

    test "returns true for a nonexistent directory" do
      nonexistent = unique_tmp_dir!("evogit_helpers_test_nonexistent")

      assert Helpers.new_codebase?(nonexistent) == true
    end
  end

  # ==========================================================================
  # validate_node_path/2
  # ==========================================================================
  describe "validate_node_path/2" do
    test "\"./\" always returns :ok", %{tmp_dir: tmp_dir} do
      assert :ok = Helpers.validate_node_path("./", tmp_dir)
    end

    test "an absolute path returns an error mentioning \"absolute path\"", %{
      tmp_dir: tmp_dir
    } do
      abs_path = Path.join(tmp_dir, "lib")

      assert {:error, {:invalid_node_path, msg}} =
               Helpers.validate_node_path(abs_path, tmp_dir)

      assert String.contains?(msg, "absolute path")
    end

    test "a relative path to a non-existent directory returns an error mentioning \"Directory does not exist\"",
         %{tmp_dir: tmp_dir} do
      assert {:error, {:invalid_node_path, msg}} =
               Helpers.validate_node_path("./does_not_exist", tmp_dir)

      assert String.contains?(msg, "Directory does not exist")
    end

    test "a relative path to a directory without CONTEXT.md returns an error mentioning \"No CONTEXT.md found\"",
         %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, "no_context"))

      assert {:error, {:invalid_node_path, msg}} =
               Helpers.validate_node_path("./no_context", tmp_dir)

      assert String.contains?(msg, "No CONTEXT.md found")
    end

    test "a relative path to a directory with CONTEXT.md returns :ok", %{
      tmp_dir: tmp_dir
    } do
      dir = Path.join(tmp_dir, "with_context")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "CONTEXT.md"), "# Context")

      assert :ok = Helpers.validate_node_path("./with_context", tmp_dir)
    end
  end

  # ==========================================================================
  # resolve_starting_commit/2
  # ==========================================================================
  describe "resolve_starting_commit/2" do
    test "with nil returns the current HEAD sha", %{tmp_dir: tmp_dir} do
      # Create at least one commit so HEAD resolves
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      {:ok, head_sha} = Git.rev_parse(tmp_dir)

      assert {:ok, ^head_sha} = Helpers.resolve_starting_commit(tmp_dir, nil)
    end

    test "with \"HEAD\" returns the current HEAD sha", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      {:ok, head_sha} = Git.rev_parse(tmp_dir)

      assert {:ok, ^head_sha} = Helpers.resolve_starting_commit(tmp_dir, "HEAD")
    end

    test "with a nonexistent ref returns an error tuple", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      result = Helpers.resolve_starting_commit(tmp_dir, "nonexistent-branch")

      # Must be an error, never {:ok, _}
      refute match?({:ok, _}, result)
    end

    test "with a non-existent 40-hex commit SHA returns the structured error", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      ref = String.duplicate("0", 40)

      assert {:error, {:invalid_starting_commit, ^ref, ^tmp_dir, output}} =
               Helpers.resolve_starting_commit(tmp_dir, ref)

      assert is_binary(output)
      assert output != ""
    end

    test "with a non-existent branch or tag name returns the structured error", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      for ref <- ["no-such-branch", "no-such-tag"] do
        assert {:error, {:invalid_starting_commit, ^ref, ^tmp_dir, output}} =
                 Helpers.resolve_starting_commit(tmp_dir, ref)

        assert is_binary(output)
        assert output != ""
      end
    end

    test "resolves a full SHA, a branch name, and a lightweight tag to the commit sha", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")
      {:ok, head_sha} = Git.rev_parse(tmp_dir)

      {:ok, _} = Git.create_branch(tmp_dir, "feature-branch", head_sha)
      {:ok, _} = Git.tag(tmp_dir, "lightweight", head_sha)

      for ref <- [head_sha, "feature-branch", "lightweight"] do
        assert {:ok, ^head_sha} = Helpers.resolve_starting_commit(tmp_dir, ref)
      end
    end

    test "resolves an annotated tag to its peeled commit sha", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")
      {:ok, head_sha} = Git.rev_parse(tmp_dir)

      {:ok, _} = Git.run(["tag", "-a", "annotated", "-m", "annotated message"], tmp_dir)

      assert {:ok, ^head_sha} = Helpers.resolve_starting_commit(tmp_dir, "annotated")
    end

    test "rejects refs pointing at non-commit objects (tree/blob) with the structured error", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      # A tree object ref: git rejects the ^{commit} peel with "expected commit type".
      assert {:error, {:invalid_starting_commit, "HEAD^{tree}", ^tmp_dir, tree_output}} =
               Helpers.resolve_starting_commit(tmp_dir, "HEAD^{tree}")

      assert is_binary(tree_output)
      assert tree_output =~ "expected commit type"

      # A blob ref: git parses the ^{commit} peel as part of the path, so the
      # failure text differs across git versions — but the shape must still be
      # the structured error, never the raw git tuple.
      assert {:error, {:invalid_starting_commit, "HEAD:test.txt", ^tmp_dir, blob_output}} =
               Helpers.resolve_starting_commit(tmp_dir, "HEAD:test.txt")

      assert is_binary(blob_output)
      assert blob_output != ""
    end

    test "empty repo (unborn HEAD): nil and \"HEAD\" both fail with ref \"HEAD\"", %{
      tmp_dir: tmp_dir
    } do
      # The setup fixture tmp_dir is a git-init'ed repo with no commits yet.
      assert {:error, {:invalid_starting_commit, "HEAD", ^tmp_dir, nil_output}} =
               Helpers.resolve_starting_commit(tmp_dir, nil)

      assert {:error, {:invalid_starting_commit, "HEAD", ^tmp_dir, head_output}} =
               Helpers.resolve_starting_commit(tmp_dir, "HEAD")

      assert is_binary(nil_output)
      assert is_binary(head_output)
    end
  end

  # ==========================================================================
  # notify_finalizing/1
  # ==========================================================================
  describe "notify_finalizing/1" do
    test "does not crash with a task_id string" do
      assert Helpers.notify_finalizing("t123") in [:ok, nil]
    end

    test "does not crash with nil" do
      assert Helpers.notify_finalizing(nil) in [:ok, nil]
    end
  end

  # ==========================================================================
  # merge_and_report/3
  # ==========================================================================
  describe "merge_and_report/3" do
    test "returns no_changes: true with nil branch_name when commit_sha is nil", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      agent_output = %Result{
        commit_sha: nil,
        result: "test",
        tag: nil,
        usage: nil,
        agent_count: 1
      }

      assert {:ok, report} = Helpers.merge_and_report(tmp_dir, agent_output, "genesis")
      assert report.no_changes == true
      assert report.branch_name == nil
    end

    test "returns no_changes: true when commit_sha equals the base (HEAD) sha", %{
      tmp_dir: tmp_dir
    } do
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      {:ok, base_sha} = Git.rev_parse(tmp_dir)

      agent_output = %Result{
        commit_sha: base_sha,
        result: "test",
        tag: nil,
        usage: nil,
        agent_count: 1
      }

      assert {:ok, report} = Helpers.merge_and_report(tmp_dir, agent_output, "genesis")
      assert report.no_changes == true
      assert report.branch_name == nil
    end

    test "returns a genesis branch name when commit_sha differs from base", %{
      tmp_dir: tmp_dir
    } do
      # First (base) commit
      File.write!(Path.join(tmp_dir, "test.txt"), "initial")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Initial commit")

      # Second commit — produces a different sha that the "agent" will have produced
      File.write!(Path.join(tmp_dir, "test.txt"), "updated")
      {:ok, _} = Git.add(tmp_dir, "test.txt")
      {:ok, _} = Git.commit(tmp_dir, "Second commit")

      {:ok, final_sha} = Git.rev_parse(tmp_dir)

      # The agent's worktree is separate from this repo. merge_and_report compares
      # the agent's commit_sha against the repo's current HEAD (base_sha), so we
      # reset HEAD back to the first commit to make final_sha differ from base.
      assert match?({:ok, _}, Git.reset_hard(tmp_dir, "HEAD~1"))
      {:ok, base_sha} = Git.rev_parse(tmp_dir)
      refute base_sha == final_sha

      agent_output = %Result{
        commit_sha: final_sha,
        result: "test",
        tag: nil,
        usage: nil,
        agent_count: 1
      }

      assert {:ok, report} = Helpers.merge_and_report(tmp_dir, agent_output, "genesis")
      branch_name = report.branch_name

      assert branch_name != nil
      assert String.starts_with?(branch_name, "genesis/agent_")

      suffix = branch_name |> String.split("_") |> List.last()
      assert Regex.match?(~r/^[0-9a-f]{8}$/, suffix)
    end

    test "returns a repos map with only the primary entry", %{tmp_dir: tmp_dir} do
      {final_sha, _base_sha} = setup_primary_with_changes!(tmp_dir)

      agent_output = %Result{
        commit_sha: final_sha,
        result: "test",
        tag: nil,
        usage: nil,
        agent_count: 1
      }

      assert {:ok, report} = Helpers.merge_and_report(tmp_dir, agent_output, "genesis")
      branch = report.branch_name
      assert branch != nil

      assert report.repos == %{"primary" => %{commit_sha: final_sha, branch_name: branch}}
      assert report.commit_sha == final_sha
    end

    test "report.repos survives the Store.Codec round-trip with string keys", %{
      tmp_dir: tmp_dir
    } do
      {final_sha, _base_sha} = setup_primary_with_changes!(tmp_dir)

      agent_output = %Result{
        commit_sha: final_sha,
        result: "test",
        tag: nil,
        usage: nil,
        agent_count: 1
      }

      assert {:ok, report} = Helpers.merge_and_report(tmp_dir, agent_output, "genesis")
      branch = report.branch_name

      encoded = Codec.encode_result({:ok, report})
      {:ok, decoded} = Codec.decode_result(encoded)

      # "repos" is not a known atomized field, so it stays a STRING key; the
      # per-repo inner maps round-trip with string keys too (JSON-safe).
      assert Map.get(decoded, "repos") == %{
               "primary" => %{"commit_sha" => final_sha, "branch_name" => branch}
             }
    end
  end

  # ==========================================================================
  # merge_and_report repo-less (nil repo path)
  # ==========================================================================
  describe "merge_and_report repo-less (nil repo path)" do
    test "returns the repo-less report shape and performs no git call" do
      # A `nil` repo path is the repo-less finalization used by the Assistant
      # phase: no HEAD resolution, no branch creation, no git subprocess.
      assert {:ok, %{result: "x", commit_sha: nil, branch_name: nil, tag: nil}} =
               Helpers.merge_and_report(nil, %Result{result: "x", commit_sha: nil}, "assistant")
    end
  end

  # ==========================================================================
  # validate_repo_path!/1
  # ==========================================================================
  describe "validate_repo_path!/1" do
    test "returns :ok for non-UNC paths" do
      assert Helpers.validate_repo_path!("/home/user/proj") == :ok
      assert Helpers.validate_repo_path!(Path.join(System.tmp_dir!(), "proj")) == :ok
    end

    test "raises ArgumentError for a forward-slash UNC share path naming the workarounds" do
      err =
        assert_raise ArgumentError, fn ->
          Helpers.validate_repo_path!("//wsl.localhost/Ubuntu-22.04/home/user/proj")
        end

      assert String.contains?(err.message, "//wsl.localhost/Ubuntu-22.04/home/user/proj")
      assert String.contains?(err.message, "worktree")
      assert String.contains?(err.message, "local drive")
      assert String.contains?(err.message, "subst")
      assert String.contains?(err.message, "WSL")
    end

    test "raises ArgumentError for a backslash UNC share path" do
      err =
        assert_raise ArgumentError, fn ->
          Helpers.validate_repo_path!("\\\\server\\share\\proj")
        end

      assert String.contains?(err.message, "\\\\server\\share\\proj")
      assert String.contains?(err.message, "worktree")
      assert String.contains?(err.message, "subst")
    end

    test "does not raise for a bare UNC marker without a share component" do
      assert Helpers.validate_repo_path!("//foo") == :ok
    end
  end

  # ==========================================================================
  # load_repo_notes/2
  # ==========================================================================
  describe "load_repo_notes/2" do
    test "renders the note with gitlink paths when submodules exist", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "file.txt"), "content")
      EvoGit.TestSupport.Submodule.add_gitlink(tmp_dir, "vendor/Sub")
      Git.add(tmp_dir, ".")
      Git.commit(tmp_dir, "Add submodule gitlink")
      {:ok, sha} = Git.rev_parse(tmp_dir, "HEAD")

      note = Helpers.load_repo_notes(tmp_dir, sha)

      assert is_binary(note)
      assert note =~ "## Git Submodules"
      assert note =~ "This repository has git submodules at:"
      assert note =~ "- `vendor/Sub`"
      assert note =~ "git submodule update --init"
      assert note =~ "empty placeholder directories"
      assert note =~ "Never delete the placeholder dirs"
      assert note =~ "do not commit inside submodules"
    end

    test "returns nil when the repo has no gitlinks", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "file.txt"), "content")
      Git.add(tmp_dir, "file.txt")
      Git.commit(tmp_dir, "Initial commit")
      {:ok, sha} = Git.rev_parse(tmp_dir, "HEAD")

      assert Helpers.load_repo_notes(tmp_dir, sha) == nil
    end

    test "returns nil on a bogus treeish (graceful degradation)", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "file.txt"), "content")
      Git.add(tmp_dir, "file.txt")
      Git.commit(tmp_dir, "Initial commit")

      assert Helpers.load_repo_notes(tmp_dir, "bogus-treeish") == nil
    end
  end
end
