defmodule EvoGit.RuntimeTest do
  @moduledoc """
  Pins `EvoGit.Runtime.ensure_repo/1`'s FRAMEWORK-TREE guard.

  A workspace run's agents own real git worktrees of the VCT root repository at
  `<vct_root>/.genesis/workers/worker_T<n>_A<m>`, so a raw `vct:///workspaces/…`
  point that escaped admission (or any path naming the framework tree) must
  never `git init` INSIDE it: `ensure_repo/1` answers
  `{:error, {:workspace_point_requires_admission, path}}` and creates nothing.
  Every ordinary repository path keeps the pre-existing contract (`:ok`, after
  an init-and-initial-commit when it is not a repository yet).

  `async: false`: the VCT root is the app-global one (this run's UNIQUE temp data
  dir, per `config/test.exs`), and the guard's diagnostic is asserted through
  `capture_log/1`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias EvoGit.Adapters.Git
  alias EvoGit.Runtime

  describe "ensure_repo/1 framework-tree guard" do
    test "refuses the VCT root repository itself" do
      vct_root = EvoGit.VCT.root_dir()

      log =
        capture_log(fn ->
          assert {:error, {:workspace_point_requires_admission, ^vct_root}} =
                   Runtime.ensure_repo(vct_root)
        end)

      assert log =~ "Refusing to initialize a git repository inside the VCT framework tree"
      # The framework repository is untouched (it is boot-created, never re-inited).
      assert File.dir?(Path.join(vct_root, ".git"))
    end

    test "refuses a fresh path inside the framework tree and creates no .git there" do
      vct_root = EvoGit.VCT.root_dir()
      path = Path.join([vct_root, ".genesis", "runtime_ensure_#{unique_suffix()}"])

      log =
        capture_log(fn ->
          assert {:error, {:workspace_point_requires_admission, ^path}} =
                   Runtime.ensure_repo(path)
        end)

      assert log =~ "Refusing to initialize a git repository inside the VCT framework tree"
      refute File.exists?(path)
      refute File.dir?(Path.join(path, ".git"))
    end
  end

  describe "ensure_repo/1 ordinary repositories (regression)" do
    test "a plain temp dir is still initialized, committed and idempotent" do
      tmp = Path.join(System.tmp_dir!(), "evogit_runtime_ensure_#{unique_suffix()}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      capture_log(fn ->
        assert :ok = Runtime.ensure_repo(tmp)
      end)

      assert File.dir?(Path.join(tmp, ".git"))
      assert File.read!(Path.join(tmp, ".gitignore")) == "/.genesis\n"
      assert {:ok, _sha} = Git.rev_parse(tmp)

      # A second call is a no-op (the repository already exists).
      capture_log(fn -> assert :ok = Runtime.ensure_repo(tmp) end)
    end

    test "an existing repository is resolved without a new commit" do
      tmp = Path.join(System.tmp_dir!(), "evogit_runtime_existing_#{unique_suffix()}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      assert {:ok, _} = Git.init(tmp)
      File.write!(Path.join(tmp, "README.md"), "# existing repo\n")
      assert {:ok, _} = Git.add(tmp, "README.md")
      assert {:ok, _} = Git.commit(tmp, "initial commit")
      assert {:ok, sha} = Git.rev_parse(tmp)

      capture_log(fn -> assert :ok = Runtime.ensure_repo(tmp) end)

      # The pre-existing history is unchanged.
      assert {:ok, ^sha} = Git.rev_parse(tmp)
    end
  end

  defp unique_suffix, do: System.unique_integer([:positive])
end
