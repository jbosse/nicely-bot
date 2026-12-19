defmodule DiscordApi do
  def setup_commands() do
    DiscordApi.Commands.index()
    |> DiscordApi.Commands.Flip.setup()
    |> DiscordApi.Commands.Bankroll.setup()
    |> DiscordApi.Commands.Blackjack.setup()
  end
end

defmodule DiscordApi.Commands do
  require Logger

  alias NicelyBot.Discord.Rest

  def path() do
    "/applications/#{Application.fetch_env!(:nicely_bot, :discord_app_id)}/commands"
  end

  def index() do
    {:ok, commands} = Rest.request(:get, path())
    commands
  end

  def create(command) do
    Rest.request(:post, path(), command)
  end

  def update(id, command) do
    Rest.request(:patch, "#{path()}/#{id}", command) |> inspect() |> Logger.debug()
  end

  def delete(command) do
    Rest.request(:patch, path(), command)
  end

  def find_command(commands, name) do
    commands |> Enum.find(fn c -> c["name"] == name end)
  end

  def setup(commands, command) do
    case find_command(commands, command.name) do
      nil -> create(command)
      _ -> nil
    end

    commands
  end

  def remove(commands, command) do
    case find_command(commands, command.name) do
      %{"id" => id} -> update(id, command)
      nil -> nil
    end

    commands
  end
end
