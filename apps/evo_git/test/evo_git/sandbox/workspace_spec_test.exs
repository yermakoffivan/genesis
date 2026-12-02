defmodule EvoGit.Sandbox.WorkspaceSpecTest do
  # `async: false` is REQUIRED: this module mutates BEAM-global state — the
  # call-time seams `:evo_git, :sandbox_backend_override` /
  # `:evo_git, :sandbox_mode_override` (observed by every concurrently running
  # sandbox dispatch) plus the once-per-BEAM latches
  # `{EvoGit.Sandbox, :unisolated_warning_emitted}` and
  # `{EvoGit.Sandbox.None, :read_only_cwd_notice_emitted}`.
  #
  # The subject is the DISPATCH layer for a VCT WORKSPACE run: a process that
  # carries `Process.get(:workspace_members)` (one `%{id, path, worktree}` map per
  # member repository) is a WRITABLE multi-repo run whose sandbox opts grant each
  # member WORKTREE plus the run's OWN workspace directory as write roots and
  # each member's git metadata dir plus the VCT root repository's `.git` in the
  # LIST. The run's cwd is the workspace directory inside a real git worktree of
  # the VCT ROOT repository (`<vct>/.genesis/workers/worker_T1_A1/workspaces/demo`),
  # so that directory — never the VCT root itself — is writable. An ordinary
  # process keeps the byte-identical pre-workspace dispatch.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  alias EvoGit.Sandbox
  alias EvoGit.Sandbox.{Bwrap, Linux, MacOS, None}

  # Records the EXACT call shape the dispatcher used. `send/2` targets the
  # CALLING process — the test — because `Sandbox.run/4` and
  # `Sandbox.run_with_partial/7` dispatch synchronously.
  defmodule RecordingBackend do
    @moduledoc false
    def enabled?, do: false

    def run(cwd, executable, args, repo_root) do
      send(self(), {:backend_run, 4, [cwd, executable, args, repo_root]})
      {"", 0}
    end

    def run(cwd, executable, args, repo_root, opts) do
      send(self(), {:backend_run, 5, [cwd, executable, args, repo_root], opts})
      {"", 0}
    end

    def run_with_partial(cwd, executable, args, repo_root, timeout, max_bytes) do
      send(self(), {:backend_partial, 6, [cwd, executable, args, repo_root, timeout, max_bytes]})
      {:ok, "", 0}
    end

    def run_with_partial(cwd, executable, args, repo_root, timeout, max_bytes, opts) do
      send(
        self(),
        {:backend_partial, 7, [cwd, executable, args, repo_root, timeout, max_bytes], opts}
      )

      {:ok, "", 0}
    end
  end

  # A backend that predates the OPTIONAL `run/5` capability — the dispatcher
  # must fall back to the mandatory `run/4` instead of crashing.
  defmodule Run4OnlyBackend do
    @moduledoc false
    def enabled?, do: false

    def run(cwd, executable, args, repo_root) do
      send(self(), {:backend_run, 4, [cwd, executable, args, repo_root]})
      {"", 0}
    end
  end

  setup do
    previous_backend = Application.get_env(:evo_git, :sandbox_backend_override)
    previous_mode = Application.get_env(:evo_git, :sandbox_mode_override)

    # The workspace marker is per-PROCESS; each test gets a fresh process, so
    # clearing it here is enough.
    Process.delete(:workspace_members)
    Process.delete(:workspace_context_root)
    Process.delete(:vct_root)
    None.reset_read_only_warning()
    Sandbox.reset_unisolated_warning()

    on_exit(fn ->
      restore_env(:sandbox_backend_override, previous_backend)
      restore_env(:sandbox_mode_override, previous_mode)
      None.reset_read_only_warning()
      Sandbox.reset_unisolated_warning()
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:evo_git, key)
  defp restore_env(key, value), do: Application.put_env(:evo_git, key, value)

  defp use_backend(module) do
    Application.put_env(:evo_git, :sandbox_backend_override, module)
    module
  end

  # Every `ReadWritePaths=-<path>` value of a systemd-run argv.
  defp systemd_read_write_paths(args) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn
      ["-p", "ReadWritePaths=-" <> path] -> [path]
      _other -> []
    end)
  end

  # The `--bind-try <path> <path>` writable binds of a bwrap argv.
  defp bwrap_writable_binds(argv) do
    argv
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.flat_map(fn
      ["--bind-try", path, same] when path == same -> [path]
      _other -> []
    end)
  end

  # The member facts one workspace agent carries: a repo root and a worktree per
  # member. Neither path must exist — the SPEC is a policy, not an existence
  # check — but keeping them under `tmp_dir` makes a failure readable.
  defp workspace_members(tmp_dir) do
    [
      %{
        id: "alpha",
        path: Path.join(tmp_dir, "repos/alpha"),
        worktree: Path.join(tmp_dir, "worktrees/alpha")
      },
      %{
        id: "beta",
        path: Path.join(tmp_dir, "repos/beta"),
        worktree: Path.join(tmp_dir, "worktrees/beta")
      }
    ]
  end

  # The VCT root repository a workspace run's git worktree lives in. The grant
  # only accepts a REAL directory, so the fixture creates it (with a `.git`).
  defp vct_root(tmp_dir), do: Path.join(tmp_dir, "vct")

  # The workspace directory inside the agent's VCT worktree: the run's cwd and
  # the anchor holding the deliverable `CONTEXT.md`. It must be a REAL directory
  # (it is a write root, and a real shell chdirs into it).
  defp workspace_dir(tmp_dir) do
    Path.join([
      vct_root(tmp_dir),
      ".genesis",
      "workers",
      "worker_T1_A1",
      "workspaces",
      "demo"
    ])
  end

  # Installs the sandbox facts a workspace run carries on its process
  # dictionary: the canonical `[%{id, path, worktree}]` carrier, the workspace
  # CONTEXT.md anchor and the VCT root repository it derives from.
  defp install_workspace_facts(tmp_dir) do
    members = workspace_members(tmp_dir)
    vct = vct_root(tmp_dir)
    workspace = workspace_dir(tmp_dir)

    File.mkdir_p!(workspace)
    File.mkdir_p!(Path.join(vct, ".git"))

    Process.put(:workspace_members, members)
    Process.put(:workspace_context_root, workspace)
    Process.put(:vct_root, vct)

    members
  end

  # A fixture root OUTSIDE the ExUnit tmp dir. The VCT root derivation splits
  # the workspace path on the FIRST `/.genesis/workers/`, and this suite can
  # itself run from a Genesis agent worktree whose own path carries that
  # marker — which would shadow the fixture's. A per-run scratch dir under
  # `System.tmp_dir!()` is marker-free (its name carries the owning BEAM).
  defp scratch_root! do
    root =
      Path.join(
        System.tmp_dir!(),
        "evogit_ws_spec_#{:os.getpid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  # Every git metadata dir a workspace grant must keep writable: one per member
  # worktree (each derived from its member repo root) plus the VCT root
  # repository's own `.git` (the workspace CONTEXT.md commit runs git there).
  defp grant_git_metadata_dirs(members, tmp_dir) do
    Enum.map(members, &Path.join(&1.path, ".git")) ++ [Path.join(vct_root(tmp_dir), ".git")]
  end

  describe "run/4 — workspace threading" do
    test "an ordinary process still gets the 4-arity backend call (no extra keys)" do
      use_backend(RecordingBackend)

      assert {"", 0} = Sandbox.run(System.tmp_dir!(), "/usr/bin/env", ["true"])
      assert_received {:backend_run, 4, [cwd, _executable, ["true"], nil]}
      assert cwd == System.tmp_dir!()
      refute_received {:backend_run, 5, _args, _opts}
    end

    test "a workspace run reaches the OPTIONAL run/5 with the worktree grant", %{
      tmp_dir: tmp_dir
    } do
      use_backend(RecordingBackend)
      members = install_workspace_facts(tmp_dir)

      workspace = workspace_dir(tmp_dir)

      assert {"", 0} = Sandbox.run(workspace, "/usr/bin/env", [])
      assert_received {:backend_run, 5, [cwd, _executable, [], nil], opts}
      assert cwd == workspace

      member_worktrees = Enum.map(members, & &1.worktree)
      # ONE write root per member worktree, in member order, then the workspace
      # directory itself (it holds the deliverable CONTEXT.md).
      assert opts[:write_roots] == member_worktrees ++ [workspace]
      assert workspace in opts[:write_roots]
      # The VCT ROOT repository is never a write root.
      refute vct_root(tmp_dir) in opts[:write_roots]

      # EVERY member's git metadata dir rides the LIST, plus the VCT root
      # repository's own metadata dir (the workspace CONTEXT.md commit runs git
      # there).
      assert opts[:git_metadata_dir] == grant_git_metadata_dirs(members, tmp_dir)
      refute Keyword.has_key?(opts, :read_only_cwd)
      refute_received {:backend_run, 4, _args}
    end

    test "derives the VCT root from the workspace path when :vct_root is absent or stale" do
      use_backend(RecordingBackend)

      root = scratch_root!()
      vct = Path.join(root, "vct")

      workspace =
        Path.join([vct, ".genesis", "workers", "worker_T1_A1", "workspaces", "demo"])

      File.mkdir_p!(workspace)
      File.mkdir_p!(Path.join(vct, ".git"))

      members = workspace_members(root)
      Process.put(:workspace_members, members)
      Process.put(:workspace_context_root, workspace)

      vct_git_dir = Path.join(vct, ".git")

      for stale <- [:absent, Path.join(root, "does-not-exist")] do
        # The `/.genesis/workers/` split of the workspace directory is the
        # fallback, so a missing or non-directory `:vct_root` fact lowers
        # nothing.
        case stale do
          :absent -> Process.delete(:vct_root)
          path -> Process.put(:vct_root, path)
        end

        assert {"", 0} = Sandbox.run(workspace, "/usr/bin/env", [])
        assert_received {:backend_run, 5, _args, opts}
        assert vct_git_dir in opts[:git_metadata_dir]
        assert opts[:write_roots] == Enum.map(members, & &1.worktree) ++ [workspace]
      end
    end

    test "a member with no worktree grants nothing (an ordinary 4-arity call)", %{
      tmp_dir: tmp_dir
    } do
      use_backend(RecordingBackend)

      Process.put(:workspace_members, [
        %{id: "alpha", path: Path.join(tmp_dir, "repos/alpha"), worktree: nil}
      ])

      assert {"", 0} = Sandbox.run(workspace_dir(tmp_dir), "/usr/bin/env")
      assert_received {:backend_run, 4, _args}
      refute_received {:backend_run, 5, _args, _opts}
    end

    test "a backend without run/5 is still called through run/4", %{tmp_dir: tmp_dir} do
      use_backend(Run4OnlyBackend)
      install_workspace_facts(tmp_dir)

      assert {"", 0} = Sandbox.run(workspace_dir(tmp_dir), "/usr/bin/env")
      assert_received {:backend_run, 4, [cwd, _executable, [], nil]}
      assert cwd == workspace_dir(tmp_dir)
    end
  end

  describe "run_with_partial/7 — workspace threading" do
    test "an ordinary process's opts list is passed through UNCHANGED" do
      use_backend(RecordingBackend)
      opts = [execution_id: "proc-1"]

      assert {:ok, "", 0} =
               Sandbox.run_with_partial(
                 System.tmp_dir!(),
                 "/usr/bin/env",
                 [],
                 nil,
                 5_000,
                 nil,
                 opts
               )

      assert_received {:backend_partial, 7, _args, ^opts}
    end

    test "a workspace run REPLACES caller write roots with the worktree grant", %{
      tmp_dir: tmp_dir
    } do
      use_backend(RecordingBackend)
      members = install_workspace_facts(tmp_dir)

      # A caller that asks for its own write root must NOT win: the member
      # worktrees (plus this run's own workspace directory) are what the
      # workspace run means.
      opts = [execution_id: "proc-1", write_roots: ["/would/be/writable"]]

      assert {:ok, "", 0} =
               Sandbox.run_with_partial(
                 workspace_dir(tmp_dir),
                 "/usr/bin/env",
                 [],
                 nil,
                 5_000,
                 nil,
                 opts
               )

      assert_received {:backend_partial, 7, _args, narrowed}

      assert narrowed[:write_roots] ==
               Enum.map(members, & &1.worktree) ++ [workspace_dir(tmp_dir)]

      assert narrowed[:git_metadata_dir] == grant_git_metadata_dirs(members, tmp_dir)
      # The macOS narrowing rides every grant: the workspace's OWN context path,
      # never the whole data dir.
      assert narrowed[:workspace_write_paths] == [workspace_dir(tmp_dir)]
      # Observability keys are preserved untouched.
      assert narrowed[:execution_id] == "proc-1"
    end

    test "an ordinary process carries NO workspace grant keys" do
      use_backend(RecordingBackend)

      assert {:ok, "", 0} =
               Sandbox.run_with_partial(
                 System.tmp_dir!(),
                 "/usr/bin/env",
                 [],
                 nil,
                 5_000,
                 nil,
                 []
               )

      assert_received {:backend_partial, 7, _args, narrowed}
      refute Keyword.has_key?(narrowed, :write_roots)
      refute Keyword.has_key?(narrowed, :git_metadata_dir)
      refute Keyword.has_key?(narrowed, :workspace_write_paths)
    end
  end

  describe "the worktree grant renders writable in every backend" do
    @describetag :tmp_dir

    test "each member worktree and the workspace dir are writable, the VCT root is not", %{
      tmp_dir: tmp_dir
    } do
      use_backend(RecordingBackend)
      members = install_workspace_facts(tmp_dir)

      workspace = workspace_dir(tmp_dir)
      vct = vct_root(tmp_dir)

      assert {:ok, "", 0} =
               Sandbox.run_with_partial(workspace, "/usr/bin/env", [], workspace, 5_000)

      assert_received {:backend_partial, 7, _args, narrowed}

      member_worktrees = Enum.map(members, & &1.worktree)
      vct_git_dir = Path.join(vct, ".git")

      # Linux (systemd-run): ONE ReadWritePaths entry per member worktree plus
      # the run's own workspace directory, and the VCT root's metadata dir — but
      # never the VCT root repository itself. The workspace stays the cwd.
      linux = Linux.args(workspace, "bash", ["-c", "true"], workspace, narrowed)
      writable = systemd_read_write_paths(linux)
      assert Enum.all?(member_worktrees, &(&1 in writable))
      assert workspace in writable
      assert vct_git_dir in writable
      refute vct in writable
      assert "WorkingDirectory=#{workspace}" in linux

      # bwrap: one writable bind per member worktree plus the workspace
      # directory (and the VCT root's git metadata), none for the VCT root
      # itself, while the read-only root bind and the chdir stay.
      bwrap = Bwrap.args(workspace, "bash", ["-c", "true"], workspace, narrowed)
      binds = bwrap_writable_binds(bwrap)
      assert Enum.all?(member_worktrees, &(&1 in binds))
      assert workspace in binds
      assert vct_git_dir in binds
      refute vct in binds

      assert bwrap
             |> Enum.chunk_every(3, 1, :discard)
             |> Enum.any?(&match?(["--ro-bind", "/", "/"], &1))

      assert bwrap
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.member?(["--chdir", workspace])

      # macOS (Seatbelt): a read+write pair for every member worktree, the
      # workspace directory and the VCT root's git metadata; the VCT root itself
      # gets no write rule.
      profile = MacOS.generate_profile(workspace, workspace, narrowed)
      assert Enum.all?(member_worktrees, &(profile =~ ~s{(allow file-write* (subpath "#{&1}"))}))

      assert profile =~
               ~s{(allow file-read* (subpath "#{workspace}"))\n    (allow file-write* (subpath "#{workspace}"))}

      assert profile =~ ~s{(allow file-write* (subpath "#{vct_git_dir}"))}
      refute profile =~ ~s{(allow file-write* (subpath "#{vct}"))}
    end

    test "macOS narrows the genesis grant to the workspace context path", %{tmp_dir: tmp_dir} do
      members = install_workspace_facts(tmp_dir)
      workspace = workspace_dir(tmp_dir)

      # The SAME grant shape the dispatcher builds for a workspace run.
      workspace_opts = [
        write_roots: Enum.map(members, & &1.worktree) ++ [workspace],
        git_metadata_dir: grant_git_metadata_dirs(members, tmp_dir),
        workspace_write_paths: [workspace]
      ]

      profile = MacOS.generate_profile(workspace, workspace, workspace_opts)
      assert profile =~ ~s{(allow file-write* (subpath "#{workspace}"))}
      refute profile =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.data_dir()}"))}
      refute profile =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.config_dir()}"))}

      # An ORDINARY spec keeps its byte-identical config/data grant.
      ordinary = MacOS.generate_profile(workspace, workspace, [])
      assert ordinary =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.data_dir()}"))}
      assert ordinary =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.config_dir()}"))}
    end
  end

  describe "the None backend cannot enforce the worktree grant" do
    test "a workspace run emits the one-shot workspace notice", %{tmp_dir: tmp_dir} do
      use_backend(None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)
      install_workspace_facts(tmp_dir)

      log = capture_log(fn -> Sandbox.run(workspace_dir(tmp_dir), "true") end)

      assert log =~ "no OS-level sandbox"
      assert log =~ "member worktrees are writable but protected only by the tool layer"
      assert log =~ "as is the run's own VCT worktree directory"
    end

    test "an ordinary process emits NO read-only notice" do
      use_backend(None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)

      log = capture_log(fn -> Sandbox.run(System.tmp_dir!(), "true") end)

      assert log == ""
    end
  end
end
