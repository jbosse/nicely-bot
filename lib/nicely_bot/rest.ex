defmodule NicelyBot.Discord.Rest do
  @moduledoc """
  Minimal Discord REST client built on Finch.

  Only the endpoints the bot uses are implemented. Requests are sent through
  the `NicelyBot.Finch` pool, authenticated with the bot token, and retried
  when Discord answers with a rate limit (HTTP 429).
  """

  require Logger

  @default_base_url "https://discord.com/api/v10"
  @max_retries 3
  @max_retry_wait_ms 10_000

  @type error :: %{status: pos_integer(), body: term()} | Exception.t()

  @doc "Sends a message to a channel. Raises if Discord rejects the request."
  def create_message!(channel_id, data) do
    case request(:post, "/channels/#{channel_id}/messages", data) do
      {:ok, body} -> message(body)
      {:error, error} -> raise "Discord create_message failed: #{inspect(error)}"
    end
  end

  @doc "Responds to an interaction."
  @spec create_interaction_response(term(), String.t(), map()) :: :ok | {:error, error()}
  def create_interaction_response(interaction_id, token, data) do
    with {:ok, _body} <- request(:post, "/interactions/#{interaction_id}/#{token}/callback", data) do
      :ok
    end
  end

  @doc "Fetches the initial response message of an interaction."
  def get_original_interaction_response(application_id, token) do
    with {:ok, body} <- request(:get, original_response_path(application_id, token)) do
      {:ok, message(body)}
    end
  end

  @doc "Edits the initial response message of an interaction."
  def modify_original_interaction_response(application_id, token, data) do
    with {:ok, body} <- request(:patch, original_response_path(application_id, token), data) do
      {:ok, message(body)}
    end
  end

  @doc """
  Performs a request against the Discord API.

  `path` is relative to the API base URL. `data`, when given, is JSON encoded.
  Returns `{:ok, decoded_body}` for 2xx responses (`nil` for an empty body).
  """
  @spec request(atom(), String.t(), term(), non_neg_integer()) ::
          {:ok, term()} | {:error, error()}
  def request(method, path, data \\ nil, retries \\ @max_retries) do
    body = if is_nil(data), do: nil, else: Jason.encode!(data)

    method
    |> Finch.build(base_url() <> path, headers(), body)
    |> Finch.request(NicelyBot.Finch)
    |> case do
      {:ok, %Finch.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, decode(body)}

      {:ok, %Finch.Response{status: 429} = response} when retries > 0 ->
        wait = retry_after_ms(response)
        Logger.warning("Discord rate limit hit on #{route(path)}, retrying in #{wait}ms")
        Process.sleep(wait)
        request(method, path, data, retries - 1)

      {:ok, %Finch.Response{status: status, body: body}} ->
        {:error, %{status: status, body: decode(body)}}

      {:error, exception} ->
        {:error, exception}
    end
  end

  defp original_response_path(application_id, token) do
    "/webhooks/#{application_id}/#{token}/messages/@original"
  end

  defp base_url do
    Application.get_env(:nicely_bot, :discord_api_url, @default_base_url)
  end

  defp headers do
    [
      {"authorization", "Bot #{Application.fetch_env!(:nicely_bot, :crux_gateway_token)}"},
      {"content-type", "application/json"},
      {"accept", "application/json"},
      {"user-agent", "DiscordBot (NicelyBot, #{Application.spec(:nicely_bot, :vsn)})"}
    ]
  end

  defp decode(""), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _} -> body
    end
  end

  # Message ids are returned as integers, which is how the gateway delivers them.
  defp message(%{"id" => id} = body), do: %{id: String.to_integer(id), body: body}

  # Discord sends the wait in seconds, both as a header and in the JSON body.
  defp retry_after_ms(%Finch.Response{headers: headers, body: body}) do
    seconds =
      with nil <- body_retry_after(body),
           nil <- header_retry_after(headers) do
        1
      end

    (seconds * 1000) |> ceil() |> max(0) |> min(@max_retry_wait_ms)
  end

  defp body_retry_after(body) do
    case decode(body) do
      %{"retry_after" => seconds} when is_number(seconds) -> seconds
      _ -> nil
    end
  end

  defp header_retry_after(headers) do
    with {_, value} <- List.keyfind(headers, "retry-after", 0),
         {seconds, _} <- Float.parse(value) do
      seconds
    else
      _ -> nil
    end
  end

  # Interaction and webhook paths contain tokens; keep them out of the logs.
  defp route(path), do: path |> String.split("/") |> Enum.take(2) |> Enum.join("/")
end
