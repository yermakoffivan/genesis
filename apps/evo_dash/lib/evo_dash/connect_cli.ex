defmodule EvoDash.ConnectCLI do
  @moduledoc """
  Provider-agnostic terminal entry point for connecting an LLM provider account.

  This module owns the provider registry, the shared dispatch (`run/1`, `run/2`, `main/1`), the usage text and the human-facing error rendering; each provider's commands live in its own module — `EvoDash.ConnectCLI.ChatGPT` for a ChatGPT subscription and `EvoDash.ConnectCLI.Claude` for a Claude subscription imported from the Claude Code CLI credential file.

  `genesis connect` alone lists the connectable providers with their one-line credential status and then prints the usage block; `genesis connect <provider>` with no command runs that provider's DEFAULT action, so a bare command is always the useful one.
  An unknown provider prints the usage and returns `{:error, {:unknown_provider, name}}`; `anthropic` is accepted as an alias for `claude`.

  Every provider module returns `:ok | {:error, reason}`, which is the ONE outcome shape the calling terminal entry points (`Mix.Tasks.Genesis.Connect`, the release launcher) render through `render_error/1`.
  """

  alias EvoDash.ConnectCLI.{ChatGPT, Claude}

  @providers [{"chatgpt", ChatGPT}, {"claude", Claude}]

  @aliases %{"anthropic" => "claude"}

  @usage """
  Usage: genesis connect                          List connectable providers and their credential status.
         genesis connect chatgpt [login|status|models|logout|import FILE] [--account NAME] [--port PORT]
         genesis connect claude [import|status]

  chatgpt  Sign in with ChatGPT (a ChatGPT subscription, SIWC). `login` is the default action.
  claude   Claude subscription, imported from the Claude Code CLI credential file;
           `anthropic` is accepted as an alias and `import` is the default action.
  Run `genesis connect <provider> help` for that provider's own options.
  """

  @doc "Runs the command and halts the VM with exit code 1 on error."
  def main(args) do
    case run(args) do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, "genesis connect: " <> render_error(reason))
        System.halt(1)
    end
  end

  @doc """
  Runs one `genesis connect [provider] [command] [options]` command and returns `:ok` or `{:error, reason}`.
  """
  @spec run([String.t()]) :: :ok | {:error, term()}
  def run(args), do: run(args, [])

  @doc """
  Runs the command with call-time options, which are handed to the provider module unchanged.

  `opts[:store]` replaces the ChatGPT credential store and `opts[:auth]` the module answering the
  Claude credential calls, so every command is drivable without a credential file or a network.
  """
  @spec run([String.t()], keyword()) :: :ok | {:error, term()}
  def run([], opts) do
    IO.puts("Connectable providers:")

    Enum.each(@providers, fn {name, module} ->
      IO.puts("  #{String.pad_trailing(name, 8)} #{module.status_line(opts)}")
    end)

    IO.puts("")
    usage()
  end

  def run([flag | _rest], _opts) when flag in ["help", "-h", "--help"], do: usage()

  def run([name | rest], opts) do
    case provider(name) do
      nil ->
        usage()
        {:error, {:unknown_provider, name}}

      module ->
        module.run(rest, opts)
    end
  end

  @doc "The provider module for a provider name or alias, else `nil`."
  @spec provider(String.t()) :: module() | nil
  def provider(name) do
    name = Map.get(@aliases, name, name)

    case List.keyfind(@providers, name, 0) do
      {_name, module} -> module
      nil -> nil
    end
  end

  @doc "Renders one error reason as human-facing text: the managed-file remedy when that is the cause, else `inspect/1`."
  @spec render_error(term()) :: String.t()
  def render_error({:managed_file_unwritable, _} = reason) do
    EvoGit.Auth.managed_file_unwritable_remedy(reason)
  end

  def render_error(reason), do: inspect(reason)

  @doc "Prints the shared usage block."
  @spec usage() :: :ok
  def usage do
    IO.puts(@usage)
    :ok
  end
end
