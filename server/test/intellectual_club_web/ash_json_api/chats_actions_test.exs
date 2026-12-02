defmodule IntellectualClubWeb.AshJsonApi.ChatsActionsTest do
  @moduledoc """
  Chat data actions exposed through the AshJsonApi endpoints.
  """

  use IntellectualClubWeb.ConnCase, async: false

  alias IntellectualClub.Chat.{
    Chat,
    ChatKnowledgeBlock,
    ChatMessage,
    ChatMessageContent,
    ChatMessageItem,
    ChatMessageStep,
    Previews,
    Threads
  }

  alias IntellectualClub.Files.File, as: StoredFile
  alias IntellectualClub.Files.FilesystemStorage
  alias IntellectualClub.Files.GarbageCollector
  alias IntellectualClub.Tools.ChatToolBinding

  require Ash.Query

  describe "chat binding overrides" do
    alias IntellectualClub.Bots.{BotKnowledgeBlock, BotUserKnowledgeBlock}
    alias IntellectualClub.Chat.BindingOverrides
    alias IntellectualClub.Tools.BotUserToolBinding

    test "pins either boolean independently of defaults, copies only pins and resets one target",
         %{conn: conn} do
      %{user: actor} = fixture = user_fixture()
      bot = create_bot!(actor)
      chat = create_empty_chat!(actor, bot_id: bot.id)
      other = create_empty_chat!(actor, bot_id: bot.id)
      block = create_knowledge_block!(actor)

      base =
        create!(
          BotKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: block.id, enabled: false},
          actor
        )

      personal =
        create!(
          BotUserToolBinding,
          %{bot_id: bot.id, tool_instance_id: create_tool_instance!(actor).id},
          actor
        )

      pin = %{"kind" => "bot_block", "binding_id" => base.id, "enabled" => true}
      off = %{"kind" => "personal_tool", "binding_id" => personal.id, "enabled" => false}

      patch = fn attrs ->
        conn
        |> recycle()
        |> sign_in_conn(fixture)
        |> json_api_patch("/api/ash/chats/#{chat.id}", json_api_data("chats", attrs))
      end

      expected = %{{:bot_block, base.id} => true, {:personal_tool, personal.id} => false}
      assert BindingOverrides.for_chat(chat, actor) == %{}
      patch.(%{"binding_overrides" => [pin, off]}) |> json_response(200)
      assert BindingOverrides.for_chat(chat, actor) == expected
      assert BindingOverrides.for_chat(other, actor) == %{}
      refute Ash.get!(BotKnowledgeBlock, base.id, actor: actor).enabled

      # A bot toggle agreeing with a pinned value does not turn the pin back into inheritance.
      base |> Ash.Changeset.for_update(:update, %{enabled: true}, actor: actor) |> Ash.update!()
      patch.(%{"note" => "unrelated change"}) |> json_response(200)
      assert BindingOverrides.for_chat(chat, actor) == expected
      copy = create!(Chat, :copy, %{id: chat.id}, actor)
      assert BindingOverrides.for_chat(copy, actor) == expected

      patch.(%{"binding_overrides" => [%{off | "enabled" => nil}]}) |> json_response(200)
      assert BindingOverrides.for_chat(chat, actor) == %{{:bot_block, base.id} => true}
      assert BindingOverrides.for_chat(copy, actor) == expected

      # Unlink/re-add preserves neither this chat's nor its copy's old binding pin.
      Ash.destroy!(base, actor: actor)

      new_base =
        create!(BotKnowledgeBlock, %{bot_id: bot.id, knowledge_block_id: block.id}, actor)

      assert base.id != new_base.id
      assert BindingOverrides.for_chat(chat, actor) == %{}
      assert BindingOverrides.for_chat(copy, actor) == %{{:personal_tool, personal.id} => false}
      assert patch.(%{"binding_overrides" => [pin]}).status in [400, 422]
    end

    test "writes validate the whole delta against the current bot, personal owner, and share", %{
      conn: conn
    } do
      %{user: owner} = user_fixture()
      %{user: member} = fixture = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, member]})
      bot = create_bot!(owner)
      grant = share_bot!(owner, bot, group)

      private_tool =
        create_bot_tool_binding!(owner, bot, create_tool_instance!(owner), shared: false)

      shared_tool =
        create_bot_tool_binding!(owner, bot, create_tool_instance!(owner),
          shared: true,
          enabled: false
        )

      personal =
        create!(
          BotUserKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: create_knowledge_block!(member).id},
          member
        )

      theirs =
        create!(
          BotUserKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: create_knowledge_block!(owner).id},
          owner
        )

      other_bot = create_bot!(member)
      unrelated = create_bot_tool_binding!(member, other_bot, create_tool_instance!(member))
      chat = create_empty_chat!(member, bot_id: bot.id)

      patch = fn attrs ->
        conn
        |> recycle()
        |> sign_in_conn(fixture)
        |> json_api_patch("/api/ash/chats/#{chat.id}", json_api_data("chats", attrs))
      end

      pin = %{"kind" => "bot_tool", "binding_id" => shared_tool.id, "enabled" => true}
      private_pin = %{"kind" => "personal_block", "binding_id" => personal.id, "enabled" => false}
      patch.(%{"binding_overrides" => [pin, private_pin]}) |> json_response(200)
      expected = %{{:bot_tool, shared_tool.id} => true, {:personal_block, personal.id} => false}
      assert BindingOverrides.for_chat(chat, member) == expected
      assert BindingOverrides.for_chat(chat, owner) == %{}

      for invalid <- [
            %{pin | "binding_id" => private_tool.id},
            %{pin | "binding_id" => unrelated.id},
            %{private_pin | "binding_id" => theirs.id},
            Map.delete(pin, "enabled"),
            %{pin | "kind" => "other"}
          ] do
        assert patch.(%{"binding_overrides" => [%{private_pin | "enabled" => nil}, invalid]}).status in [
                 400,
                 422
               ]

        assert BindingOverrides.for_chat(chat, member) == expected
      end

      # Switching back never revives an old pin. A fresh bot grant is also required for personal pins.
      patch.(%{"bot_id" => other_bot.id}) |> json_response(200)

      assert {:error, _} =
               chat
               |> Ash.Changeset.for_update(
                 :update,
                 %{note: "stale draft", binding_overrides: [pin]},
                 actor: member
               )
               |> Ash.update()

      assert Ash.get!(Chat, chat.id, actor: member).bot_id == other_bot.id
      refute Ash.get!(Chat, chat.id, actor: member).note == "stale draft"
      patch.(%{"bot_id" => bot.id}) |> json_response(200)
      assert BindingOverrides.for_chat(chat, member) == %{}
      patch.(%{"binding_overrides" => [private_pin]}) |> json_response(200)
      Ash.destroy!(grant, actor: owner)
      assert BindingOverrides.for_chat(chat, member) == %{}
      assert patch.(%{"binding_overrides" => [private_pin]}).status in [400, 403, 422]
    end

    test "a shared chat reader sees published base pins but cannot copy personal pins or write",
         %{conn: conn} do
      %{user: owner} = user_fixture()
      %{user: reader} = fixture = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, reader]})
      bot = create_bot!(owner)
      share_bot!(owner, bot, group)
      configuration = create_configuration!(owner, provider: create_provider!(owner))
      share_configuration!(owner, configuration, group)
      chat = create_empty_chat!(owner, bot_id: bot.id, llm_configuration_id: configuration.id)
      share_chat!(owner, chat, group)
      shared = create_bot_tool_binding!(owner, bot, create_tool_instance!(owner), shared: true)
      private = create_bot_tool_binding!(owner, bot, create_tool_instance!(owner), shared: false)

      personal =
        create!(
          BotUserKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: create_knowledge_block!(owner).id},
          owner
        )

      rows =
        for {kind, binding} <- [
              {"bot_tool", shared},
              {"bot_tool", private},
              {"personal_block", personal}
            ],
            do: %{kind: kind, binding_id: binding.id, enabled: false}

      chat
      |> Ash.Changeset.for_update(:update, %{binding_overrides: rows}, actor: owner)
      |> Ash.update!()

      expected = %{{:bot_tool, shared.id} => false}
      assert BindingOverrides.for_chat(chat, reader) == expected

      for action <- [:copy, :continue] do
        copy = create!(Chat, action, %{id: chat.id}, reader)
        assert BindingOverrides.for_chat(copy, reader) == expected
      end

      denied =
        conn
        |> sign_in_conn(fixture)
        |> json_api_patch(
          "/api/ash/chats/#{chat.id}",
          json_api_data("chats", %{"binding_overrides" => rows})
        )

      assert denied.status in [403, 404]
      assert map_size(BindingOverrides.for_chat(chat, owner)) == 3
    end
  end

  describe "message search and flat conversation reads" do
    test "search returns all matching messages with flat text and real pagination", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      chat = create_empty_chat!(actor)
      {:ok, first} = Threads.add_message_to_end(chat, :user, "Привет alpha", actor: actor)
      {:ok, second} = Threads.add_message_to_end(chat, :assistant, "Another ALPHA", actor: actor)
      {:ok, _third} = Threads.add_message_to_end(chat, :user, "Other text", actor: actor)

      {:ok, inactive} =
        Threads.add_message(chat, :assistant, "Inactive alpha", actor: actor, parent_id: first.id)

      {:ok, _branch} = Threads.activate_branch(chat.id, second.id, actor)

      path =
        "/api/ash/chat-messages/search?" <>
          Plug.Conn.Query.encode(%{
            "q" => "AlPh",
            "sort" => "id",
            "page" => %{"limit" => "2", "count" => "true"}
          })

      payload = conn |> json_api_get(path) |> json_response(200)
      assert Enum.map(payload["data"], & &1["id"]) == Enum.map([first, second], &to_string(&1.id))

      assert Enum.map(payload["data"], & &1["attributes"]["text"]) == [
               "Привет alpha",
               "Another ALPHA"
             ]

      assert Enum.all?(payload["data"], & &1["attributes"]["active_branch"])
      assert Enum.all?(payload["data"], &(&1["attributes"]["chat_id"] == chat.id))

      assert Enum.all?(payload["data"], fn hit ->
               not Map.has_key?(hit["attributes"], "search_vector")
             end)

      assert payload["links"]["next"]

      next =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_get(payload["links"]["next"])
        |> json_response(200)

      assert [hit] = next["data"]
      assert hit["id"] == to_string(inactive.id)
      assert hit["attributes"]["active_branch"] == false

      unicode =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_get("/api/ash/chat-messages/search?" <> URI.encode_query(%{q: "ПРИВ"}))
        |> json_response(200)

      assert ids_from_data(unicode) == [first.id]
    end

    test "search applies ordered prefixes to the displayed message across visible fragments", %{
      conn: conn
    } do
      %{user: actor} = fixture = user_fixture()
      chat = create_empty_chat!(actor)
      message = create_message!(actor, chat)
      step = create_step!(actor, message)
      item = create_item!(actor, step)
      create_content!(actor, item, sequence: 2, content_text: "ска")
      create_content!(actor, item, sequence: 1, content_text: "Пои")
      create_text_item!(actor, step, "сообщений", sequence: 2)
      {:ok, reversed} = Threads.add_message_to_end(chat, :user, "Сообщения поиска", actor: actor)
      conn = sign_in_conn(conn, fixture)
      query = %{q: "поис сообщ", chat_id: chat.id}
      path = "/api/ash/chat-messages/search?"
      unordered = conn |> json_api_get(path <> URI.encode_query(query)) |> json_response(200)
      assert ids_from_data(unordered) == [message.id, reversed.id]

      ordered =
        conn
        |> json_api_get(path <> URI.encode_query(Map.put(query, :exact, true)))
        |> json_response(200)

      assert [hit] = ordered["data"]
      assert hit["id"] == to_string(message.id)
      assert hit["attributes"]["text"] == "Поиска\n\nсообщений"
    end

    test "search filters by chat, bot and role without exposing private messages", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      %{user: stranger} = user_fixture()
      bot = create_bot!(actor)
      chat = create_empty_chat!(actor, bot_id: bot.id)
      other_chat = create_empty_chat!(actor)
      private_chat = create_empty_chat!(stranger)
      {:ok, expected} = Threads.add_message_to_end(chat, :assistant, "needle", actor: actor)
      Threads.add_message_to_end(chat, :user, "needle", actor: actor)
      Threads.add_message_to_end(other_chat, :assistant, "needle", actor: actor)
      Threads.add_message_to_end(private_chat, :assistant, "needle secret", actor: stranger)

      %{group: group} = user_group_fixture(%{users: [actor, stranger]})
      shared_bot = create_bot!(stranger)
      config = create_configuration!(stranger, provider: create_provider!(stranger))

      shared =
        create_empty_chat!(stranger, bot_id: shared_bot.id, llm_configuration_id: config.id)

      {:ok, readable} =
        Threads.add_message_to_end(shared, :assistant, "Secretarial work", actor: stranger)

      share_chat!(stranger, shared, group)
      conn = sign_in_conn(conn, actor.username, password)

      all_readable =
        conn |> json_api_get("/api/ash/chat-messages/search?q=secr") |> json_response(200)

      assert ids_from_data(all_readable) == [readable.id]

      params =
        URI.encode_query(%{q: "needle", chat_id: chat.id, bot_id: bot.id, role: "assistant"})

      payload =
        conn |> json_api_get("/api/ash/chat-messages/search?" <> params) |> json_response(200)

      assert ids_from_data(payload) == [expected.id]

      private =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_get(
          "/api/ash/chat-messages/search?" <>
            URI.encode_query(%{q: "secret", chat_id: private_chat.id})
        )
        |> json_response(200)

      assert private["data"] == []

      conn =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_get("/api/ash/chats/#{private_chat.id}/messages")

      assert conn.status in [403, 404]
      refute conn.resp_body =~ "needle secret"
    end

    test "read_messages pages only the active branch in conversation order", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      chat = create_empty_chat!(actor)
      {:ok, first} = Threads.add_message_to_end(chat, :user, "Question", actor: actor)
      {:ok, answer} = Threads.add_message_to_end(chat, :assistant, "Answer", actor: actor)
      Threads.add_message(chat, :assistant, "Inactive answer", actor: actor, parent_id: first.id)
      {:ok, _branch} = Threads.activate_branch(chat.id, answer.id, actor)
      conn = sign_in_conn(conn, actor.username, password)

      payload =
        conn |> json_api_get("/api/ash/chats/#{chat.id}/messages?limit=1") |> json_response(200)

      assert payload["chat_id"] == chat.id
      assert [%{"id" => id, "text" => "Question", "inherited" => false}] = payload["messages"]
      assert id == first.id
      assert payload["has_more"]
      assert payload["next_offset"] == 1

      next =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_get("/api/ash/chats/#{chat.id}/messages?limit=1&offset=1")
        |> json_response(200)

      assert [%{"id" => id, "text" => "Answer"}] = next["messages"]
      assert id == answer.id
      assert next["has_more"] == false
      assert next["next_offset"] == nil
    end

    test "search and read actions validate arguments", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      chat = create_empty_chat!(actor)

      for path <- [
            "/api/ash/chat-messages/search",
            "/api/ash/chat-messages/search?q=abc&role=system",
            "/api/ash/chats/#{chat.id}/messages?limit=101",
            "/api/ash/chats/#{chat.id}/messages?offset=-1"
          ] do
        response =
          conn |> recycle() |> sign_in_conn(actor.username, password) |> json_api_get(path)

        assert response.status in [400, 422], "#{path}: #{response.resp_body}"
      end
    end

    test "OpenAPI describes the search arguments and typed flat message page", %{conn: conn} do
      spec = conn |> get("/api/ash/open_api") |> response(200) |> Jason.decode!()
      search = get_in(spec, ["paths", "/api/ash/chat-messages/search", "get"])
      assert search

      assert Enum.all?(["q", "exact", "chat_id", "bot_id", "role", "page", "sort"], fn name ->
               Enum.any?(search["parameters"], &(&1["name"] == name))
             end)

      operation = get_in(spec, ["paths", "/api/ash/chats/{id}/messages", "get"])
      assert operation

      schema =
        get_in(operation, ["responses", "200", "content", "application/vnd.api+json", "schema"])

      assert schema
      assert schema["properties"]["messages"]["items"]["properties"]["text"]["type"] == "string"

      text_schema =
        spec["components"]["schemas"]["chat-messages"]["properties"]["attributes"]["properties"][
          "text"
        ]

      assert Enum.any?(text_schema["anyOf"], &(&1["type"] == "string"))

      refute Map.has_key?(
               spec["components"]["schemas"]["chat-messages"]["properties"]["attributes"][
                 "properties"
               ],
               "search_vector"
             )

      assert spec["components"]["schemas"]["chat-messages"]["properties"]["attributes"][
               "properties"
             ]["chat_id"]["type"] == "integer"
    end
  end

  describe "POST /api/ash/chats default configuration" do
    test "POST /api/ash/chats applies default configuration and preserves explicit null", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)

      bot = create_bot!(actor, name: "Assistant")
      provider = create_provider!(actor, name: "Provider", type: :openrouter_chat_completion)
      old_config = create_configuration!(actor, provider: provider, model_name: "model-old")
      latest_config = create_configuration!(actor, provider: provider, model_name: "model-new")

      create_empty_chat!(actor, bot_id: bot.id, llm_configuration_id: old_config.id)
      create_empty_chat!(actor, bot_id: bot.id, llm_configuration_id: latest_config.id)

      default_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => bot.id})
        )
        |> json_response(201)

      default_chat = response_chat!(default_response, actor)
      assert default_chat.llm_configuration_id == latest_config.id

      null_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{
            "bot_id" => bot.id,
            "llm_configuration_id" => nil
          })
        )
        |> json_response(201)

      null_chat = response_chat!(null_response, actor)
      assert null_chat.llm_configuration_id == nil
    end

    test "POST /api/ash/chats scopes default configuration history by bot and no-bot chats",
         %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)

      bot_a = create_bot!(actor, name: "Bot A")
      bot_b = create_bot!(actor, name: "Bot B")
      provider = create_provider!(actor, name: "Provider", type: :openrouter_chat_completion)
      config_a = create_configuration!(actor, provider: provider, model_name: "model-a")
      config_b = create_configuration!(actor, provider: provider, model_name: "model-b")

      config_old_no_bot =
        create_configuration!(actor, provider: provider, model_name: "model-old-no-bot")

      config_new_no_bot =
        create_configuration!(actor, provider: provider, model_name: "model-new-no-bot")

      create_empty_chat!(actor, bot_id: bot_a.id, llm_configuration_id: config_a.id)
      create_empty_chat!(actor, bot_id: bot_b.id, llm_configuration_id: config_b.id)
      create_empty_chat!(actor, llm_configuration_id: config_old_no_bot.id)
      create_empty_chat!(actor, llm_configuration_id: config_new_no_bot.id)

      bot_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => bot_a.id})
        )
        |> json_response(201)

      assert response_chat!(bot_response, actor).llm_configuration_id == config_a.id

      no_bot_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post("/api/ash/chats", json_api_data("chats", %{}))
        |> json_response(201)

      no_bot_chat = response_chat!(no_bot_response, actor)
      assert no_bot_chat.bot_id == nil
      assert no_bot_chat.llm_configuration_id == config_new_no_bot.id
    end

    test "POST /api/ash/chats uses fallback ordering when chat history is unavailable", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      provider = create_provider!(actor, name: "Provider", type: :openrouter_chat_completion)
      config_b = create_configuration!(actor, provider: provider, model_name: "model-b")
      config_a = create_configuration!(actor, provider: provider, model_name: "model-a")

      first_available_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post("/api/ash/chats", json_api_data("chats", %{}))
        |> json_response(201)

      first_available_chat = response_chat!(first_available_response, actor)
      assert first_available_chat.llm_configuration_id == config_a.id
      refute first_available_chat.llm_configuration_id == config_b.id

      %{user: bot_actor, password: bot_password} = user_fixture()
      bot_conn = build_conn() |> sign_in_conn(bot_actor.username, bot_password)

      bot_provider =
        create_provider!(bot_actor, name: "Bot provider", type: :openrouter_chat_completion)

      fallback_config =
        create_configuration!(bot_actor, provider: bot_provider, model_name: "model-fallback")

      default_config =
        create_configuration!(bot_actor, provider: bot_provider, model_name: "model-default")

      bot =
        create_bot!(bot_actor,
          name: "Default bot",
          default_llm_configuration_id: default_config.id
        )

      bot_default_response =
        bot_conn
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => bot.id})
        )
        |> json_response(201)

      bot_default_chat = response_chat!(bot_default_response, bot_actor)
      assert bot_default_chat.llm_configuration_id == default_config.id
      refute bot_default_chat.llm_configuration_id == fallback_config.id
    end

    test "POST /api/ash/chats uses bot default before compatible fallback", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)

      compatible_tag = create_configuration_tag!(actor, name: "Compatible")
      other_tag = create_configuration_tag!(actor, name: "Other")
      provider = create_provider!(actor, name: "Provider", type: :openrouter_chat_completion)

      _fallback_config =
        create_configuration!(actor,
          provider: provider,
          model_name: "compatible-model",
          tag_bindings: [%{llm_configuration_tag_id: compatible_tag.id}]
        )

      default_config =
        create_configuration!(actor,
          provider: provider,
          model_name: "default-model",
          tag_bindings: [%{llm_configuration_tag_id: other_tag.id}]
        )

      bot =
        create_bot!(actor,
          name: "Default bot",
          default_llm_configuration_id: default_config.id,
          compatible_configuration_tag_bindings: [%{llm_configuration_tag_id: compatible_tag.id}]
        )

      response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => bot.id})
        )
        |> json_response(201)

      chat = response_chat!(response, actor)
      assert chat.llm_configuration_id == default_config.id
    end

    test "POST /api/ash/chats keeps advanced default configuration precedence", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      provider = create_provider!(actor, name: "Provider", type: :openrouter_chat_completion)

      default_config =
        create_configuration!(actor, provider: provider, model_name: "model-default")

      latest_config = create_configuration!(actor, provider: provider, model_name: "model-latest")

      bot =
        create_bot!(actor, name: "History bot", default_llm_configuration_id: default_config.id)

      create_empty_chat!(actor, bot_id: bot.id, llm_configuration_id: latest_config.id)

      latest_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => bot.id})
        )
        |> json_response(201)

      assert response_chat!(latest_response, actor).llm_configuration_id == latest_config.id

      %{user: compatible_actor, password: compatible_password} = user_fixture()

      compatible_conn =
        build_conn() |> sign_in_conn(compatible_actor.username, compatible_password)

      compatible_tag = create_configuration_tag!(compatible_actor, name: "Compatible")
      other_tag = create_configuration_tag!(compatible_actor, name: "Other")

      compatible_provider =
        create_provider!(compatible_actor,
          name: "Compatible provider",
          type: :openrouter_chat_completion
        )

      compatible_config =
        create_configuration!(compatible_actor,
          provider: compatible_provider,
          model_name: "model-compatible",
          tag_bindings: [%{llm_configuration_tag_id: compatible_tag.id}]
        )

      incompatible_config =
        create_configuration!(compatible_actor,
          provider: compatible_provider,
          model_name: "model-incompatible",
          tag_bindings: [%{llm_configuration_tag_id: other_tag.id}]
        )

      compatible_bot =
        create_bot!(compatible_actor,
          name: "Compatible bot",
          compatible_configuration_tag_bindings: [%{llm_configuration_tag_id: compatible_tag.id}]
        )

      create_empty_chat!(compatible_actor,
        bot_id: compatible_bot.id,
        llm_configuration_id: compatible_config.id
      )

      create_empty_chat!(compatible_actor,
        bot_id: compatible_bot.id,
        llm_configuration_id: incompatible_config.id
      )

      compatible_response =
        compatible_conn
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => compatible_bot.id})
        )
        |> json_response(201)

      assert response_chat!(compatible_response, compatible_actor).llm_configuration_id ==
               compatible_config.id

      %{user: disabled_actor, password: disabled_password} = user_fixture()
      disabled_conn = build_conn() |> sign_in_conn(disabled_actor.username, disabled_password)
      disabled_compatible_tag = create_configuration_tag!(disabled_actor, name: "Compatible")
      disabled_other_tag = create_configuration_tag!(disabled_actor, name: "Other")

      disabled_provider =
        create_provider!(disabled_actor,
          name: "Disabled provider",
          type: :openrouter_chat_completion
        )

      _fallback_config =
        create_configuration!(disabled_actor,
          provider: disabled_provider,
          model_name: "model-compatible",
          tag_bindings: [%{llm_configuration_tag_id: disabled_compatible_tag.id}]
        )

      disabled_default_config =
        create_configuration!(disabled_actor,
          provider: disabled_provider,
          model_name: "model-disabled-default",
          tag_bindings: [%{llm_configuration_tag_id: disabled_other_tag.id}],
          enabled: false
        )

      disabled_bot =
        create_bot!(disabled_actor,
          name: "Disabled default bot",
          default_llm_configuration_id: disabled_default_config.id,
          compatible_configuration_tag_bindings: [
            %{llm_configuration_tag_id: disabled_compatible_tag.id}
          ]
        )

      disabled_default_response =
        disabled_conn
        |> json_api_post(
          "/api/ash/chats",
          json_api_data("chats", %{"bot_id" => disabled_bot.id})
        )
        |> json_response(201)

      assert response_chat!(disabled_default_response, disabled_actor).llm_configuration_id ==
               disabled_default_config.id

      %{user: no_bot_actor, password: no_bot_password} = user_fixture()
      no_bot_conn = build_conn() |> sign_in_conn(no_bot_actor.username, no_bot_password)

      no_bot_provider =
        create_provider!(no_bot_actor, name: "No bot provider", type: :openrouter_chat_completion)

      enabled_config =
        create_configuration!(no_bot_actor,
          provider: no_bot_provider,
          model_name: "model-enabled"
        )

      disabled_latest_config =
        create_configuration!(no_bot_actor,
          provider: no_bot_provider,
          model_name: "model-disabled-latest",
          tag_bindings: nil,
          enabled: false
        )

      create_empty_chat!(no_bot_actor, llm_configuration_id: disabled_latest_config.id)

      no_bot_response =
        no_bot_conn
        |> json_api_post("/api/ash/chats", json_api_data("chats", %{}))
        |> json_response(201)

      assert response_chat!(no_bot_response, no_bot_actor).llm_configuration_id ==
               enabled_config.id
    end
  end

  describe "PATCH /api/ash/chats/:id" do
    test "PATCH /api/ash/chats/:id adjusts incompatible configuration when bot changes", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)

      provider = create_provider!(actor, name: "Provider", type: :openrouter_chat_completion)
      old_tag = create_configuration_tag!(actor, name: "Old")
      new_tag = create_configuration_tag!(actor, name: "New")

      old_config =
        create_configuration!(actor,
          provider: provider,
          model_name: "old-model",
          tag_bindings: [%{llm_configuration_tag_id: old_tag.id}]
        )

      new_config =
        create_configuration!(actor,
          provider: provider,
          model_name: "new-model",
          tag_bindings: [%{llm_configuration_tag_id: new_tag.id}]
        )

      old_bot =
        create_bot!(actor,
          name: "Old bot",
          compatible_configuration_tag_bindings: [%{llm_configuration_tag_id: old_tag.id}]
        )

      new_bot =
        create_bot!(actor,
          name: "New bot",
          compatible_configuration_tag_bindings: [%{llm_configuration_tag_id: new_tag.id}]
        )

      create_empty_chat!(actor, bot_id: new_bot.id, llm_configuration_id: new_config.id)
      chat = create_empty_chat!(actor, bot_id: old_bot.id, llm_configuration_id: old_config.id)

      response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_patch(
          "/api/ash/chats/#{chat.id}",
          json_api_data("chats", %{"bot_id" => new_bot.id})
        )
        |> json_response(200)

      patched_chat = response_chat!(response, actor)
      assert patched_chat.bot_id == new_bot.id
      assert patched_chat.llm_configuration_id == new_config.id
    end

    test "PATCH /api/ash/chats/:id manages chat tool bindings", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      chat = create_empty_chat!(actor)

      tool_a =
        create_tool_instance!(actor,
          type: "mcp-http",
          name: "Tool A",
          alias: "web",
          config: %{"server_url" => "https://example.com/a"},
          secrets: %{"bearer_token" => "a"}
        )

      tool_b =
        create_tool_instance!(actor,
          type: "mcp-http",
          name: "Tool B",
          alias: "reader",
          config: %{"server_url" => "https://example.com/b"},
          secrets: %{"bearer_token" => "b"}
        )

      conn
      |> json_api_patch(
        "/api/ash/chats/#{chat.id}",
        json_api_data("chats", %{
          "tool_bindings" => [
            %{"tool_instance_id" => tool_a.id, "enabled" => true},
            %{"tool_instance_id" => tool_b.id, "enabled" => false}
          ]
        })
      )
      |> json_response(200)

      bindings = chat_tool_bindings_with_alias!(chat.id, actor)

      assert Enum.map(bindings, &{&1.alias, &1.tool_instance_id, &1.enabled, &1.sequence}) == [
               {"web", tool_a.id, true, 0},
               {"reader", tool_b.id, false, 1}
             ]

      [first_binding | _] = bindings

      conn
      |> recycle()
      |> sign_in_conn(actor.username, password)
      |> json_api_patch(
        "/api/ash/chats/#{chat.id}",
        json_api_data("chats", %{
          "tool_bindings" => [
            %{
              "id" => first_binding.id,
              "tool_instance_id" => tool_b.id,
              "enabled" => false
            }
          ]
        })
      )
      |> json_response(200)

      bindings = chat_tool_bindings_with_alias!(chat.id, actor)

      assert Enum.map(bindings, &{&1.alias, &1.tool_instance_id, &1.enabled, &1.sequence}) == [
               {"reader", tool_b.id, false, 0}
             ]
    end
  end

  describe "shared bot compatible configuration tags" do
    setup do
      %{user: owner} = user_fixture()
      %{user: recipient} = recipient_fixture = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})
      owner_tag = create_configuration_tag!(owner, name: "Compatible")
      recipient_tag = create_configuration_tag!(recipient, name: "compatible")
      other_tag = create_configuration_tag!(recipient, name: "Other")

      bot =
        create_bot!(owner,
          compatible_configuration_tag_bindings: [%{llm_configuration_tag_id: owner_tag.id}]
        )

      share_bot!(owner, bot, group)
      provider = create_provider!(recipient, type: :openrouter_chat_completion)

      compatible =
        create_configuration!(recipient,
          provider: provider,
          tag_bindings: [%{llm_configuration_tag_id: recipient_tag.id}]
        )

      incompatible =
        create_configuration!(recipient,
          provider: provider,
          tag_bindings: [%{llm_configuration_tag_id: other_tag.id}]
        )

      %{
        conn: sign_in_conn(build_conn(), recipient_fixture),
        recipient: recipient,
        bot: bot,
        compatible: compatible,
        incompatible: incompatible
      }
    end

    test "POST /api/ash/chats matches them to the actor's tags by name", ctx do
      response =
        ctx.conn
        |> json_api_post("/api/ash/chats", json_api_data("chats", %{"bot_id" => ctx.bot.id}))
        |> json_response(201)

      chat = response_chat!(response, ctx.recipient)
      assert {chat.bot_id, chat.llm_configuration_id} == {ctx.bot.id, ctx.compatible.id}
    end

    test "PATCH /api/ash/chats/:id matches them to the actor's tags by name", ctx do
      chat = create_empty_chat!(ctx.recipient, llm_configuration_id: ctx.incompatible.id)

      response =
        ctx.conn
        |> json_api_patch(
          "/api/ash/chats/#{chat.id}",
          json_api_data("chats", %{"bot_id" => ctx.bot.id})
        )
        |> json_response(200)

      chat = response_chat!(response, ctx.recipient)
      assert {chat.bot_id, chat.llm_configuration_id} == {ctx.bot.id, ctx.compatible.id}
    end
  end

  describe "copy, continue and branch" do
    test "POST /api/ash/chats/:id/copy copies block and tool bindings in order and rejects inaccessible source",
         %{
           conn: conn
         } do
      %{user: actor, password: password} = user_fixture()
      %{user: other, password: other_password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)

      source = create_empty_chat!(actor)
      block = create_knowledge_block!(actor, name: "Chat block", content: "Knowledge")

      tool =
        create_tool_instance!(actor, type: "native-agent-management")

      other_block = create_knowledge_block!(actor)
      other_tool = create_tool_instance!(actor, alias: "other_tool")
      create_chat_block_binding!(actor, source, block, enabled: false, sequence: 7)
      create_chat_block_binding!(actor, source, other_block, sequence: 2)
      create_chat_tool_binding!(actor, source, tool, sequence: 3)
      create_chat_tool_binding!(actor, source, other_tool, enabled: false, sequence: 5)

      response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats/#{source.id}/copy",
          json_api_data("chats", %{})
        )
        |> json_response(201)

      target_id = response |> get_in(["data", "id"]) |> String.to_integer()

      assert chat_binding_settings!(actor, target_id) == %{
               blocks: [{other_block.id, true, 2}, {block.id, false, 7}],
               tools: [{tool.id, true, 3}, {other_tool.id, false, 5}]
             }

      inaccessible_conn =
        build_conn()
        |> sign_in_conn(other.username, other_password)
        |> json_api_post(
          "/api/ash/chats/#{source.id}/copy",
          json_api_data("chats", %{})
        )

      assert inaccessible_conn.status in [400, 403, 404, 422]
    end

    test "POST /api/ash/chats/:id/continue copies the active branch", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      source = create_empty_chat!(actor)

      {:ok, root} = Threads.add_message_to_end(source, :user, "Root", actor: actor)
      {:ok, active} = Threads.add_message_to_end(source, :assistant, "Active", actor: actor)

      {:ok, _inactive} =
        Threads.add_message(source, :assistant, "Inactive", actor: actor, parent_id: root.id)

      {:ok, _meta} = Threads.activate_branch(source.id, active.id, actor)

      response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats/#{source.id}/continue",
          json_api_data("chats", %{})
        )
        |> json_response(201)

      target_id = response |> get_in(["data", "id"]) |> String.to_integer()

      assert messages_for_chat!(actor, target_id) |> Enum.map(&message_text/1) == [
               "Root",
               "Active"
             ]
    end

    test "POST /api/ash/chats/:id/branch handles assistant and user replacement branches", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      source = create_empty_chat!(actor)

      {:ok, root} = Threads.add_message_to_end(source, :user, "Root", actor: actor)
      {:ok, assistant} = Threads.add_message_to_end(source, :assistant, "Answer", actor: actor)
      {:ok, selected_user} = Threads.add_message_to_end(source, :user, "Original", actor: actor)
      {:ok, tail} = Threads.add_message_to_end(source, :assistant, "Tail", actor: actor)

      {:ok, inactive} =
        Threads.add_message(source, :assistant, "Inactive", actor: actor, parent_id: root.id)

      {:ok, _meta} = Threads.activate_branch(source.id, tail.id, actor)

      assistant_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats/#{source.id}/branch",
          json_api_data("chats", %{
            "message_id" => assistant.id
          })
        )
        |> json_response(201)

      assistant_target_id = assistant_response |> get_in(["data", "id"]) |> String.to_integer()

      assert messages_for_chat!(actor, assistant_target_id) |> Enum.map(&message_text/1) == [
               "Root"
             ]

      user_response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats/#{source.id}/branch",
          json_api_data("chats", %{
            "message_id" => selected_user.id,
            "replacement_contents" => [%{"kind" => "text", "content_text" => "Replacement"}]
          })
        )
        |> json_response(201)

      user_target_id = user_response |> get_in(["data", "id"]) |> String.to_integer()

      assert messages_for_chat!(actor, user_target_id) |> Enum.map(&message_text/1) == [
               "Root",
               "Answer",
               "Replacement"
             ]

      rejected =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chats/#{source.id}/branch",
          json_api_data("chats", %{
            "message_id" => inactive.id
          })
        )

      assert rejected.status in [400, 422]
    end
  end

  describe "branch navigation" do
    test "PATCH /api/ash/chats/:id/switch-branch and activate-branch change active leaf", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      chat = create_empty_chat!(actor)

      {:ok, root} = Threads.add_message_to_end(chat, :user, "Root", actor: actor)

      {:ok, first} =
        Threads.add_message(chat, :assistant, "First",
          actor: actor,
          parent_id: root.id
        )

      {:ok, second} =
        Threads.add_message(chat, :assistant, "Second",
          actor: actor,
          parent_id: root.id
        )

      {:ok, second_leaf} =
        Threads.add_message(chat, :user, "Second child",
          actor: actor,
          parent_id: second.id
        )

      {:ok, _meta} = Threads.activate_branch(chat.id, first.id, actor)

      conn
      |> recycle()
      |> sign_in_conn(actor.username, password)
      |> json_api_patch(
        "/api/ash/chats/#{chat.id}/switch-branch",
        json_api_data("chats", %{
          "message_id" => first.id,
          "target_id" => second.id
        })
      )
      |> json_response(200)

      assert Ash.get!(Chat, chat.id, actor: actor).last_message_id == second_leaf.id

      conn
      |> recycle()
      |> sign_in_conn(actor.username, password)
      |> json_api_patch(
        "/api/ash/chats/#{chat.id}/activate-branch",
        json_api_data("chats", %{
          "message_id" => first.id
        })
      )
      |> json_response(200)

      assert Ash.get!(Chat, chat.id, actor: actor).last_message_id == first.id
    end
  end

  describe "POST /api/ash/chat-messages/add-user" do
    test "POST /api/ash/chat-messages/add-user creates content-bearing user messages", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)
      chat = create_empty_chat!(actor)
      {:ok, root} = Threads.add_message_to_end(chat, :user, "Root", actor: actor)

      response =
        conn
        |> recycle()
        |> sign_in_conn(actor.username, password)
        |> json_api_post(
          "/api/ash/chat-messages/add-user",
          json_api_data("chat-messages", %{
            "chat_id" => chat.id,
            "parent_id" => root.id,
            "use_active_leaf_parent" => false,
            "contents" => [%{"kind" => "text", "content_text" => "Follow-up"}]
          })
        )
        |> json_response(201)

      message_id = response |> get_in(["data", "id"]) |> String.to_integer()

      message =
        Ash.get!(ChatMessage, message_id, actor: actor)
        |> Ash.load!([steps: [items: [:contents]]], actor: actor)

      assert message.role == :user
      assert message.parent_id == root.id
      assert message_text(message) == "Follow-up"
    end
  end

  describe "DELETE /api/ash/chats/:id" do
    test "DELETE /api/ash/chats/:id deletes dependent records and attachment files", %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      conn = sign_in_conn(conn, actor.username, password)

      chat = create_empty_chat!(actor)
      {:ok, first} = Threads.add_message_to_end(chat, :user, "Hello", actor: actor)

      {:ok, _second} =
        Threads.add_message(chat, :assistant, "World", actor: actor, parent_id: first.id)

      block = create_knowledge_block!(actor, name: "Chat block", content: "Knowledge")
      create_chat_block_binding!(actor, chat, block, enabled: false, sequence: 7)

      tool =
        create_tool_instance!(actor, type: "native-agent-management")

      create_chat_tool_binding!(actor, chat, tool, sequence: 3)

      file =
        create_file!(filename: "delete.txt", mime_type: "text/plain", payload: "delete payload")

      {:ok, message_with_file} =
        Threads.add_message_to_end(chat, :user, "",
          actor: actor,
          contents: [
            %{kind: :text, content_text: "Delete with attachment"},
            %{kind: :media, file_id: file.id}
          ]
        )

      loaded =
        Ash.get!(ChatMessage, message_with_file.id,
          actor: actor,
          load: [steps: [items: [:contents]]]
        )

      [step] = Enum.sort_by(loaded.steps || [], & &1.sequence)
      [item] = Enum.sort_by(step.items || [], & &1.sequence)
      media_content = Enum.find(item.contents || [], &(&1.kind == :media))

      delete_conn =
        conn
        |> json_api_delete("/api/ash/chats/#{chat.id}")

      assert delete_conn.status in [200, 204]

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
               Ash.get(Chat, chat.id, actor: actor)

      assert [] =
               ChatMessage
               |> Ash.Query.filter(chat_id == ^chat.id)
               |> Ash.read!(actor: actor)

      assert [] =
               ChatKnowledgeBlock
               |> Ash.Query.filter(chat_id == ^chat.id)
               |> Ash.read!(actor: actor)

      assert [] =
               ChatToolBinding
               |> Ash.Query.filter(chat_id == ^chat.id)
               |> Ash.read!(actor: actor)

      assert {:error, _} = Ash.get(ChatMessageStep, step.id, actor: actor)
      assert {:error, _} = Ash.get(ChatMessageItem, item.id, actor: actor)
      assert {:error, _} = Ash.get(ChatMessageContent, media_content.id, actor: actor)
      assert {:error, _} = Ash.get(StoredFile, file.id, authorize?: false)
      assert {:ok, :deleted} = GarbageCollector.collect_sha256(file.sha256)
      refute FilesystemStorage.exists?(file.sha256)
    end
  end

  defp response_chat!(response, actor) do
    response
    |> get_in(["data", "id"])
    |> String.to_integer()
    |> then(&Ash.get!(Chat, &1, actor: actor))
  end

  defp chat_tool_bindings_with_alias!(chat_id, actor) do
    ChatToolBinding
    |> Ash.Query.filter(chat_id == ^chat_id)
    |> Ash.Query.sort(sequence: :asc, id: :asc)
    |> Ash.Query.load([:alias])
    |> Ash.read!(actor: actor)
  end

  defp message_text(%ChatMessage{} = message) do
    Previews.message_preview_text(message)
  end
end
