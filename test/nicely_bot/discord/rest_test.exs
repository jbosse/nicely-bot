defmodule NicelyBot.Discord.RestTest do
  use ExUnit.Case, async: false

  alias NicelyBot.Discord.Rest

  defmodule FakeDiscord do
    @moduledoc false
    import Plug.Conn

    def init(relay), do: relay

    def call(conn, test_pid) do
      {:ok, body, conn} = read_body(conn)
      send(test_pid, {:request, self(), conn.method, conn.request_path, conn.req_headers, body})

      receive do
        {:respond, status, headers, resp_body} ->
          headers
          |> Enum.reduce(conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)
          |> send_resp(status, resp_body)
      after
        1_000 -> send_resp(conn, 500, "no response queued")
      end
    end
  end

  setup do
    test_pid = self()
    relay = spawn_link(fn -> relay(test_pid, :queue.new()) end)

    server =
      start_supervised!(
        {Bandit, plug: {FakeDiscord, relay}, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    Application.put_env(:nicely_bot, :discord_api_url, "http://localhost:#{port}")
    on_exit(fn -> Application.delete_env(:nicely_bot, :discord_api_url) end)

    %{relay: relay}
  end

  # Forwards requests to the test process and hands queued responses to the plug.
  defp relay(test_pid, responses) do
    receive do
      {:queue, response} ->
        relay(test_pid, :queue.in(response, responses))

      {:request, plug_pid, method, path, headers, body} ->
        send(test_pid, {:request, method, path, headers, body})

        case :queue.out(responses) do
          {{:value, response}, rest} ->
            send(plug_pid, response)
            relay(test_pid, rest)

          {:empty, rest} ->
            relay(test_pid, rest)
        end
    end
  end

  defp respond(relay, status, body, headers \\ []) do
    send(relay, {:queue, {:respond, status, headers, body}})
  end

  describe "create_interaction_response/3" do
    test "posts the JSON payload with the bot token and returns :ok", %{relay: relay} do
      respond(relay, 204, "")

      assert :ok = Rest.create_interaction_response(123, "tok", %{type: 6})

      assert_receive {:request, "POST", "/interactions/123/tok/callback", headers, body}
      assert {"authorization", "Bot testtoken"} in headers
      assert {"content-type", "application/json"} in headers
      assert Jason.decode!(body) == %{"type" => 6}
    end

    test "returns the status and decoded body on an API error", %{relay: relay} do
      respond(relay, 404, ~s({"message":"Unknown interaction","code":10062}))

      assert {:error, %{status: 404, body: %{"code" => 10_062}}} =
               Rest.create_interaction_response(123, "tok", %{type: 6})
    end
  end

  describe "original interaction response" do
    test "get returns the message id as an integer", %{relay: relay} do
      respond(relay, 200, ~s({"id":"846410019620257853","content":"hi"}))

      assert {:ok, %{id: 846_410_019_620_257_853, body: %{"content" => "hi"}}} =
               Rest.get_original_interaction_response("app", "tok")

      assert_receive {:request, "GET", "/webhooks/app/tok/messages/@original", _, ""}
    end

    test "modify patches the message", %{relay: relay} do
      respond(relay, 200, ~s({"id":"1"}))

      assert {:ok, %{id: 1}} =
               Rest.modify_original_interaction_response("app", "tok", %{embeds: []})

      assert_receive {:request, "PATCH", "/webhooks/app/tok/messages/@original", _, body}
      assert Jason.decode!(body) == %{"embeds" => []}
    end
  end

  describe "create_message!/2" do
    test "returns the created message", %{relay: relay} do
      respond(relay, 200, ~s({"id":"42"}))

      assert %{id: 42} = Rest.create_message!(7, %{content: "gif"})
      assert_receive {:request, "POST", "/channels/7/messages", _, _}
    end

    test "raises when Discord rejects the request", %{relay: relay} do
      respond(relay, 403, ~s({"message":"Missing Access"}))

      assert_raise RuntimeError, ~r/403/, fn -> Rest.create_message!(7, %{content: "gif"}) end
    end
  end

  describe "rate limits" do
    test "retries after the wait Discord asks for", %{relay: relay} do
      respond(relay, 429, ~s({"retry_after":0.01,"global":false}))
      respond(relay, 200, ~s([{"name":"flip"}]))

      assert {:ok, [%{"name" => "flip"}]} = Rest.request(:get, "/applications/1/commands")

      assert_receive {:request, "GET", "/applications/1/commands", _, _}
      assert_receive {:request, "GET", "/applications/1/commands", _, _}
    end

    test "gives up once the retries are used", %{relay: relay} do
      respond(relay, 429, ~s({"retry_after":0.01}))

      assert {:error, %{status: 429}} = Rest.request(:get, "/applications/1/commands", nil, 0)
    end
  end
end
