defmodule EvoGit.Sandbox.VirtualNodeTest do
  # `async: false` is REQUIRED: this module mutates BEAM-global state — the
  # call-time seams `:evo_git, :sandbox_backend_override` /
  # `:evo_git, :sandbox_mode_override` (observed by every concurrently running
  # sandbox dispatch) plus the once-per-BEAM latches
  # `{EvoGit.Sandbox, :unisolated_warning_emitted}` and
  # `{EvoGit.Sandbox.None, :read_only_cwd_notice_emitted}`.
  #
  # The subject is the DISPATCH layer: a process marked
  # `Process.get(:virtual_node) == true` (a VCT virtual node — a real directory
  # whose entries are symlinks to the linked member projects) must get every
  # sandboxed command narrowed to a READ-ONLY policy, while an ordinary process
  # sees no change at all. The renderer side of that policy is pinned per
  # backend in `linux_test.exs` / `bwrap_test.exs` / `macos_test.exs` /
  # `spec_test.exs` / `none_test.exs`.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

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

    # The virtual-node marker is per-PROCESS; each test gets a fresh process, so
    # clearing it here (rather than in `on_exit`, which runs elsewhere) is enough.
    Process.delete(:virtual_node)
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

  # `path`, or anything UNDER it (prefix-safe: `/tmpfoo` is NOT under `/tmp`).
  defp under?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  describe "run/4 — virtual-node threading" do
    test "an ordinary process still gets the 4-arity backend call (no extra keys)" do
      use_backend(RecordingBackend)

      assert {"", 0} = Sandbox.run(System.tmp_dir!(), "/usr/bin/env", ["true"])
      assert_received {:backend_run, 4, [cwd, _executable, ["true"], nil]}
      assert cwd == System.tmp_dir!()
      refute_received {:backend_run, 5, _args, _opts}
    end

    test "a virtual node reaches the OPTIONAL run/5 with the read-only spec inputs" do
      use_backend(RecordingBackend)
      Process.put(:virtual_node, true)

      assert {"", 0} = Sandbox.run(System.tmp_dir!(), "/usr/bin/env")
      assert_received {:backend_run, 5, [cwd, _executable, [], nil], opts}
      assert cwd == System.tmp_dir!()
      # `read_only_cwd: true` ⇒ `write_roots: []` in the spec, so neither the
      # node nor a linked member (a symlink inside it) is writable through it;
      # `git_metadata_dir: nil` removes the git metadata write grant.
      assert opts == [read_only_cwd: true, git_metadata_dir: nil]
      refute Keyword.has_key?(opts, :write_roots)
      refute_received {:backend_run, 4, _args}
    end

    test "a backend without run/5 is still called through run/4" do
      use_backend(Run4OnlyBackend)
      Process.put(:virtual_node, true)

      assert {"", 0} = Sandbox.run(System.tmp_dir!(), "/usr/bin/env")
      assert_received {:backend_run, 4, [cwd, _executable, [], nil]}
      assert cwd == System.tmp_dir!()
    end
  end

  describe "run_with_partial/7 — virtual-node threading" do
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

    test "a virtual node forces the read-only spec inputs OVER caller values" do
      use_backend(RecordingBackend)
      Process.put(:virtual_node, true)

      # A caller that (wrongly) asks for a writable node must NOT win: the
      # read-only requirement is an invariant, not a default.
      opts = [
        execution_id: "proc-1",
        write_roots: ["/would/be/writable"],
        read_only_cwd: false,
        git_metadata_dir: "/would/be/writable/.git"
      ]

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

      assert_received {:backend_partial, 7, _args, narrowed}
      assert narrowed[:read_only_cwd] == true
      assert Keyword.has_key?(narrowed, :git_metadata_dir)
      assert narrowed[:git_metadata_dir] == nil
      refute Keyword.has_key?(narrowed, :write_roots)
      # Observability keys are preserved untouched.
      assert narrowed[:execution_id] == "proc-1"
    end
  end

  describe "the narrowed spec inputs render read-only in every backend" do
    @describetag :tmp_dir

    test "no writable root for the node and no writable git metadata", %{tmp_dir: node} do
      use_backend(RecordingBackend)
      Process.put(:virtual_node, true)

      assert {:ok, "", 0} = Sandbox.run_with_partial(node, "/usr/bin/env", [], node, 5_000)
      assert_received {:backend_partial, 7, _args, narrowed}

      # Linux (systemd-run): no ReadWritePaths entry for the node or its .git,
      # while the node stays the working directory.
      linux = Linux.args(node, "bash", ["-c", "true"], node, narrowed)
      writable = systemd_read_write_paths(linux)

      refute Enum.any?(writable, &under?(&1, node)),
             "expected no writable path inside the node, got: #{inspect(writable)}"

      assert "WorkingDirectory=#{node}" in linux
      # The narrowing is what removed the grant: the same call WITHOUT it pins
      # `<repo_root>/.git` as writable.
      default_linux = Linux.args(node, "bash", ["-c", "true"], node, [])
      assert Path.join(node, ".git") in systemd_read_write_paths(default_linux)

      # bwrap: no `--bind-try <node> <node>` (nor anything under it) while the
      # read-only root bind and the chdir stay.
      bwrap = Bwrap.args(node, "bash", ["-c", "true"], node, narrowed)

      binds =
        bwrap
        |> Enum.chunk_every(3, 1, :discard)
        |> Enum.flat_map(fn
          ["--bind-try", path, _same] -> [path]
          _other -> []
        end)

      refute Enum.any?(binds, &under?(&1, node)),
             "expected no writable bind inside the node, got: #{inspect(binds)}"

      assert bwrap
             |> Enum.chunk_every(3, 1, :discard)
             |> Enum.any?(&match?(["--ro-bind", "/", "/"], &1))

      assert bwrap
             |> Enum.chunk_every(2, 1, :discard)
             |> Enum.member?(["--chdir", node])

      # macOS (Seatbelt): no write allow for the node OR its git metadata, while
      # reads stay allowed.
      profile = MacOS.generate_profile(node, node, narrowed)
      refute profile =~ ~s{(allow file-write* (subpath "#{node}"))}
      assert profile =~ ~s{(allow file-read* (subpath "#{node}"))}

      refute profile =~ ~s{(allow file-write* (subpath "#{Path.join(node, ".git")}"))}

      # The narrowing is what removed the git metadata write rule.
      assert MacOS.generate_profile(node, node) =~
               ~s{(allow file-write* (subpath "#{Path.join(node, ".git")}"))}
    end
  end

  describe "the None backend cannot enforce a read-only cwd" do
    test "a virtual node emits the one-shot read-only notice" do
      use_backend(None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)
      Process.put(:virtual_node, true)

      log = capture_log(fn -> Sandbox.run(System.tmp_dir!(), "true") end)

      assert log =~ "read-only working directory"
      assert log =~ "tool-enforced only"
    end

    test "an ordinary process emits NO read-only notice" do
      use_backend(None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)

      log = capture_log(fn -> Sandbox.run(System.tmp_dir!(), "true") end)

      assert log == ""
    end
  end
end
