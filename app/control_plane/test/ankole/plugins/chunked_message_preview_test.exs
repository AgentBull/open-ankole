defmodule Ankole.Plugins.ChunkedMessagePreviewTest do
  use Ankole.DataCase, async: false

  import Ankole.PrincipalsFixtures
  import Ankole.SignalsGatewayFixtures

  alias Ankole.Plugins.ChunkedMessagePreview
  alias Ankole.Repo
  alias Ankole.SignalsGateway.{ActorEvent, ReplyPresentation, ReplyPreviewAdapter}
  alias Ankole.SignalsGateway.ReplyPreviewAdapter.Request

  defmodule FakePreview do
    @behaviour ChunkedMessagePreview

    def put_chunks(chunks), do: Process.put({__MODULE__, :chunks}, chunks)
    def put_fail_on(spec), do: Process.put({__MODULE__, :fail_on}, spec)

    @impl ChunkedMessagePreview
    def render_chunks(_presentation, _request) do
      chunks = Process.get({__MODULE__, :chunks}, ["chunk-0", "chunk-1"])
      {:ok, chunks, %{}, "thread-1"}
    end

    @impl ChunkedMessagePreview
    def upsert_message(_context, _signal, current, chunk, index) do
      send(self(), {:upserted, index})

      if Process.get({__MODULE__, :fail_on}) == {:upsert, index} do
        {:error, :simulated_upsert_failure}
      else
        msg_id = (current && current["message_id"]) || "msg-#{index}"

        {:ok, %{"index" => index, "message_id" => msg_id}, %{"id" => msg_id, "body" => chunk},
         nil}
      end
    end

    @impl ChunkedMessagePreview
    def delete_message(_context, _signal, %{"index" => index}) do
      if Process.get({__MODULE__, :fail_on}) == {:delete, index} do
        {:error, :simulated_delete_failure}
      else
        :ok
      end
    end

    @impl ChunkedMessagePreview
    def classify_error(_reason, :upsert, true), do: :fake_partial_delivery
    def classify_error(reason, _stage, _changed?), do: reason

    def finalize(request) do
      case ChunkedMessagePreview.reconcile(request, __MODULE__, "fake") do
        {:error, :fake_partial_delivery} -> :unknown
        result -> result
      end
    end

    def update(request), do: ChunkedMessagePreview.reconcile(request, __MODULE__, "fake")
    defdelegate surface_open?(checkpoint), to: ChunkedMessagePreview
  end

  test "intermediate checkpoints stay open during terminal finalize and close only after all chunks and deletes finish" do
    %{principal: agent} = agent_fixture()
    binding_fixture(agent.uid, "fake-main", :ignore, adapter: "slack")

    %{actor_event: event} =
      emit_addressed_actor_event(
        agent.uid,
        "fake-main",
        group_entry(%{
          source_event_id: "cmp-evt-1",
          signal_channel_id: "fake:C1",
          source_entry_id: "m-src-1",
          channel: %{kind: :im_group, reply_mode: :entry, name: "room"},
          text: "hello",
          explicit: true
        })
      )

    FakePreview.put_chunks(["chunk-0", "chunk-1", "chunk-2"])
    FakePreview.put_fail_on({:upsert, 1})

    request = %Request{
      actor_event: event,
      presentation:
        ReplyPresentation.new(state: "completed") |> ReplyPresentation.replace_answer("done"),
      checkpoint: nil,
      subject_uid: agent.uid,
      conversation_id: event.signal_channel_id,
      mode: :terminal
    }

    assert :unknown = FakePreview.finalize(request)

    mid_cp = stored_checkpoint(event)
    assert mid_cp["streaming_state"] == "open"
    assert FakePreview.surface_open?(mid_cp)

    assert [%{"index" => 0, "message_id" => "msg-0"}] =
             Enum.map(mid_cp["messages"], &Map.take(&1, ["index", "message_id"]))

    # Succeeding on retry finalizes all chunks and transitions streaming_state to closed.
    FakePreview.put_fail_on(nil)
    event = Repo.get!(ActorEvent, event.id)

    assert {:ok, done} =
             FakePreview.finalize(%{request | actor_event: event, checkpoint: mid_cp})

    assert done.reply_preview_checkpoint["streaming_state"] == "closed"
    refute FakePreview.surface_open?(done.reply_preview_checkpoint)

    # Shrinking from 3 chunks to 1 chunk keeps streaming_state open if surplus delete fails,
    # then closes only once surplus deletion finishes.
    FakePreview.put_chunks(["chunk-0"])
    FakePreview.put_fail_on({:delete, 2})
    event = Repo.get!(ActorEvent, event.id)

    assert {:error, :simulated_delete_failure} =
             FakePreview.finalize(%{
               request
               | actor_event: event,
                 checkpoint: done.reply_preview_checkpoint
             })

    mid_delete_cp = stored_checkpoint(event)
    assert mid_delete_cp["streaming_state"] == "open"

    FakePreview.put_fail_on(nil)
    event = Repo.get!(ActorEvent, event.id)

    assert {:ok, shrunk} =
             FakePreview.finalize(%{
               request
               | actor_event: event,
                 checkpoint: mid_delete_cp
             })

    assert shrunk.reply_preview_checkpoint["streaming_state"] == "closed"
    assert length(shrunk.reply_preview_checkpoint["messages"]) == 1
  end

  test "metadata-only final checkpoint persists streaming_state closed even with unchanged chunks" do
    %{principal: agent} = agent_fixture()
    binding_fixture(agent.uid, "fake-meta", :ignore, adapter: "slack")

    %{actor_event: event} =
      emit_addressed_actor_event(
        agent.uid,
        "fake-meta",
        group_entry(%{
          source_event_id: "cmp-evt-2",
          signal_channel_id: "fake:C2",
          source_entry_id: "m-src-2",
          channel: %{kind: :im_group, reply_mode: :entry, name: "room"},
          text: "hello",
          explicit: true
        })
      )

    FakePreview.put_chunks(["unchanged-chunk"])
    FakePreview.put_fail_on(nil)

    working_req = %Request{
      actor_event: event,
      presentation:
        ReplyPresentation.new(state: "working") |> ReplyPresentation.replace_answer("same"),
      checkpoint: nil,
      subject_uid: agent.uid,
      conversation_id: event.signal_channel_id,
      mode: :working
    }

    assert {:ok, working} = FakePreview.update(working_req)
    assert working.reply_preview_checkpoint["streaming_state"] == "open"
    assert_receive {:upserted, 0}

    event = Repo.get!(ActorEvent, event.id)

    assert {:ok, final} =
             FakePreview.finalize(%{
               working_req
               | actor_event: event,
                 checkpoint: working.reply_preview_checkpoint,
                 presentation:
                   ReplyPresentation.new(state: "completed")
                   |> ReplyPresentation.replace_answer("same"),
                 mode: :terminal
             })

    assert final.reply_preview_checkpoint["streaming_state"] == "closed"
    refute_received {:upserted, 0}

    assert stored_checkpoint(event)[
             "streaming_state"
           ] == "closed"
  end

  defp stored_checkpoint(event) do
    ActorEvent
    |> Repo.get!(event.id)
    |> Map.fetch!(:reply_preview_checkpoint)
    |> ReplyPreviewAdapter.adapter_checkpoint()
  end
end
