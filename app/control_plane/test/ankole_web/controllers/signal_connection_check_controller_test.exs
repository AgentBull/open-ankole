defmodule AnkoleWeb.SignalConnectionCheckControllerTest do
  use AnkoleWeb.ConnCase, async: false

  import Ankole.AIGatewayCase, only: [start_upstream_server: 1]
  import Ankole.PrincipalsFixtures

  alias Ankole.AppConfigure.Cache
  alias Ankole.AppConfigure.Registry
  alias Ankole.Plugins.LarkAdapter.Config
  alias Ankole.Setup.Config, as: SetupConfig
  alias Ankole.SignalsGateway

  @chat_scopes ~w(im:message:send_as_bot im:message.p2p_msg:readonly im:message.group_at_msg:readonly im:chat:read)

  setup do
    allow_cache_database_access()
    Registry.clear_for_test()
    Cache.clear_for_test()
    {:ok, true} = SetupConfig.put_completed(true)
    :ok = SetupConfig.delete_bootstrap_activation_code()
    :ok
  end

  test "a check reads the saved credentials and the permissions for the saved group mode", %{
    conn: conn
  } do
    owner = self()

    provider(fn
      %{path: "open-apis/auth/v3/tenant_access_token/internal", body: body} ->
        send(owner, {:auth, body})
        token()

      %{path: "open-apis/bot/v3/info", headers: %{"authorization" => "Bearer tenant-fixture"}} ->
        bot(2)

      %{path: "open-apis/application/v6/scopes"} ->
        {:json, 200,
         %{
           "code" => 0,
           "data" => %{
             "scopes" =>
               Enum.map(@chat_scopes, &%{"scope_name" => &1, "grant_status" => 1}) ++
                 [%{"scope_name" => "im:message.group_msg", "grant_status" => 2}]
           }
         }}

      _other ->
        {:json, 404, %{"code" => 404}}
    end)

    %{principal: agent} = agent_fixture()
    put_binding(agent.uid, "observe_all")

    path = ~p"/api/v1/agents/#{agent.uid}/signal-bindings/lark-main/check-connection"
    assert conn |> post(path) |> json_response(401)

    checked = conn |> bearer_conn() |> post(path)

    assert json_response(checked, 200) == %{
             "bot_status" => "active",
             "bot_name" => "Research Bot",
             "bot_open_id" => "ou_fixture",
             "connection_status" => "disconnected",
             "missing_scopes" => ["im:message.group_msg"]
           }

    assert_receive {:auth, %{"app_id" => "cli_" <> _, "app_secret" => "private-fixture-secret"}}
    refute checked.resp_body =~ "private-fixture-secret"
    refute checked.resp_body =~ "tenant-fixture"

    {:ok, _binding} =
      SignalsGateway.update_binding(agent.uid, agent.uid, "lark-main", %{
        config: %{},
        group_message_mode: "addressed_only"
      })

    assert %{"missing_scopes" => []} =
             checked |> recycle_api() |> post(path) |> json_response(200)
  end

  test "a check reports when permissions are unavailable and when the app or rule is disabled", %{
    conn: conn
  } do
    activation = :atomics.new(1, [])
    :atomics.put(activation, 1, 2)

    provider(fn
      %{path: "open-apis/auth/v3/tenant_access_token/internal"} ->
        token()

      %{path: "open-apis/bot/v3/info"} ->
        bot(:atomics.get(activation, 1))

      %{path: "open-apis/application/v6/scopes"} ->
        {:json, 403, %{"code" => 99_991_672, "msg" => "private-fixture-secret"}}

      _other ->
        {:json, 404, %{"code" => 404}}
    end)

    %{principal: agent} = agent_fixture()
    put_binding(agent.uid, "addressed_only")

    path = ~p"/api/v1/agents/#{agent.uid}/signal-bindings/lark-main/check-connection"
    checked = conn |> bearer_conn() |> post(path)
    assert %{"bot_status" => "active", "missing_scopes" => nil} = json_response(checked, 200)
    refute checked.resp_body =~ "private-fixture-secret"

    :atomics.put(activation, 1, 1)
    assert {:ok, _binding} = SignalsGateway.disable_binding(agent.uid, "lark-main")

    assert %{
             "bot_status" => "disabled",
             "connection_status" => "binding_disabled",
             "missing_scopes" => nil
           } =
             checked |> recycle_api() |> post(path) |> json_response(200)
  end

  defp put_binding(agent_uid, mode) do
    {:ok, _binding} =
      SignalsGateway.put_binding(agent_uid, "lark", "lark-main", %{
        config: %{
          "appID" => "cli_#{System.unique_integer([:positive])}",
          "appSecret" => "private-fixture-secret",
          "domain" => "feishu"
        },
        group_message_mode: mode
      })
  end

  defp provider(handler) do
    url = start_upstream_server(handler)
    previous = Application.get_env(:ankole, Config, [])
    Application.put_env(:ankole, Config, Keyword.put(previous, :client_opts, base_url: url))
    on_exit(fn -> Application.put_env(:ankole, Config, previous) end)
  end

  defp token,
    do: {:json, 200, %{"code" => 0, "tenant_access_token" => "tenant-fixture", "expire" => 7200}}

  defp bot(status) do
    {:json, 200,
     %{
       "code" => 0,
       "bot" => %{
         "activate_status" => status,
         "app_name" => "Research Bot",
         "open_id" => "ou_fixture"
       }
     }}
  end
end
