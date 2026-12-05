unless Code.ensure_loaded?(WeComOpenAPI.FakeWsServer) do
  Code.require_file("../../../../libs/wecom_openapi/test/support/fake_ws_server.ex", __DIR__)
end

defmodule Ankole.WeComBotTestServer do
  @moduledoc false

  import Ankole.Eventually, only: [eventually: 1]
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Ankole.Plugins.WeComAdapter.{Config, ConnectionOwner}
  alias WeComOpenAPI.Bot.{Client, Dispatcher}
  alias WeComOpenAPI.{Error, FakeWsServer}

  def start(config, respond) do
    parent = self()

    relay =
      spawn_link(fn ->
        receive do
          {:server, server} -> relay(server, parent, respond)
        end
      end)

    {server, port} = FakeWsServer.start(relay)
    send(relay, {:server, server})
    on_exit(fn -> send(server, :close) end)

    client =
      start_supervised!(
        {Client,
         name: ConnectionOwner.client_name(Config.connection_key(config)),
         bot_id: config["botId"],
         secret: config["secret"],
         dispatcher: Dispatcher.new(),
         ws_url: "ws://127.0.0.1:#{port}/",
         auto_reconnect: false}
      )

    assert eventually(fn -> Client.status(client) == :connected end)
    client
  end

  defp relay(server, parent, respond) do
    receive do
      {:client_frame, %{"cmd" => cmd, "headers" => %{"req_id" => req_id}, "body" => body}} ->
        ack =
          if cmd == "aibot_subscribe" do
            %{"errcode" => 0}
          else
            send(parent, {:bot_frame, cmd, req_id, body})

            case respond.(cmd, req_id, body) do
              {:ok, ack} ->
                ack

              {:error, %Error{code: code, message: message}} ->
                %{"errcode" => code, "errmsg" => message}
            end
          end

        send(server, {:push, Map.put(ack, "headers", %{"req_id" => req_id})})
        relay(server, parent, respond)

      {:ws_closed, ^server} ->
        :ok

      {:ws_upgraded, ^server} ->
        relay(server, parent, respond)
    end
  end
end
