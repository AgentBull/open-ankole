defmodule SlackOpenAPITest do
  use ExUnit.Case, async: true

  alias SlackOpenAPI.{Client, Error, Pagination}
  alias SlackOpenAPI.SocketMode.Client, as: SocketClient
  alias SlackOpenAPI.SocketMode.Dispatcher

  defmodule StreamHaltAdapter do
    @moduledoc false

    def run(request) do
      {chunks, counter} = Process.get({__MODULE__, :spec})
      response = Req.Response.new(status: 200)

      Enum.reduce_while(chunks, {request, response}, fn chunk, acc ->
        :counters.add(counter, 1, 1)
        request.into.({:data, chunk}, acc)
      end)
    end
  end

  setup do
    client =
      Client.new(
        bot_token: "xoxb-test",
        app_token: "xapp-test",
        base_url: "https://slack.test/api",
        req_options: [plug: {Req.Test, __MODULE__}]
      )

    %{client: client}
  end

  test "client redacts tokens and resolves closures", %{client: client} do
    assert Client.bot_token(client) == "xoxb-test"
    assert Client.app_token(client) == "xapp-test"
    refute inspect(client) =~ "xoxb-test"
    refute inspect(client) =~ "xapp-test"
  end

  test "JSON request sends bot bearer token and normalizes success", %{client: client} do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/api/chat.postMessage"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xoxb-test"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Torque.decode!(body) == %{"channel" => "C1", "text" => "hello"}
      Req.Test.json(conn, %{"ok" => true, "channel" => "C1", "ts" => "1.1"})
    end)

    assert {:ok, %{"ts" => "1.1"}} =
             SlackOpenAPI.post(client, "chat.postMessage",
               body: %{"channel" => "C1", "text" => "hello"}
             )
  end

  test "numeric mock-server timestamps are normalized to Slack string identifiers", %{
    client: client
  } do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{"ok" => true, "channel" => "C1", "ts" => 1_610_241_741.0002})
    end)

    assert {:ok, %{"ts" => "1610241741.0002"}} =
             SlackOpenAPI.post(client, "chat.postMessage",
               body: %{"channel" => "C1", "text" => "hello"}
             )
  end

  test "app token and Slack body errors are normalized", %{client: client} do
    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer xapp-test"]
      Req.Test.json(conn, %{"ok" => false, "error" => "invalid_auth"})
    end)

    assert {:error, %Error{reason: "invalid_auth"}} =
             SlackOpenAPI.post(client, "apps.connections.open", token: :app, body: %{})
  end

  test "429 preserves Retry-After", %{client: client} do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", "7")
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{"ok" => false, "error" => "ratelimited"})
    end)

    assert {:error, %Error{reason: :rate_limited, retry_after: 7}} =
             SlackOpenAPI.get(client, "users.list")
  end

  test "cursor pagination traverses pages", %{client: client} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(__MODULE__, fn conn ->
      page = Agent.get_and_update(counter, &{&1, &1 + 1})
      params = URI.decode_query(conn.query_string)

      case page do
        0 ->
          assert params == %{"limit" => "2"}

          Req.Test.json(conn, %{
            "ok" => true,
            "members" => [%{"id" => "U1"}],
            "response_metadata" => %{"next_cursor" => "next"}
          })

        1 ->
          assert params == %{"cursor" => "next", "limit" => "2"}

          Req.Test.json(conn, %{
            "ok" => true,
            "members" => [%{"id" => "U2"}],
            "response_metadata" => %{"next_cursor" => ""}
          })
      end
    end)

    assert [{:ok, %{"id" => "U1"}}, {:ok, %{"id" => "U2"}}] =
             Pagination.stream(client, "users.list", query: [limit: 2], items: ["members"])
             |> Enum.to_list()
  end

  test "cursor pagination halts cleanly when a server repeats a cursor", %{client: client} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(__MODULE__, fn conn ->
      page = Agent.get_and_update(counter, &{&1, &1 + 1})

      case page do
        0 ->
          Req.Test.json(conn, %{
            "ok" => true,
            "members" => [%{"id" => "U1"}],
            "response_metadata" => %{"next_cursor" => "loop"}
          })

        1 ->
          Req.Test.json(conn, %{
            "ok" => true,
            "members" => [%{"id" => "U2"}],
            "response_metadata" => %{"next_cursor" => "loop"}
          })
      end
    end)

    assert [{:ok, %{"id" => "U1"}}, {:ok, %{"id" => "U2"}}, {:error, :cursor_cycle}] =
             Pagination.stream(client, "users.list", items: ["members"])
             |> Enum.to_list()

    assert Agent.get(counter, & &1) == 2
  end

  test "external upload follows Slack's URL request and completion protocol", %{client: client} do
    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/files.getUploadURLExternal" ->
          assert conn.method == "GET"

          assert URI.decode_query(conn.query_string) == %{
                   "filename" => "report.pdf",
                   "length" => "11"
                 }

          Req.Test.json(conn, %{
            "ok" => true,
            "file_id" => "F1",
            "upload_url" => "https://slack.test/upload/F1"
          })

        "/upload/F1" ->
          assert conn.method == "POST"
          assert Plug.Conn.get_req_header(conn, "content-type") == ["application/octet-stream"]
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert body == "pdf-content"
          Plug.Conn.send_resp(conn, 200, "ok")

        "/api/files.completeUploadExternal" ->
          assert conn.method == "POST"
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          assert Torque.decode!(body) == %{
                   "channel_id" => "C1",
                   "files" => [%{"id" => "F1", "title" => "report.pdf"}],
                   "initial_comment" => "attached",
                   "thread_ts" => "1.1"
                 }

          Req.Test.json(conn, %{"ok" => true, "files" => [%{"id" => "F1"}]})
      end
    end)

    assert {:ok, %{"files" => [%{"id" => "F1"}]}} =
             SlackOpenAPI.upload_external(client,
               filename: "report.pdf",
               content: "pdf-content",
               channel_id: "C1",
               thread_ts: "1.1",
               initial_comment: "attached"
             )
  end

  test "download assembles streamed chunks and extracts filename when within :max_bytes", %{
    client: client
  } do
    Req.Test.stub(__MODULE__, fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_header("content-disposition", ~s(attachment; filename="notes.txt"))
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, "hello ")
      {:ok, conn} = Plug.Conn.chunk(conn, "slack")
      conn
    end)

    assert {:ok, %{body: "hello slack", filename: "notes.txt"}} =
             SlackOpenAPI.download(client, "https://files.slack.test/notes.txt", max_bytes: 16)
  end

  test "download halts streaming with :file_too_large when streamed bytes exceed :max_bytes", %{
    client: client
  } do
    Req.Test.stub(__MODULE__, fn conn ->
      conn =
        conn
        |> Plug.Conn.put_resp_header("content-length", "4")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, "1234")
      {:ok, conn} = Plug.Conn.chunk(conn, "5678")
      {:ok, conn} = Plug.Conn.chunk(conn, "9012")
      conn
    end)

    assert {:error, :file_too_large} =
             SlackOpenAPI.download(client, "https://files.slack.test/oversized.bin", max_bytes: 6)

    chunk_count = :counters.new(1, [])
    chunks = ["1234", "5678", "unread-after-halt"]
    Process.put({StreamHaltAdapter, :spec}, {chunks, chunk_count})

    try do
      streaming_client =
        Client.new(
          bot_token: "xoxb-test",
          base_url: "https://slack.test/api",
          req_options: [adapter: StreamHaltAdapter]
        )

      url = "https://files.slack.test/stream.bin"

      assert {:error, :file_too_large} =
               SlackOpenAPI.download(streaming_client, url, max_bytes: 6)

      assert :counters.get(chunk_count, 1) == 2
    after
      Process.delete({StreamHaltAdapter, :spec})
    end
  end

  test "a response that exceeds the byte limit stops before retrying or following redirects", %{
    client: client
  } do
    for status <- [302, 503] do
      Req.Test.expect(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "/redirected")
        |> Plug.Conn.send_resp(status, "oversized")
      end)

      assert {:error, :file_too_large} =
               SlackOpenAPI.download(client, "https://files.slack.test/limited", max_bytes: 2)
    end
  end

  test "download decodes non-2xx Slack error responses when streamed", %{client: client} do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(404)
      |> Req.Test.json(%{"ok" => false, "error" => "file_not_found"})
    end)

    url = "https://files.slack.test/missing.bin"

    assert {:error, %Error{reason: "file_not_found", status: 404}} =
             SlackOpenAPI.download(client, url, max_bytes: 1024)
  end

  test "SocketMode.Client ignores stale ref-tagged timers and resets reconnect_attempt on hello" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, {_address, port}} = :inet.sockname(listener)
    parent = self()

    server =
      Task.async(fn ->
        {:ok, first} = :gen_tcp.accept(listener, 2_000)
        assert {:ok, _request} = :gen_tcp.recv(first, 0, 2_000)
        send(parent, :upgrade_requested)
        assert :gen_tcp.recv(first, 0, 2_000) == {:error, :closed}
        send(parent, :upgrade_timed_out)

        {:ok, second} = :gen_tcp.accept(listener, 3_000)
        assert {:ok, request} = :gen_tcp.recv(second, 0, 2_000)
        finish_websocket_upgrade(second, request)
        send(parent, :upgraded)
        assert_receive :hello, 1_000
        send_hello(second)
        assert_receive :close, 1_000
        :gen_tcp.close(second)
      end)

    pid =
      start_supervised!(
        {SocketClient,
         client: socket_client(port),
         dispatcher: Dispatcher.new(fn _envelope -> {:ok, :acked} end),
         upgrade_timeout_ms: 700}
      )

    assert_receive :upgrade_requested, 1_000
    assert %{status: :upgrading, reconnect_attempt: 0, upgrade_timer: timer} = :sys.get_state(pid)

    send(pid, {:timeout, make_ref(), :upgrade})
    send(pid, {:timeout, make_ref(), :ping})
    assert %{status: :upgrading, upgrade_timer: ^timer} = :sys.get_state(pid)

    assert_receive :upgrade_timed_out, 2_000
    assert %{status: :disconnected, reconnect_attempt: 1} = :sys.get_state(pid)
    SocketClient.reconnect(pid)

    assert_receive :upgraded, 2_000
    assert %{status: :upgrading, reconnect_attempt: 1} = :sys.get_state(pid)
    send(server.pid, :hello)

    assert %{status: :connected, reconnect_attempt: 0, upgrade_timer: nil} =
             wait_for_socket_connection(pid)

    send(server.pid, :close)
    Task.await(server)
  end

  test "SocketMode.Client closes a silent connection after its missed-pong threshold" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, {_address, port}} = :inet.sockname(listener)
    previous = Process.flag(:trap_exit, true)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        assert {:ok, request} = :gen_tcp.recv(socket, 0, 2_000)
        finish_websocket_upgrade(socket, request)
        send_hello(socket)
        assert {:ok, <<0x89, 0x80, _mask::32>>} = :gen_tcp.recv(socket, 6, 1_000)
        assert :gen_tcp.recv(socket, 0, 1_000) == {:error, :closed}
      end)

    {:ok, pid} =
      SocketClient.start_link(
        client: socket_client(port),
        dispatcher: Dispatcher.new(fn _envelope -> {:ok, :acked} end),
        auto_reconnect: false,
        ping_interval_ms: 100,
        max_missed_pongs: 1
      )

    try do
      assert_receive {:EXIT, ^pid, {:shutdown, :ping_timeout}}, 2_000
      Task.await(server)
    after
      Process.flag(:trap_exit, previous)
    end
  end

  defp socket_client(port) do
    Client.new(
      app_token: "xapp-timeout-test",
      base_url: "https://slack.test/api",
      req_options: [
        plug: fn conn ->
          Req.Test.json(conn, %{"ok" => true, "url" => "ws://127.0.0.1:#{port}/ws"})
        end
      ]
    )
  end

  defp finish_websocket_upgrade(socket, request) do
    [_, key] = Regex.run(~r/sec-websocket-key:\s*([^\r\n]+)/i, request)

    accept =
      :sha
      |> :crypto.hash(String.trim(key) <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      |> Base.encode64()

    assert :ok =
             :gen_tcp.send(socket, [
               "HTTP/1.1 101 Switching Protocols\r\n",
               "Upgrade: websocket\r\n",
               "Connection: Upgrade\r\n",
               "Sec-WebSocket-Accept: ",
               accept,
               "\r\n\r\n"
             ])
  end

  defp send_hello(socket) do
    payload = Torque.encode!(%{"type" => "hello", "connection_info" => %{"app_id" => "A1"}})
    assert :ok = :gen_tcp.send(socket, <<0x81, byte_size(payload), payload::binary>>)
  end

  defp wait_for_socket_connection(pid) do
    Enum.reduce_while(1..50, nil, fn _, _ ->
      case :sys.get_state(pid) do
        %{status: :connected} = state ->
          {:halt, state}

        _state ->
          Process.sleep(10)
          {:cont, nil}
      end
    end)
  end
end
