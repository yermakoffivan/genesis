defmodule Mix.Tasks.Genesis.Connect do
  use Mix.Task

  @shortdoc "Connect an LLM provider account"
  @requirements ["compile"]

  @impl Mix.Task
  def run(args) do
    case EvoDash.ConnectCLI.run(args) do
      :ok ->
        :ok

      {:error, reason} ->
        Mix.raise("genesis connect: " <> EvoDash.ConnectCLI.render_error(reason))
    end
  end
end
