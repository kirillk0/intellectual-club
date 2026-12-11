defmodule IntellectualClubWeb.Bff.SharingControllerTest do
  @moduledoc """
  Sharing BFF endpoints for chats, bots, configurations, knowledge blocks and tools.
  """

  use IntellectualClubWeb.ConnCase, async: true

  alias IntellectualClub.Bots.{BotKnowledgeBlock, BotShare}
  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.Knowledge.KnowledgeBlockShare
  alias IntellectualClub.Llm.LlmConfigurationShare
  alias IntellectualClub.Tools.BotToolBinding
  alias IntellectualClub.Tools.ToolInstanceShare

  require Ash.Query

  describe "chat shares" do
    test "chat sharing BFF is owner-only for shares and read-only for recipients", %{conn: conn} do
      %{user: owner, password: owner_password} = user_fixture()
      %{user: recipient, password: recipient_password} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})

      bot = create_bot!(owner, max_tool_rounds: 300)
      configuration = create_configuration!(owner, note: "shared")
      share_bot!(owner, bot, group)
      share_configuration!(owner, configuration, group)
      chat = create_chat!(owner, bot_id: bot.id, llm_configuration_id: configuration.id)

      {:ok, _message} =
        Threads.add_message_to_end(chat, :assistant, "hello",
          actor: owner,
          llm_configuration_id: configuration.id
        )

      owner_conn = sign_in_conn(conn, owner.username, owner_password)

      share_payload =
        owner_conn
        |> put(~p"/api/bff/chat-shares/#{chat.id}", %{group_ids: [group.id]})
        |> json_response(200)

      assert share_payload["group_ids"] == [group.id]

      recipient_conn = build_conn() |> sign_in_conn(recipient.username, recipient_password)

      state_payload =
        recipient_conn
        |> get(~p"/api/bff/chat-state/#{chat.id}")
        |> json_response(200)

      assert state_payload["chat"]["can_edit"] == false
      assert state_payload["chat"]["shared_incoming"] == true
      assert length(state_payload["branch"] || []) == 1

      list_payload =
        recipient_conn
        |> get(~p"/api/bff/chat-list")
        |> json_response(200)

      refute Enum.any?(list_payload["chats"] || [], &(&1["id"] == chat.id))

      delete_conn =
        recipient_conn
        |> json_api_delete("/api/ash/chats/#{chat.id}")

      assert delete_conn.status in [403, 404]

      recipient_conn
      |> post(~p"/api/bff/chat-generation/#{chat.id}/generate", %{})
      |> json_response(403)

      continue_payload =
        recipient_conn
        |> json_api_post("/api/ash/chats/#{chat.id}/continue", json_api_data("chats", %{}))
        |> json_response(201)

      new_chat_id =
        continue_payload
        |> get_in(["data", "id"])
        |> String.to_integer()

      assert is_integer(new_chat_id)
      assert new_chat_id != chat.id
    end

    test "chat state returns not found for unavailable chats", %{conn: conn} do
      %{user: user, password: password} = user_fixture()

      conn
      |> sign_in_conn(user.username, password)
      |> get(~p"/api/bff/chat-state/999999")
      |> json_response(404)
    end
  end

  describe "resource shares" do
    test "GET /api/bff/me/groups returns only actor memberships even for admins", %{conn: conn} do
      %{user: admin, password: password} = user_fixture(%{is_admin: true})
      %{group: member_group} = user_group_fixture(%{name: "Member group", users: [admin]})
      %{group: other_group} = user_group_fixture(%{name: "Other group"})

      payload =
        conn
        |> sign_in_conn(admin.username, password)
        |> get("/api/bff/me/groups")
        |> json_response(200)

      assert Enum.map(payload["groups"] || [], & &1["id"]) == [member_group.id]
      refute Enum.any?(payload["groups"] || [], &(&1["id"] == other_group.id))
    end

    test "group overview separates resources by owner and includes only the requested group's resources",
         %{conn: conn} do
      %{user: actor, password: password} = user_fixture()
      %{user: peer} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [actor, peer]})
      %{group: other} = user_group_fixture(%{users: [actor, peer]})

      bot = create_bot!(peer)
      config = create_configuration!(peer)
      share_bot!(peer, bot, group)
      share_bot!(peer, bot, other)
      share_configuration!(peer, config, group)

      chat =
        create_chat!(peer,
          bot_id: bot.id,
          llm_configuration_id: config.id,
          note: "Shared discussion"
        )

      share_chat!(peer, chat, group)
      block = create_knowledge_block!(actor)

      create!(
        KnowledgeBlockShare,
        %{knowledge_block_id: block.id, user_group_id: group.id},
        actor
      )

      tool = create_tool_instance!(peer)
      create!(ToolInstanceShare, %{tool_instance_id: tool.id, user_group_id: group.id}, peer)

      share_bot!(peer, create_bot!(peer), other)
      share_bot!(actor, create_bot!(actor), other)
      create_bot!(actor)
      create_bot_tool_binding!(peer, bot, tool, shared: true)

      signed_in = sign_in_conn(conn, actor.username, password)
      path = ~p"/api/bff/me/groups/#{group.id}/resources"
      payload = signed_in |> get(path) |> json_response(200)

      assert payload["shared_by_me"] == [
               %{"type" => "knowledge_block", "id" => block.id, "name" => block.name}
             ]

      assert payload["shared_with_me"] == [
               %{"type" => "bot", "id" => bot.id, "name" => bot.name},
               %{"type" => "chat", "id" => chat.id, "name" => chat.note},
               %{
                 "type" => "llm_configuration",
                 "id" => config.id,
                 "name" => "#{config.model_name} (#{config.note})"
               },
               %{"type" => "tool_instance", "id" => tool.id, "name" => tool.name}
             ]
    end

    test "group overview includes published dependencies and omits private bindings", %{
      conn: conn
    } do
      %{user: actor, password: password} = user_fixture()
      %{user: owner} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [actor, owner]})
      handoff = create_knowledge_block!(owner)
      bot = create_bot!(owner, handoff_message_block_id: handoff.id)
      config = create_configuration!(owner)
      share_bot!(owner, bot, group)
      share_configuration!(owner, config, group)

      shared_block = create_knowledge_block!(owner)
      config_block = create_knowledge_block!(owner)
      private_block = create_knowledge_block!(owner)

      for {block, shared?} <- [{shared_block, true}, {private_block, false}] do
        create!(
          BotKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: block.id, shared: shared?},
          owner
        )
      end

      for {block, enabled?} <- [{config_block, true}, {private_block, false}] do
        create!(
          IntellectualClub.Llm.LlmConfigurationKnowledgeBlock,
          %{llm_configuration_id: config.id, knowledge_block_id: block.id, enabled: enabled?},
          owner
        )
      end

      tool = create_tool_instance!(owner)
      create_bot_tool_binding!(owner, bot, tool, shared: true)
      create_bot_tool_binding!(owner, bot, create_tool_instance!(owner), shared: false)

      payload =
        conn
        |> sign_in_conn(actor.username, password)
        |> get(~p"/api/bff/me/groups/#{group.id}/resources")
        |> json_response(200)

      assert payload["shared_by_me"] == []
      items = Enum.map(payload["shared_with_me"], &{&1["type"], &1["id"]})

      assert Enum.sort(items) ==
               Enum.sort([
                 {"bot", bot.id},
                 {"llm_configuration", config.id},
                 {"tool_instance", tool.id},
                 {"knowledge_block", shared_block.id},
                 {"knowledge_block", config_block.id},
                 {"knowledge_block", handoff.id}
               ])
    end

    test "group overview requires current membership even for admins and does not reveal whether a group exists",
         %{conn: conn} do
      %{user: actor, password: password} = user_fixture(%{is_admin: true})
      %{group: empty_group} = user_group_fixture(%{users: [actor]})
      %{group: private_group} = user_group_fixture()
      signed_in = sign_in_conn(conn, actor.username, password)

      assert signed_in
             |> get(~p"/api/bff/me/groups/#{empty_group.id}/resources")
             |> json_response(200) == %{
               "shared_by_me" => [],
               "shared_with_me" => []
             }

      for id <- [private_group.id, "invalid", "99999999999999999999"] do
        signed_in |> get(~p"/api/bff/me/groups/#{id}/resources") |> json_response(404)
      end

      build_conn()
      |> get(~p"/api/bff/me/groups/#{empty_group.id}/resources")
      |> json_response(401)
    end

    test "PUT /api/bff/bots/:id/shares publishes bindings independently of enable flags and replaces groups",
         %{conn: conn} do
      %{user: owner, password: password} = user_fixture()
      %{user: member_a} = user_fixture()
      %{user: member_b} = user_fixture()
      %{group: group_a} = user_group_fixture(%{users: [owner, member_a]})
      %{group: group_b} = user_group_fixture(%{users: [owner, member_b]})

      bot = create_bot!(owner, name: "Shared bot")
      tool_a = create_tool_instance!(owner, name: "Tool A", max_output_tokens: 2000)
      tool_b = create_tool_instance!(owner, name: "Tool B", max_output_tokens: 2000)

      binding_a =
        create_bot_tool_binding!(owner, bot, tool_a,
          alias: "team_web",
          shared: true,
          sequence: 10
        )

      binding_b =
        create_bot_tool_binding!(owner, bot, tool_b,
          alias: "docs",
          shared: true,
          sequence: 20
        )

      block = create_knowledge_block!(owner)

      block_binding =
        create!(
          BotKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: block.id, enabled: false},
          owner
        )

      payload =
        conn
        |> sign_in_conn(owner.username, password)
        |> put("/api/bff/bots/#{bot.id}/shares", %{
          "group_ids" => [group_b.id, group_a.id],
          "block_sharing" => %{Integer.to_string(block_binding.id) => true},
          "tool_sharing" => %{
            Integer.to_string(binding_a.id) => false,
            Integer.to_string(binding_b.id) => true
          }
        })
        |> json_response(200)

      assert payload["group_ids"] == Enum.sort([group_a.id, group_b.id])

      assert Enum.map(
               payload["tool_bindings"],
               &{&1["id"], &1["name"], &1["alias"], &1["enabled"]}
             ) == [
               {binding_a.id, tool_a.name, tool_a.alias, true},
               {binding_b.id, tool_b.name, tool_b.alias, true}
             ]

      assert payload["block_sharing"] == %{Integer.to_string(block_binding.id) => true}
      refute Ash.get!(BotKnowledgeBlock, block_binding.id, actor: owner).enabled
      assert Ash.get!(BotKnowledgeBlock, block_binding.id, actor: member_b).shared

      assert payload["tool_sharing"] == %{
               Integer.to_string(binding_a.id) => false,
               Integer.to_string(binding_b.id) => true
             }

      share_group_ids =
        BotShare
        |> Ash.Query.filter(bot_id == ^bot.id)
        |> Ash.read!(actor: owner)
        |> Enum.map(& &1.user_group_id)
        |> Enum.sort()

      assert share_group_ids == Enum.sort([group_a.id, group_b.id])
      refute Ash.get!(BotToolBinding, binding_a.id, actor: owner).shared
      assert Ash.get!(BotToolBinding, binding_b.id, actor: owner).shared
    end

    test "flag-only edits preserve current groups and a stale group replacement rolls back all edits",
         %{conn: conn} do
      %{user: owner, password: password} = user_fixture()
      %{group: a} = user_group_fixture(%{users: [owner]})
      %{group: b} = user_group_fixture(%{users: [owner]})
      bot = create_bot!(owner)
      old_share = share_bot!(owner, bot, a)
      block = create_knowledge_block!(owner, name: "Optional prompt")

      binding =
        create!(
          BotKnowledgeBlock,
          %{bot_id: bot.id, knowledge_block_id: block.id, enabled: false},
          owner
        )

      signed_in = sign_in_conn(conn, owner.username, password)
      path = "/api/bff/bots/#{bot.id}/shares"
      snapshot = signed_in |> get(path) |> json_response(200)
      assert snapshot["group_ids"] == [a.id]

      assert snapshot["block_bindings"] == [
               %{"id" => binding.id, "name" => block.name, "alias" => nil, "enabled" => false}
             ]

      # Groups changed in another window after this snapshot.
      signed_in
      |> put(path, %{group_ids: [b.id], expected_group_ids: [a.id]})
      |> json_response(200)

      refute Ash.get!(BotShare, old_share.id, actor: owner, not_found_error?: false)

      updated =
        signed_in
        |> put(path, %{block_sharing: %{to_string(binding.id) => true}})
        |> json_response(200)

      assert updated["group_ids"] == [b.id]

      signed_in
      |> put(path, %{
        group_ids: [a.id, b.id],
        expected_group_ids: [a.id],
        block_sharing: %{to_string(binding.id) => false}
      })
      |> json_response(409)

      actual = signed_in |> get(path) |> json_response(200)
      assert actual["group_ids"] == [b.id]
      assert actual["block_sharing"][to_string(binding.id)]
      assert (signed_in |> put(path, %{group_ids: []}) |> json_response(200))["group_ids"] == []
    end

    test "rejects stale or non-boolean publication settings instead of applying group changes", %{
      conn: conn
    } do
      %{user: owner, password: password} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner]})
      bot = create_bot!(owner)
      signed_in = sign_in_conn(conn, owner.username, password)
      path = "/api/bff/bots/#{bot.id}/shares"

      for invalid <- [
            %{"tool_modes" => %{}},
            %{"tool_sharing" => %{"1" => "false"}},
            %{"block_sharing" => []}
          ] do
        signed_in |> put(path, Map.put(invalid, "group_ids", [group.id])) |> json_response(422)
      end

      assert signed_in |> get(path) |> json_response(200) == %{
               "group_ids" => [],
               "tool_sharing" => %{},
               "block_sharing" => %{},
               "tool_bindings" => [],
               "block_bindings" => []
             }
    end

    test "PUT /api/bff/bots/:id/shares rejects groups outside actor memberships", %{conn: conn} do
      %{user: owner, password: password} = user_fixture()
      %{group: foreign_group} = user_group_fixture()
      bot = create_bot!(owner, name: "Restricted bot")

      payload =
        conn
        |> sign_in_conn(owner.username, password)
        |> put("/api/bff/bots/#{bot.id}/shares", %{"group_ids" => [foreign_group.id]})
        |> json_response(422)

      assert payload["error"] == "You can only share to your own groups."
    end

    test "PUT /api/bff/bots/:id/shares rolls back groups and tool publication if a block binding does not belong to the bot",
         %{
           conn: conn
         } do
      %{user: owner, password: password} = user_fixture()
      %{user: member} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, member]})
      bot = create_bot!(owner, name: "Atomic bot")
      tool = create_tool_instance!(owner, name: "Atomic tool", max_output_tokens: 2000)

      binding =
        create_bot_tool_binding!(owner, bot, tool,
          alias: "team_web",
          shared: true,
          sequence: 10
        )

      payload =
        conn
        |> sign_in_conn(owner.username, password)
        |> put("/api/bff/bots/#{bot.id}/shares", %{
          "group_ids" => [group.id],
          "tool_sharing" => %{to_string(binding.id) => false},
          "block_sharing" => %{"999999" => true}
        })
        |> json_response(422)

      assert payload["error"] == "Unknown binding for this bot."

      shares =
        BotShare
        |> Ash.Query.filter(bot_id == ^bot.id)
        |> Ash.read!(actor: owner)

      assert shares == []
      assert Ash.get!(BotToolBinding, binding.id, actor: owner).shared
    end

    test "configuration share endpoints replace groups and stay owner-only", %{conn: conn} do
      %{user: owner, password: owner_password} = user_fixture()
      %{user: recipient, password: recipient_password} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})

      provider = create_provider!(owner, name: "Provider")
      configuration = create_configuration!(owner, provider: provider, model_name: "shared-model")

      owner_conn = sign_in_conn(conn, owner.username, owner_password)

      update_payload =
        owner_conn
        |> put("/api/bff/llm-configurations/#{configuration.id}/shares", %{
          "group_ids" => [group.id]
        })
        |> json_response(200)

      assert update_payload["group_ids"] == [group.id]

      show_payload =
        owner_conn
        |> get("/api/bff/llm-configurations/#{configuration.id}/shares")
        |> json_response(200)

      assert show_payload["group_ids"] == [group.id]

      recipient_conn = sign_in_conn(build_conn(), recipient.username, recipient_password)

      forbidden_payload =
        recipient_conn
        |> get("/api/bff/llm-configurations/#{configuration.id}/shares")
        |> json_response(403)

      assert forbidden_payload["error"] == "Forbidden"

      share_group_ids =
        LlmConfigurationShare
        |> Ash.Query.filter(llm_configuration_id == ^configuration.id)
        |> Ash.read!(actor: owner)
        |> Enum.map(& &1.user_group_id)

      assert share_group_ids == [group.id]
    end

    test "knowledge block and tool share endpoints replace direct group access", %{conn: conn} do
      %{user: owner, password: owner_password} = user_fixture()
      %{user: recipient, password: recipient_password} = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})
      block = create_knowledge_block!(owner, content: "Direct content", name: "Direct block")
      tool = create_tool_instance!(owner, name: "Direct tool", max_output_tokens: 2000)
      owner_conn = sign_in_conn(conn, owner.username, owner_password)

      block_payload =
        owner_conn
        |> put("/api/bff/knowledge-blocks/#{block.id}/shares", %{
          "group_ids" => [Integer.to_string(group.id)]
        })
        |> json_response(200)

      tool_payload =
        owner_conn
        |> put("/api/bff/tool-instances/#{tool.id}/shares", %{"group_ids" => [group.id]})
        |> json_response(200)

      assert block_payload["group_ids"] == [group.id]
      assert tool_payload["group_ids"] == [group.id]

      assert [
               %KnowledgeBlockShare{
                 knowledge_block_id: block_id,
                 user_group_id: group_id
               }
             ] =
               KnowledgeBlockShare
               |> Ash.Query.filter(knowledge_block_id == ^block.id)
               |> Ash.read!(actor: owner)

      assert block_id == block.id
      assert group_id == group.id

      assert [
               %ToolInstanceShare{
                 tool_instance_id: tool_id,
                 user_group_id: tool_group_id
               }
             ] =
               ToolInstanceShare
               |> Ash.Query.filter(tool_instance_id == ^tool.id)
               |> Ash.read!(actor: owner)

      assert tool_id == tool.id
      assert tool_group_id == group.id

      recipient_conn = sign_in_conn(build_conn(), recipient.username, recipient_password)

      assert %{"error" => "Forbidden"} =
               recipient_conn
               |> get("/api/bff/knowledge-blocks/#{block.id}/shares")
               |> json_response(403)

      assert %{"error" => "Forbidden"} =
               recipient_conn
               |> get("/api/bff/tool-instances/#{tool.id}/shares")
               |> json_response(403)

      assert %{"group_ids" => []} =
               owner_conn
               |> put("/api/bff/knowledge-blocks/#{block.id}/shares", %{"group_ids" => []})
               |> json_response(200)

      assert %{"group_ids" => []} =
               owner_conn
               |> put("/api/bff/tool-instances/#{tool.id}/shares", %{"group_ids" => []})
               |> json_response(200)
    end
  end
end
