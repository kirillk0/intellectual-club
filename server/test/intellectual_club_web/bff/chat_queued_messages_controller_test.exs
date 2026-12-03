defmodule IntellectualClubWeb.Bff.ChatQueuedMessagesControllerTest do
  use IntellectualClubWeb.ConnCase, async: false
  alias IntellectualClub.Chat.QueuedMessages

  test "queue and steer consume saved attachment snapshots without another upload", %{conn: conn} do
    %{user: actor} = fixture = user_fixture()
    conn = sign_in_conn(conn, fixture)
    bot = create_artifact_bot!(actor, "Draft files")
    chat = create_chat!(actor, bot_id: bot.id)
    message = create_generating_message!(actor, chat, user_text: "Question")

    for path <- [
          "/api/bff/chat-generation/#{chat.id}/queue",
          "/api/bff/chat-messages/#{message.id}/steer"
        ] do
      attachment =
        create_chat_draft_attachment!(actor, chat.id, %{payload: "original", compressed: "small"})

      topic = IntellectualClub.Chat.ReadStateEvents.topic(actor.id)
      Phoenix.PubSub.subscribe(IntellectualClub.PubSub, topic)

      result =
        conn
        |> post(path, %{draft_attachments: [%{id: attachment.id, revision: attachment.revision}]})
        |> json_response(201)

      assert [content] = result["queued_message"]["contents"]
      assert content["kind"] == "media"
      assert content["file"]["size_bytes"] == 5 or content["file"]["size"] == 5
      chat_id = chat.id
      assert_receive {:chat_draft_changed, ^chat_id, 0}
      Phoenix.PubSub.unsubscribe(IntellectualClub.PubSub, topic)
      assert {:ok, []} = IntellectualClub.Chat.ChatDraftAttachment.list(chat.id, actor)
    end
  end

  test "removing a queued message returns its files to the draft for resubmission", %{conn: conn} do
    %{user: actor} = fixture = user_fixture()
    conn = sign_in_conn(conn, fixture)
    bot = create_artifact_bot!(actor, "Queue attachments")
    chat = create_chat!(actor, bot_id: bot.id)
    create_generating_message!(actor, chat, user_text: "Question")
    queue = ~p"/api/bff/chat-generation/#{chat.id}/queue"
    draft = ~p"/api/bff/chat-drafts/#{chat.id}/attachments"
    existing = create_chat_draft_attachment!(actor, chat.id)
    files = for name <- ["b", "a"], do: plug_upload("#{name}.txt", "text/plain", name)

    queued =
      conn |> post(queue, %{files: files}) |> json_response(201) |> Map.fetch!("queued_message")

    remove = ~p"/api/bff/chat-queued-messages/#{queued["id"]}?restore_attachments=true"

    assert %{"queued_message" => %{"contents" => [], "status" => "canceled"}} =
             conn |> delete(remove) |> json_response(200)

    assert %{"code" => "already_dispatched"} = conn |> delete(remove) |> json_response(409)

    assert %{"attachments" => [kept, first, second]} = conn |> get(draft) |> json_response(200)
    assert kept["id"] == existing.id
    assert first["original"]["name"] == "b.txt"
    assert second["original"]["name"] == "a.txt"
    assert conn |> get(first["original"]["url"]) |> response(200) == "b"
    assert conn |> get(second["original"]["url"]) |> response(200) == "a"

    specs = Enum.map([first, second], &Map.take(&1, ["id", "revision"]))
    resent = conn |> post(queue, %{draft_attachments: specs}) |> json_response(201)

    assert Enum.map(resent["queued_message"]["contents"], & &1["file"]["filename"]) == [
             "b.txt",
             "a.txt"
           ]

    assert %{"attachments" => [^kept]} = conn |> get(draft) |> json_response(200)
  end

  test "accepted queued text consumes only its submitted draft version", %{conn: conn} do
    %{user: actor} = fixture = user_fixture()
    conn = sign_in_conn(conn, fixture)
    chat = create_chat!(actor)
    create_generating_message!(actor, chat, user_text: "Question")
    path = "/api/bff/chat-drafts/#{chat.id}"
    assert conn |> put(path, %{text: "next", expected_revision: 0}) |> json_response(200)

    assert conn
           |> post("/api/bff/chat-generation/#{chat.id}/queue", %{
             content: "next",
             draft_revision: 1
           })
           |> json_response(201)

    assert %{"draft" => %{"text" => "", "revision" => 2}} =
             conn |> get(path) |> json_response(200)

    assert conn |> put(path, %{text: "newer", expected_revision: 2}) |> json_response(200)

    assert conn
           |> post("/api/bff/chat-generation/#{chat.id}/queue", %{
             content: "next",
             draft_revision: 1
           })
           |> json_response(201)

    assert %{"draft" => %{"text" => "newer", "revision" => 3}} =
             conn |> get(path) |> json_response(200)
  end

  test "accepted steering consumes its draft and failed requests preserve it", %{conn: conn} do
    %{user: actor} = fixture = user_fixture()
    conn = sign_in_conn(conn, fixture)
    chat = create_chat!(actor)
    message = create_generating_message!(actor, chat, user_text: "Question")
    path = "/api/bff/chat-drafts/#{chat.id}"
    assert conn |> put(path, %{text: "steer", expected_revision: 0}) |> json_response(200)

    assert conn
           |> post("/api/bff/chat-generation/#{chat.id}/queue", %{content: "", draft_revision: 1})
           |> json_response(422)

    assert %{"draft" => %{"text" => "steer", "revision" => 1}} =
             conn |> get(path) |> json_response(200)

    assert conn
           |> post("/api/bff/chat-messages/#{message.id}/steer", %{
             content: "steer",
             draft_revision: 1
           })
           |> json_response(201)

    assert %{"draft" => %{"text" => "", "revision" => 2}} =
             conn |> get(path) |> json_response(200)
  end

  test "steering accepts attachments without text and allows replacing them", %{conn: conn} do
    %{user: actor} = fixture = user_fixture()
    conn = sign_in_conn(conn, fixture)
    bot = create_artifact_bot!(actor, "Steering files")
    chat = create_chat!(actor, bot_id: bot.id)
    message = create_generating_message!(actor, chat, user_text: "Question")
    upload = plug_upload("first.txt", "text/plain", "First attachment")

    created =
      conn
      |> post("/api/bff/chat-messages/#{message.id}/steer", %{content: "", files: [upload]})
      |> json_response(201)
      |> Map.fetch!("queued_message")

    assert created["kind"] == "steer"
    assert [first] = created["contents"]
    assert first["kind"] == "media"
    assert first["file"]["filename"] == "first.txt"

    replacement = plug_upload("second.txt", "text/plain", "Second attachment")

    updated =
      conn
      |> patch("/api/bff/chat-queued-messages/#{created["id"]}", %{
        content: "",
        remove_content_ids: [first["id"]],
        files: [replacement]
      })
      |> json_response(200)
      |> Map.fetch!("queued_message")

    assert [second] = updated["contents"]
    assert second["file"]["filename"] == "second.txt"

    assert conn
           |> patch("/api/bff/chat-queued-messages/#{created["id"]}", %{
             content: "",
             remove_content_ids: [second["id"]]
           })
           |> json_response(422)
           |> Map.fetch!("code") == "empty_message"

    %{user: outsider} = outsider_fixture = user_fixture()
    assert outsider.id != actor.id

    refused =
      build_conn()
      |> sign_in_conn(outsider_fixture)
      |> post("/api/bff/chat-messages/#{message.id}/steer", %{files: [replacement]})

    assert refused.status in [403, 404]
  end

  test "queue CRUD is durable, ordered, and exposed through chat state", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    chat = create_chat!(actor)
    generating = create_generating_message!(actor, chat, user_text: "Question")

    before_state =
      conn
      |> get(~p"/api/bff/chat-state/#{chat.id}")
      |> json_response(200)

    create_conn =
      post(conn, ~p"/api/bff/chat-generation/#{chat.id}/queue", %{
        "content" => "Send this next"
      })

    created = json_response(create_conn, 201)["queued_message"]
    assert created["kind"] == "follow_up"
    assert created["status"] == "pending"
    assert created["anchor_message_id"] == generating.id

    assert [%{"kind" => "text", "content_text" => "Send this next", "sequence" => 1}] =
             created["contents"]

    state =
      conn
      |> get(~p"/api/bff/chat-state/#{chat.id}")
      |> json_response(200)

    assert state["idle_revision"] != before_state["idle_revision"]
    assert [queued_payload] = state["queued_messages"]
    assert queued_payload["id"] == created["id"]

    update_conn =
      patch(conn, ~p"/api/bff/chat-queued-messages/#{created["id"]}", %{
        "content" => "Edited next message"
      })

    updated = json_response(update_conn, 200)["queued_message"]

    assert [%{"kind" => "text", "content_text" => "Edited next message"}] =
             updated["contents"]

    delete_conn = delete(conn, ~p"/api/bff/chat-queued-messages/#{created["id"]}")
    canceled = json_response(delete_conn, 200)["queued_message"]
    assert canceled["status"] == "canceled"
    assert canceled["contents"] == []

    final_state =
      conn
      |> get(~p"/api/bff/chat-state/#{chat.id}")
      |> json_response(200)

    assert final_state["queued_messages"] == []
  end

  test "queue mutation rejects another user", %{conn: conn} do
    %{user: owner, password: owner_password} = user_fixture()
    %{user: outsider, password: outsider_password} = user_fixture()
    owner_conn = sign_in_conn(conn, owner.username, owner_password)
    chat = create_chat!(owner)
    _generating = create_generating_message!(owner, chat, user_text: "Question")

    queued_message =
      owner_conn
      |> post(~p"/api/bff/chat-generation/#{chat.id}/queue", %{"content" => "Private"})
      |> json_response(201)
      |> Map.fetch!("queued_message")

    outsider_conn =
      build_conn()
      |> sign_in_conn(outsider.username, outsider_password)
      |> patch(~p"/api/bff/chat-queued-messages/#{queued_message["id"]}", %{
        "content" => "Changed"
      })

    assert outsider_conn.status in [403, 404]
  end

  test "queue rejects an empty payload", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    chat = create_chat!(actor)
    _generating = create_generating_message!(actor, chat, user_text: "Question")

    conn = post(conn, ~p"/api/bff/chat-generation/#{chat.id}/queue", %{"content" => ""})

    assert %{"code" => "empty_message"} = json_response(conn, 422)
  end

  test "terminal queue mutations return already_dispatched conflicts", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    chat = create_chat!(actor)
    _generating = create_generating_message!(actor, chat, user_text: "Question")

    queued_message =
      conn
      |> post(~p"/api/bff/chat-generation/#{chat.id}/queue", %{"content" => "Queued"})
      |> json_response(201)
      |> Map.fetch!("queued_message")

    assert {:ok, persisted} = QueuedMessages.get(queued_message["id"], actor)
    assert {:ok, _delivered} = QueuedMessages.mark_delivered(persisted, %{}, actor)

    patch_conn =
      patch(conn, ~p"/api/bff/chat-queued-messages/#{queued_message["id"]}", %{
        "content" => "Too late"
      })

    assert %{"code" => "already_dispatched"} = json_response(patch_conn, 409)

    delete_conn = delete(conn, ~p"/api/bff/chat-queued-messages/#{queued_message["id"]}")
    assert %{"code" => "already_dispatched"} = json_response(delete_conn, 409)
  end

  test "failed steering can be edited without resuming, then explicitly retried on its worker", %{
    conn: conn
  } do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    chat = create_chat!(actor)
    generation = create_generating_message!(actor, chat, user_text: "Question")
    {:ok, queued} = QueuedMessages.enqueue_steer(generation.id, "Failed instruction", actor)

    assert {:ok, [_]} =
             QueuedMessages.reject_steers(
               generation.id,
               [%{id: queued.id, text: "Failed instruction", updated_at: queued.updated_at}],
               actor
             )

    {:ok, _} =
      Registry.register(IntellectualClub.Generation.Registry, {:message, generation.id}, %{})

    edited =
      conn
      |> patch(~p"/api/bff/chat-queued-messages/#{queued.id}", %{"content" => "Fixed instruction"})
      |> json_response(200)
      |> Map.fetch!("queued_message")

    assert edited["status"] == "blocked"
    assert edited["blocked_reason"] == "steering_failed"
    refute_received {:"$gen_cast", :queue_changed}

    retried =
      conn
      |> post(~p"/api/bff/chat-queued-messages/#{queued.id}/send-next", %{})
      |> json_response(200)
      |> Map.fetch!("queued_message")

    assert retried["id"] == queued.id
    assert retried["kind"] == "steer"
    assert retried["status"] == "pending"
    assert retried["blocked_reason"] == nil
    assert retried["target_generation_message_id"] == generation.id
    assert retried["updated_at"] != edited["updated_at"]
    assert_receive {:"$gen_cast", :queue_changed}

    refused = post(conn, ~p"/api/bff/chat-queued-messages/#{queued.id}/send-next", %{})
    assert %{"code" => "queued_steering_changed"} = json_response(refused, 409)
    refute_received {:"$gen_cast", :queue_changed}
  end

  test "steering retry rejects another owner", %{conn: conn} do
    %{user: actor} = user_fixture()
    %{user: outsider, password: password} = user_fixture()
    chat = create_chat!(actor)
    generation = create_generating_message!(actor, chat, user_text: "Question")
    {:ok, queued} = QueuedMessages.enqueue_steer(generation.id, "Private instruction", actor)

    assert {:ok, [_]} =
             QueuedMessages.reject_steers(
               generation.id,
               [%{id: queued.id, text: "Private instruction"}],
               actor
             )

    refused =
      conn
      |> sign_in_conn(outsider.username, password)
      |> post(~p"/api/bff/chat-queued-messages/#{queued.id}/send-next", %{})

    assert refused.status in [403, 404]

    assert {:ok, %{status: :blocked, blocked_reason: "steering_failed"}} =
             QueuedMessages.get(queued.id, actor)
  end

  test "retry after cancellation returns the same row as a paused follow-up", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    chat = create_chat!(actor)
    generation = create_generating_message!(actor, chat, user_text: "Question")
    {:ok, queued} = QueuedMessages.enqueue_steer(generation.id, "Retry later", actor)

    assert {:ok, [_]} =
             QueuedMessages.reject_steers(
               generation.id,
               [%{id: queued.id, text: "Retry later"}],
               actor
             )

    generation
    |> Ash.Changeset.for_update(
      :set_generation_state,
      %{status: :canceled, finished_at: DateTime.utc_now()},
      actor: actor
    )
    |> Ash.update!(actor: actor)

    retried =
      conn
      |> post(~p"/api/bff/chat-queued-messages/#{queued.id}/send-next", %{})
      |> json_response(200)
      |> Map.fetch!("queued_message")

    assert retried["id"] == queued.id
    assert retried["kind"] == "follow_up"
    assert retried["status"] == "blocked"
    assert retried["blocked_reason"] == "generation_canceled"
    assert retried["anchor_message_id"] == generation.id
    assert retried["target_generation_message_id"] == nil
  end

  test "immediate steering delivery is durable, idempotent and only signals pending entries", %{
    conn: conn
  } do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    chat = create_chat!(actor)
    generation = create_generating_message!(actor, chat, user_text: "Question")
    {:ok, queued} = QueuedMessages.enqueue_steer(generation.id, "Interrupt", actor)

    {:ok, _} =
      Registry.register(IntellectualClub.Generation.Registry, {:message, generation.id}, %{})

    route = ~p"/api/bff/chat-queued-messages/#{queued.id}/deliver-now"
    response = conn |> post(route, %{}) |> json_response(200) |> Map.fetch!("queued_message")
    assert response["delivery_mode"] == "immediate"
    assert response["status"] == "pending"
    assert_receive {:"$gen_cast", :queue_changed}
    repeated = conn |> post(route, %{}) |> json_response(200) |> Map.fetch!("queued_message")
    assert repeated["updated_at"] == response["updated_at"]
    assert_receive {:"$gen_cast", :queue_changed}
    {:ok, _} = QueuedMessages.mark_delivered(queued.id, %{}, actor)
    delivered = conn |> post(route, %{}) |> json_response(200) |> Map.fetch!("queued_message")
    assert delivered["status"] == "delivered"
    refute_received {:"$gen_cast", :queue_changed}
  end

  test "immediate delivery rejects another owner, follow-ups and canceled steering", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    %{user: outsider, password: other_password} = user_fixture()
    chat = create_chat!(actor)
    generation = create_generating_message!(actor, chat, user_text: "Question")
    {:ok, queued} = QueuedMessages.enqueue_steer(generation.id, "Private", actor)

    rejected =
      conn
      |> sign_in_conn(outsider.username, other_password)
      |> post(~p"/api/bff/chat-queued-messages/#{queued.id}/deliver-now", %{})

    assert rejected.status in [403, 404]
    owner = build_conn() |> sign_in_conn(actor.username, password)
    {:ok, _} = QueuedMessages.cancel(queued.id, actor)

    assert %{"code" => "queued_steering_changed"} =
             owner
             |> post(~p"/api/bff/chat-queued-messages/#{queued.id}/deliver-now", %{})
             |> json_response(409)

    {:ok, followup} = QueuedMessages.enqueue_follow_up(chat.id, %{content: "Later"}, actor)

    assert %{"code" => "queued_steering_changed"} =
             owner
             |> post(~p"/api/bff/chat-queued-messages/#{followup.id}/deliver-now", %{})
             |> json_response(409)
  end
end
