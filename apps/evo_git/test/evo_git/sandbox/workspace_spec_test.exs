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
  # member WORKTREE as a write root and each member's git metadata dir in the
  # LIST, while its read-only VIEW directory is never granted. An ordinary
  # process keeps the byte-identical pre-workspace dispatch. This replaces the
  # retired read-only virtual-node pins (`sandbox/virtual_node_test.exs`).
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
    Process.delete(:genesis_repo_root)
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

  defp view_dir(tmp_dir), do: Path.join(tmp_dir, "view")

  # The VCT root repository a workspace run's framework root points at
  # (`:genesis_repo_root`); its `.git` must stay writable for the workspace's own
  # CONTEXT.md commit.
  defp vct_root(tmp_dir), do: Path.join(tmp_dir, "vct")

  defp context_root(tmp_dir), do: Path.join([vct_root(tmp_dir), "workspaces", "demo"])

  # Installs the sandbox facts a workspace run carries on its process
  # dictionary: the canonical `[%{id, path, worktree}]` carrier, the workspace
  # CONTEXT.md anchor and the VCT root as the framework root.
  defp install_workspace_facts(tmp_dir) do
    members = workspace_members(tmp_dir)
    Process.put(:workspace_members, members)
    Process.put(:workspace_context_root, context_root(tmp_dir))
    Process.put(:genesis_repo_root, vct_root(tmp_dir))
    members
  end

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

    test "a workspace run reaches the OPTIONAL run/5 with the member worktree grant", %{
      tmp_dir: tmp_dir
    } do
      use_backend(RecordingBackend)
      members = install_workspace_facts(tmp_dir)

      view = view_dir(tmp_dir)

      assert {"", 0} = Sandbox.run(view, "/usr/bin/env", [])
      assert_received {:backend_run, 5, [cwd, _executable, [], nil], opts}
      assert cwd == view

      member_worktrees = Enum.map(members, & &1.worktree)
      # ONE write root per member worktree, in member order.
      assert opts[:write_roots] == member_worktrees

      # The view directory is NOT a write root.
      refute view in opts[:write_roots]

      # EVERY member's git metadata dir rides the LIST, plus the VCT root
      # repository's own metadata dir (the workspace CONTEXT.md commit runs git
      # there).
      assert opts[:git_metadata_dir] == grant_git_metadata_dirs(members, tmp_dir)
      refute Keyword.has_key?(opts, :read_only_cwd)
      refute_received {:backend_run, 4, _args}
    end

    test "a member with no worktree grants nothing (an ordinary 4-arity call)", %{
      tmp_dir: tmp_dir
    } do
      use_backend(RecordingBackend)

      Process.put(:workspace_members, [
        %{id: "alpha", path: Path.join(tmp_dir, "repos/alpha"), worktree: nil}
      ])

      assert {"", 0} = Sandbox.run(view_dir(tmp_dir), "/usr/bin/env")
      assert_received {:backend_run, 4, _args}
      refute_received {:backend_run, 5, _args, _opts}
    end

    test "a backend without run/5 is still called through run/4", %{tmp_dir: tmp_dir} do
      use_backend(Run4OnlyBackend)
      install_workspace_facts(tmp_dir)

      assert {"", 0} = Sandbox.run(view_dir(tmp_dir), "/usr/bin/env")
      assert_received {:backend_run, 4, [cwd, _executable, [], nil]}
      assert cwd == view_dir(tmp_dir)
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

    test "a workspace run REPLACES caller write roots with the member grant", %{tmp_dir: tmp_dir} do
      use_backend(RecordingBackend)
      members = install_workspace_facts(tmp_dir)

      # A caller that asks for its own write root must NOT win: the member
      # worktrees are what the workspace run means.
      opts = [execution_id: "proc-1", write_roots: ["/would/be/writable"]]

      assert {:ok, "", 0} =
               Sandbox.run_with_partial(
                 view_dir(tmp_dir),
                 "/usr/bin/env",
                 [],
                 nil,
                 5_000,
                 nil,
                 opts
               )

      assert_received {:backend_partial, 7, _args, narrowed}
      assert narrowed[:write_roots] == Enum.map(members, & &1.worktree)
      assert narrowed[:git_metadata_dir] == grant_git_metadata_dirs(members, tmp_dir)
      # The macOS narrowing rides every grant: the workspace's OWN context path,
      # never the whole data dir.
      assert narrowed[:workspace_write_paths] == [context_root(tmp_dir)]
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

  describe "the member grant renders writable in every backend" do
    @describetag :tmp_dir

    test "each member worktree is writable and the view dir is not", %{tmp_dir: tmp_dir} do
      use_backend(RecordingBackend)
      members = install_workspace_facts(tmp_dir)

      view = view_dir(tmp_dir)

      assert {:ok, "", 0} = Sandbox.run_with_partial(view, "/usr/bin/env", [], view, 5_000)
      assert_received {:backend_partial, 7, _args, narrowed}

      member_worktrees = Enum.map(members, & &1.worktree)
      vct_git_dir = Path.join(vct_root(tmp_dir), ".git")

      # Linux (systemd-run): ONE ReadWritePaths entry per member worktree, plus
      # the VCT root repository's metadata dir, and none for the read-only view
      # directory. The view stays the cwd.
      linux = Linux.args(view, "bash", ["-c", "true"], view, narrowed)
      writable = systemd_read_write_paths(linux)
      assert Enum.all?(member_worktrees, &(&1 in writable))
      assert vct_git_dir in writable
      refute view in writable
      assert "WorkingDirectory=#{view}" in linux

      # bwrap: one writable bind per member worktree (plus the VCT root's git
      # metadata), none for the view dir, while the read-only root bind and the
      # chdir stay.
      bwrap = Bwrap.args(view, "bash", ["-c", "true"], view, narrowed)
      binds = bwrap_writable_binds(bwrap)
      assert Enum.all?(member_worktrees, &(&1 in binds))
      assert vct_git_dir in binds
      refute view in binds

      assert bwrap
             |> Enum.chunk_every(3, 1, :discard)
             |> Enum.any?(&match?(["--ro-bind", "/", "/"], &1))

      assert bwrap
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.member?(["--chdir", view])

      # macOS (Seatbelt): a file-write allow for every member worktree and the
      # VCT root's git metadata, none for the view dir, which keeps its
      # read-only allow.
      profile = MacOS.generate_profile(view, view, narrowed)
      assert Enum.all?(member_worktrees, &(profile =~ ~s{(allow file-write* (subpath "#{&1}"))}))
      assert profile =~ ~s{(allow file-write* (subpath "#{vct_git_dir}"))}
      refute profile =~ ~s{(allow file-write* (subpath "#{view}"))}
      assert profile =~ ~s{(allow file-read* (subpath "#{view}"))}
    end

    test "macOS narrows the genesis grant to the workspace context path", %{tmp_dir: tmp_dir} do
      install_workspace_facts(tmp_dir)
      view = view_dir(tmp_dir)

      # The SAME grant shape the dispatcher builds for a workspace run.
      workspace_opts = [
        write_roots: Enum.map(workspace_members(tmp_dir), & &1.worktree),
        git_metadata_dir: grant_git_metadata_dirs(workspace_members(tmp_dir), tmp_dir),
        workspace_write_paths: [context_root(tmp_dir)]
      ]

      profile = MacOS.generate_profile(view, view, workspace_opts)
      assert profile =~ ~s{(allow file-write* (subpath "#{context_root(tmp_dir)}"))}
      refute profile =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.data_dir()}"))}
      refute profile =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.config_dir()}"))}

      # An ORDINARY spec keeps its byte-identical config/data grant.
      ordinary = MacOS.generate_profile(view, view, [])
      assert ordinary =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.data_dir()}"))}
      assert ordinary =~ ~s{(allow file-write* (subpath "#{EvoGit.Platform.config_dir()}"))}
    end
  end

  describe "the None backend cannot enforce the member grant" do
    test "a workspace run emits the one-shot workspace notice", %{tmp_dir: tmp_dir} do
      use_backend(None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)
      Process.put(:workspace_members, workspace_members(tmp_dir))

      log = capture_log(fn -> Sandbox.run(view_dir(tmp_dir), "true") end)

      assert log =~ "no OS-level sandbox"
      assert log =~ "member worktrees are writable but protected only by the tool layer"
    end

    test "an ordinary process emits NO read-only notice" do
      use_backend(None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)

      log = capture_log(fn -> Sandbox.run(System.tmp_dir!(), "true") end)

      assert log == ""
    end
  end
end
