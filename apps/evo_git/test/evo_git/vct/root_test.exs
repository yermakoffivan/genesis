defmodule EvoGit.VCT.RootTest do
  @moduledoc """
  Exercises `EvoGit.VCT.Root` — the VCT root REPOSITORY (`<data_dir>/vct`) and
  its root `.gitignore`.

  Every step is BEST EFFORT: `ensure/1` always answers `:ok`, never raises, and
  logs at most one warning, so a broken `.git` or an uncreatable directory can
  never fail boot. The link table stays authoritative and the root repository is
  only its derived mirror.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT.Root

  @moduletag :tmp_dir

  @required_entries [
    "# link targets are machine-local; only CONTEXT.md files are tracked",
    "projects/",
    "genesis-source",
    "workspaces/*/*",
    "*.tmp",
    "*.tmp.*",
    ".genesis/"
  ]

  defp gitignore(dir), do: Path.join(dir, ".gitignore")

  defp lines(path), do: path |> File.read!() |> String.split("\n")

  # `with_log/2` captures GLOBALLY, so every warning assertion is scoped to the
  # exact artefact under test: a warning counts only when its own line names
  # BOTH the message and the path this test created.
  defp warning_count(log, message, path) do
    log
    |> String.split("\n")
    |> Enum.count(&(String.contains?(&1, message) and String.contains?(&1, path)))
  end

  describe "ensure/1 — root repository" do
    test "a VCT stack start creates the root directory with a repository and .gitignore",
         %{tmp_dir: tmp_dir} do
      stack = start_stack(tmp_dir)
      root = stack.vct_dir

      assert root == Path.join(stack.data_dir, "vct")
      assert File.dir?(root)
      assert File.dir?(Path.join(root, ".git"))
      assert File.regular?(gitignore(root))
    end

    test "a bare directory gets a git repository and the .gitignore", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")

      refute File.exists?(root)
      assert Root.ensure(root) == :ok

      assert File.dir?(root)
      assert File.dir?(Path.join(root, ".git"))
      assert File.regular?(gitignore(root))
    end

    test "is idempotent — a second call is :ok", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")

      assert Root.ensure(root) == :ok
      assert Root.ensure(root) == :ok

      assert File.dir?(Path.join(root, ".git"))
    end

    test "an existing repository is REUSED, never re-initialized", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      assert Root.ensure(root) == :ok

      sentinel = Path.join([root, ".git", "EVOGIT_SENTINEL"])
      File.write!(sentinel, "keep me")

      assert Root.ensure(root) == :ok

      assert File.read!(sentinel) == "keep me"
    end

    test "a .git GITFILE (a regular file) is accepted silently", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      File.mkdir_p!(root)
      File.write!(Path.join(root, ".git"), "gitdir: elsewhere\n")

      {result, log} = with_log(fn -> Root.ensure(root) end)

      assert result == :ok
      refute log =~ Path.join(root, ".git")
    end

    test "a .git SYMLINK logs ONE warning and still returns :ok", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      File.mkdir_p!(root)

      elsewhere = Path.join(tmp_dir, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.ln_s!(elsewhere, Path.join(root, ".git"))

      {result, log} = with_log(fn -> Root.ensure(root) end)

      assert result == :ok
      assert warning_count(log, "VCT: ignoring broken", Path.join(root, ".git")) == 1
    end

    test "an UNCREATABLE root logs ONE warning and returns :ok", %{tmp_dir: tmp_dir} do
      parent = Path.join(tmp_dir, "blocked")
      File.write!(parent, "")

      missing = Path.join(parent, "vct")
      {result, log} = with_log(fn -> Root.ensure(missing) end)

      assert result == :ok
      assert warning_count(log, "VCT: cannot create root directory", missing) == 1
      refute File.exists?(Path.join(parent, "vct"))
    end
  end

  describe "ensure/1 — root .gitignore" do
    test "lists every required entry EXACTLY once", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      assert Root.ensure(root) == :ok

      lines = lines(gitignore(root))

      for entry <- @required_entries do
        assert Enum.count(lines, &(&1 == entry)) == 1, "expected one #{inspect(entry)} line"
      end
    end

    test "a pre-existing user line survives and nothing is duplicated", %{tmp_dir: tmp_dir} do
      data_dir = Path.join(tmp_dir, "data")
      root = Path.join(data_dir, "vct")

      assert Root.ensure(root) == :ok
      File.write!(gitignore(root), "# my own line\n" <> File.read!(gitignore(root)))
      before = File.read!(gitignore(root))

      assert Root.ensure(root) == :ok
      assert File.read!(gitignore(root)) == before

      # A second stack start over the SAME data dir runs `Root.ensure/1` again
      # through `EvoGit.VCT.init/1`.
      stack = start_stack(tmp_dir, data_dir: data_dir)
      assert stack.vct_dir == root

      content = File.read!(gitignore(root))
      assert String.starts_with?(content, "# my own line\n")

      lines = String.split(content, "\n")

      for entry <- @required_entries do
        assert Enum.count(lines, &(&1 == entry)) == 1, "expected one #{inspect(entry)} line"
      end
    end

    test "the workspace CONTEXT.md NEGATION comes after the ignore rule it overrides",
         %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      assert Root.ensure(root) == :ok

      lines = lines(gitignore(root))
      ignore_index = Enum.find_index(lines, &(&1 == "workspaces/*/*"))
      negation_index = Enum.find_index(lines, &(&1 == "!workspaces/*/CONTEXT.md"))

      assert is_integer(ignore_index), "expected a `workspaces/*/*` line"
      assert is_integer(negation_index), "expected a `!workspaces/*/CONTEXT.md` line"
      assert negation_index > ignore_index
    end

    test "an existing user .gitignore is preserved verbatim and only missing entries are appended IN ORDER",
         %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      File.mkdir_p!(root)

      # `projects/` is already there, so only the OTHER entries are appended.
      user = "# my own line\n*.log\nprojects/\n"
      File.write!(gitignore(root), user)

      assert Root.ensure_gitignore(root) == :ok

      content = File.read!(gitignore(root))
      assert String.starts_with?(content, user)

      # The user's own lines stay at the TOP, unchanged and in order.
      user_lines = user |> String.split("\n") |> Enum.drop(-1)
      lines = String.split(content, "\n")
      assert Enum.take(lines, length(user_lines)) == user_lines

      appended = Enum.drop(lines, length(user_lines))

      assert appended == [
               "# link targets are machine-local; only CONTEXT.md files are tracked",
               "genesis-source",
               "workspaces/*/*",
               "!workspaces/*/CONTEXT.md",
               "*.tmp",
               "*.tmp.*",
               ".genesis/",
               ""
             ]

      # Idempotent: a second pass leaves the file byte-identical.
      assert Root.ensure_gitignore(root) == :ok
      assert File.read!(gitignore(root)) == content
    end

    test "a fresh root ignores .genesis/ from ensure/1 and a second pass appends nothing",
         %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")

      assert Root.ensure(root) == :ok

      content = File.read!(gitignore(root))
      lines = String.split(content, "\n")
      assert Enum.count(lines, &(&1 == ".genesis/")) == 1

      assert Enum.find_index(lines, &(&1 == ".genesis/")) >
               Enum.find_index(lines, &(&1 == "*.tmp.*"))

      # Idempotent: nothing is appended a second time.
      assert Root.ensure(root) == :ok
      assert File.read!(gitignore(root)) == content
    end

    test "a hand-written .genesis/ line is preserved byte-for-byte and never duplicated",
         %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      File.mkdir_p!(root)

      user = "# my own line\n.genesis/\n"
      File.write!(gitignore(root), user)

      assert Root.ensure_gitignore(root) == :ok

      content = File.read!(gitignore(root))
      assert String.starts_with?(content, user)
      assert Enum.count(String.split(content, "\n"), &(&1 == ".genesis/")) == 1

      # A second pass leaves the file byte-identical.
      assert Root.ensure_gitignore(root) == :ok
      assert File.read!(gitignore(root)) == content
    end

    test "a user .gitignore without a trailing newline never gains a joined line",
         %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "vct")
      File.mkdir_p!(root)
      File.write!(gitignore(root), "*.log")

      assert Root.ensure_gitignore(root) == :ok

      lines = lines(gitignore(root))
      assert hd(lines) == "*.log"

      for entry <- @required_entries do
        assert Enum.count(lines, &(&1 == entry)) == 1, "expected one #{inspect(entry)} line"
      end

      assert Enum.count(lines, &(&1 == "!workspaces/*/CONTEXT.md")) == 1
    end
  end
end
