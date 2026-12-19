defmodule IntellectualClubWeb.AshJsonApi.LlmProvidersTest do
  @moduledoc """
  LLM providers through the AshJsonApi endpoints: credential status, sharing
  and duplication.
  """

  use IntellectualClubWeb.ConnCase, async: true

  import IntellectualClubWeb.AshJsonApiContract

  alias IntellectualClub.Llm.LlmProvider
  alias IntellectualClub.Llm.LlmConfiguration

  @secret_keys ["api_key", "auth_data"]

  @credentials [
    {"API key", %{type: :openrouter_chat_completion, api_key: "sk_test_123"}, ["api_key"]},
    {"OAuth refresh token", :refresh_token_provider, ["auth_data"]},
    {"no credentials", %{type: :demo, base_url: nil}, []}
  ]

  describe "GET /api/ash/llm-providers/:id" do
    for {name, attrs, present} <- @credentials do
      test "reports credentials_present without secrets for #{name}" do
        %{user: actor} = owner = user_fixture()
        provider = create_provider!(actor, provider_attrs(unquote(Macro.escape(attrs))))

        attributes = api_attributes!(owner, "/api/ash/llm-providers/#{provider.id}")

        assert attributes["credentials_present"] == unquote(present)
        for key <- @secret_keys, do: refute(Map.has_key?(attributes, key))
      end
    end

    test "lists a provider shared through several configurations once and loads it by id" do
      %{user: owner} = user_fixture()
      %{user: recipient} = recipient_fixture = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})

      attrs =
        Map.put(provider_attrs(:refresh_token_provider), :custom_headers, %{
          "X-Private" => "provider-secret"
        })

      provider = create_provider!(owner, attrs)

      for model <- ["shared-model-a", "shared-model-b"] do
        configuration = create_configuration!(owner, provider: provider, model_name: model)
        share_configuration!(owner, configuration, group)
      end

      index = api_get!(recipient_fixture, "/api/ash/llm-providers")
      assert Enum.count(ids_from_data(index), &(&1 == provider.id)) == 1

      attributes = api_attributes!(recipient_fixture, "/api/ash/llm-providers/#{provider.id}")
      assert attributes["name"] == provider.name
      assert attributes["shared_incoming"] == true
      assert attributes["shared_outgoing"] == true
      assert attributes["credentials_present"] == ["auth_data"]
      for key <- @secret_keys, do: refute(Map.has_key?(attributes, key))
      assert attributes["custom_headers"] == %{}

      sparse =
        api_get!(recipient_fixture, "/api/ash/llm-providers?fields[llm-providers]=custom_headers")

      refute inspect(sparse) =~ "provider-secret"
      assert Enum.any?(sparse["data"], &(&1["attributes"]["custom_headers"] == %{}))
    end
  end

  describe "provider-owned OAuth documents" do
    test "only the owner can copy the two reconnect IDs and even the owner cannot read tokens" do
      %{user: owner} = fixture = user_fixture()
      %{user: recipient} = shared = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})
      data = chatgpt_credentials()
      collection = "/api/ash/llm-providers"

      attrs = %{
        "type" => "responses",
        "auth_method" => "chatgpt_oauth",
        "name" => "Plan",
        "auth_data" => data
      }

      response = api_create(fixture, collection, "llm-providers", attrs)
      id = response |> json_response(201) |> response_id()
      refute response.resp_body =~ "-private"
      path = "#{collection}/#{id}"
      attrs = api_attributes!(fixture, path)
      assert attrs["credentials_present"] == ["auth_data"]
      assert attrs["chatgpt_registration"] == Map.take(data, ~w(client_id ext_agent_host_id))
      refute Map.has_key?(attrs, "auth_data")
      refute inspect(attrs) =~ "-private"
      assert api_patch(fixture, path, "llm-providers", id, %{"name" => "Renamed"}).status == 200
      provider = Ash.get!(LlmProvider, id, actor: owner)
      assert provider.auth_data == data
      configuration = create_configuration!(owner, provider: provider)
      share_configuration!(owner, configuration, group)
      shared_attrs = api_attributes!(shared, path)
      refute shared_attrs["chatgpt_registration"]
      refute inspect(shared_attrs) =~ data["client_id"]
      refute inspect(shared_attrs) =~ "-private"
      assert api_patch(fixture, path, "llm-providers", id, %{"auth_data" => nil}).status == 200
      assert is_nil(Ash.get!(LlmProvider, id, actor: owner).auth_data)
      assert api_attributes!(fixture, path)["credentials_present"] == []
    end

    test "rejects incompatible grants and mismatched reconnect without replacing or echoing credentials" do
      %{user: actor} = fixture = user_fixture()
      data = chatgpt_credentials()

      provider =
        create_provider!(actor,
          type: :responses,
          auth_method: :chatgpt_oauth,
          api_key: nil,
          auth_data: data
        )

      path = "/api/ash/llm-providers/#{provider.id}"

      for change <- [
            %{"scopes" => ["openid"]},
            %{"client_id" => "dynamic_agent_client"},
            %{"subject" => "wrong"},
            %{"expires_at" => nil},
            %{"ext_agent_host_id" => "unknown"},
            %{"version" => 2}
          ] do
        conn =
          api_patch(fixture, path, "llm-providers", provider.id, %{
            "auth_data" => Map.merge(data, change)
          })

        assert_invalid!(conn)
        refute conn.resp_body =~ "-private"
      end

      conn =
        api_patch(fixture, path, "llm-providers", provider.id, %{
          "auth_method" => "openai_oauth_refresh_token"
        })

      assert_invalid!(conn)
      assert Ash.get!(LlmProvider, provider.id, actor: actor).auth_data == data
    end

    test "duplicates keep their OAuth method but never copy a rotating session" do
      %{user: actor} = fixture = user_fixture()

      for {method, data} <- [
            {"chatgpt_oauth", chatgpt_credentials()},
            {"openai_oauth_refresh_token", %{"refresh_token" => "r"}}
          ] do
        provider =
          create_provider!(actor,
            type: :responses,
            auth_method: method,
            api_key: nil,
            auth_data: data
          )

        {copy_id, _} = duplicate!(fixture, "/api/ash/llm-providers", "llm-providers", provider.id)
        copy = Ash.get!(LlmProvider, copy_id, actor: actor)
        assert copy.auth_method == method
        assert is_nil(copy.auth_data)
        assert Ash.get!(LlmProvider, provider.id, actor: actor).auth_data == data
      end
    end
  end

  describe "custom headers" do
    test "the owner can set, edit and clear the map; omission preserves it" do
      fixture = user_fixture()
      collection = "/api/ash/llm-providers"
      headers = %{"Authorization" => "Bearer owner-value", "User-Agent" => "my-client/1"}
      attrs = %{"name" => "Custom provider", "type" => "demo", "custom_headers" => headers}

      id =
        fixture
        |> api_create(collection, "llm-providers", attrs)
        |> json_response(201)
        |> response_id()

      path = "#{collection}/#{id}"

      assert api_attributes!(fixture, path)["custom_headers"] == headers
      assert api_patch(fixture, path, "llm-providers", id, %{"name" => "Renamed"}).status == 200
      assert api_attributes!(fixture, path)["custom_headers"] == headers

      for value <- [%{"x-extra" => "new"}, %{}] do
        assert api_patch(fixture, path, "llm-providers", id, %{"custom_headers" => value}).status ==
                 200

        assert api_attributes!(fixture, path)["custom_headers"] == value
      end
    end

    test "rejects invalid headers without persisting or echoing values" do
      %{user: actor} = fixture = user_fixture()
      provider = create_provider!(actor)
      path = "/api/ash/llm-providers/#{provider.id}"

      for invalid <- [
            %{"X Invalid" => "do-not-log"},
            %{"x-header" => "do-not-log\r\ninjected"},
            %{"x-header" => ["do-not-log"]},
            %{"x-header" => nil},
            %{"X-Test" => "do-not-log", "x-test" => "duplicate"},
            %{"Content-Length" => "do-not-log"},
            %{"Sec-WebSocket-Key" => "do-not-log"}
          ] do
        conn =
          api_patch(fixture, path, "llm-providers", provider.id, %{"custom_headers" => invalid})

        assert_invalid!(conn)
        refute conn.resp_body =~ "do-not-log"
      end

      assert api_attributes!(fixture, path)["custom_headers"] == %{}
    end
  end

  describe "DELETE /api/ash/llm-providers/:id" do
    test "lists every dependent configuration and preserves the provider and configurations" do
      %{user: owner} = owner_fixture = user_fixture()
      provider = create_provider!(owner)

      first =
        create_configuration!(owner,
          provider: provider,
          model_name: "shared-model",
          note: "Main configuration"
        )

      second =
        create_configuration!(owner,
          provider: provider,
          model_name: "shared-model",
          note: "  ",
          enabled: false
        )

      unrelated = create_configuration!(owner, model_name: "unrelated-model")

      conn =
        owner_fixture
        |> signed_in()
        |> json_api_delete("/api/ash/llm-providers/#{provider.id}")

      assert assert_invalid!(conn) == [
               "Cannot delete provider. It is used by configurations: " <>
                 "##{first.id} — shared-model (Main configuration); ##{second.id} — shared-model"
             ]

      assert Ash.get!(LlmProvider, provider.id, actor: owner)
      assert Ash.get!(LlmConfiguration, first.id, actor: owner)
      assert Ash.get!(LlmConfiguration, second.id, actor: owner)
      assert Ash.get!(LlmConfiguration, unrelated.id, actor: owner)
    end

    test "deletes a provider after its last configuration is deleted" do
      %{user: owner} = owner_fixture = user_fixture()
      provider = create_provider!(owner)
      configuration = create_configuration!(owner, provider: provider)

      delete!(owner_fixture, "/api/ash/llm-configurations/#{configuration.id}")
      delete!(owner_fixture, "/api/ash/llm-providers/#{provider.id}")

      assert_not_found(LlmProvider, provider.id, actor: owner)
    end

    test "rejects deletion by a shared recipient without disclosing configuration details" do
      %{user: owner} = user_fixture()
      %{user: recipient} = recipient_fixture = user_fixture()
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})
      provider = create_provider!(owner)
      configuration = create_configuration!(owner, provider: provider, note: "Private note")
      share_configuration!(owner, configuration, group)

      conn =
        recipient_fixture
        |> signed_in()
        |> json_api_delete("/api/ash/llm-providers/#{provider.id}")

      assert conn.status == 403
      refute conn.resp_body =~ "Private note"
      assert Ash.get!(LlmProvider, provider.id, actor: owner)
    end
  end

  describe "POST /api/ash/llm-providers/:id/duplicate" do
    for {copier, keeps_credentials?} <- [owner: true, "shared recipient": false] do
      test "#{if keeps_credentials?, do: "preserves", else: "clears"} credentials for #{copier} copies" do
        %{user: owner} = owner_fixture = user_fixture()
        %{user: recipient} = recipient_fixture = user_fixture()
        %{group: group} = user_group_fixture(%{users: [owner, recipient]})

        source =
          create_provider!(owner,
            type: :openrouter_chat_completion,
            api_key: "sk-test-123",
            auth_data: %{"refresh_token" => "rt-test-123"},
            custom_headers: %{"X-Private" => "provider-secret"}
          )

        configuration = create_configuration!(owner, provider: source)
        share_configuration!(owner, configuration, group)

        {%{user: copier} = copier_fixture, expected_credentials} =
          if unquote(keeps_credentials?),
            do: {owner_fixture, {"sk-test-123", nil}},
            else: {recipient_fixture, {nil, nil}}

        {copy_id, _response} =
          duplicate!(copier_fixture, "/api/ash/llm-providers", "llm-providers", source.id)

        copy = Ash.get!(LlmProvider, copy_id, actor: copier)
        assert copy.owner_id == copier.id
        assert copy.base_url == source.base_url

        assert copy.custom_headers ==
                 if(unquote(keeps_credentials?), do: source.custom_headers, else: %{})

        assert {copy.api_key, copy.auth_data} == expected_credentials
      end
    end
  end

  defp provider_attrs(:refresh_token_provider) do
    %{
      type: :responses,
      auth_method: :openai_oauth_refresh_token,
      base_url: "https://api.openai.com/v1",
      api_key: nil,
      auth_data: %{"refresh_token" => "rt_test_123"}
    }
  end

  defp provider_attrs(attrs), do: attrs
end
