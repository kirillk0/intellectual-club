defmodule IntellectualClub.Llm.Auth.OpenAIOAuthTest do
  use IntellectualClub.DataCase, async: false

  alias IntellectualClub.Llm.Auth
  alias IntellectualClub.Llm.Auth.OpenAIOAuth
  alias IntellectualClub.Llm.Auth.OpenAIOAuthCache
  alias IntellectualClub.Llm.LlmProvider
  alias IntellectualClub.Llm.Providers.Responses

  setup do
    OpenAIOAuthCache.clear()

    :ok
  end

  defp oauth_options(provider) do
    %{provider_id: provider.id, actor_id: provider.owner_id, auth_method: provider.auth_method}
  end

  defp codex_options(token) do
    %{user: actor} = user_fixture()

    create_provider!(actor,
      type: :responses,
      auth_method: :openai_oauth_refresh_token,
      auth_data: %{"refresh_token" => token}
    )
    |> oauth_options()
  end

  test "returns API key as bearer token" do
    assert Auth.get_bearer_token(%{auth_method: "api_key", api_key: "  k  "}) == {:ok, "k"}
  end

  test "refreshes, caches access token, and rotates refresh token" do
    %{user: actor} = user_fixture()
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))
    next_refresh_token = "rt_next_" <> Integer.to_string(System.unique_integer([:positive]))

    provider =
      LlmProvider
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Responses OAuth",
          type: :responses,
          auth_method: :openai_oauth_refresh_token,
          base_url: "https://api.openai.com/v1",
          auth_data: %{"refresh_token" => refresh_token}
        },
        actor: actor
      )
      |> Ash.create!()

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)

      assert params["grant_type"] == "refresh_token"
      assert params["refresh_token"] == refresh_token

      Req.Test.json(conn, %{
        "access_token" => "at_1",
        "refresh_token" => next_refresh_token,
        "expires_in" => 3600,
        "token_type" => "Bearer"
      })
    end)

    assert Auth.get_bearer_token(oauth_options(provider)) == {:ok, "at_1"}

    reloaded_provider = Ash.get!(LlmProvider, provider.id, actor: actor)
    assert reloaded_provider.auth_data["refresh_token"] == next_refresh_token

    assert Auth.get_bearer_token(oauth_options(provider)) == {:ok, "at_1"}
  end

  test "a fresh Codex import supersedes its cached bearer and a cleared provider cannot refresh" do
    %{user: owner} = user_fixture()

    provider =
      create_provider!(owner,
        type: :responses,
        auth_method: :openai_oauth_refresh_token,
        auth_data: %{"refresh_token" => "first"}
      )

    opts = oauth_options(provider)

    Req.Test.expect(OpenAIOAuth, 2, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(body)
      assert conn.request_path == "/oauth/token"
      assert form["client_id"] == "app_EMoamEEZ73f0CkXaXp7hrann"
      refute Map.has_key?(form, "resource")
      Req.Test.json(conn, %{"access_token" => form["refresh_token"] <> "-access"})
    end)

    assert Auth.get_bearer_token(opts) == {:ok, "first-access"}

    saved =
      Ash.update!(provider, %{auth_data: %{"refresh_token" => "second"}},
        action: :update,
        actor: owner
      )

    assert Auth.get_bearer_token(opts) == {:ok, "second-access"}
    Ash.update!(saved, %{auth_data: nil}, action: :update, actor: owner)
    assert {:error, _} = Auth.get_bearer_token(opts)
  end

  describe "direct ChatGPT plan grants" do
    setup do
      %{user: owner} = user_fixture()
      data = chatgpt_credentials(%{"expires_at" => System.system_time(:second) - 1})

      provider =
        create_provider!(owner,
          type: :responses,
          auth_method: :chatgpt_oauth,
          api_key: nil,
          auth_data: data
        )

      %{owner: owner, provider: provider, opts: oauth_options(provider), data: data}
    end

    test "rotates once for concurrent users, persists the entire session and reuses it after cache loss",
         %{provider: provider, owner: actor, opts: opts, data: data} do
      parent = self()
      earliest = System.system_time(:second) + 3000

      Req.Test.expect(OpenAIOAuth, 1, fn conn ->
        send(parent, :refresh_started)
        assert conn.method == "POST"
        assert conn.host == "auth.openai.com"
        assert conn.request_path == "/api/accounts/oauth/token"
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert URI.decode_query(body) == %{
                 "grant_type" => "refresh_token",
                 "refresh_token" => data["refresh_token"],
                 "resource" => "https://api.openai.com/v1",
                 "client_id" => data["client_id"]
               }

        assert_receive :finish_refresh, 5_000

        Req.Test.json(conn, %{
          "access_token" => "next-access",
          "expires_in" => 3600,
          "refresh_token" => "next-refresh",
          "earliest_refresh_at" => DateTime.from_unix!(earliest) |> DateTime.to_iso8601()
        })
      end)

      task = Task.async(fn -> Auth.get_bearer_token(opts) end)
      assert_receive :refresh_started, 5_000
      waiter = Task.async(fn -> Auth.get_bearer_token(opts) end)
      send(task.pid, :finish_refresh)
      assert Task.await(task) == {:ok, "next-access"}
      assert Task.await(waiter) == {:ok, "next-access"}
      persisted = Ash.get!(LlmProvider, provider.id, actor: actor).auth_data
      assert persisted["expires_at"] > earliest
      assert persisted["earliest_refresh_at"] == earliest
      assert persisted["scopes"] == data["scopes"]
      assert persisted["refresh_token"] == "next-refresh"
      assert persisted["client_id"] == data["client_id"]
      assert persisted["ext_agent_host_id"] == data["ext_agent_host_id"]
      OpenAIOAuthCache.clear()
      assert Auth.get_bearer_token(opts) == {:ok, "next-access"}
    end

    test "does not refresh before earliest_refresh_at, even if expiration is near or already past",
         %{owner: owner, provider: provider, opts: opts, data: data} do
      now = System.system_time(:second)
      data = Map.merge(data, %{"earliest_refresh_at" => now + 600, "expires_at" => now + 50})
      saved = Ash.update!(provider, %{auth_data: data}, action: :update, actor: owner)
      assert Auth.get_bearer_token(opts) == {:ok, "current-private"}

      Ash.update!(saved, %{auth_data: Map.put(data, "expires_at", now - 1)},
        action: :update,
        actor: owner
      )

      assert {:error, message, %{retryable: true}} = Auth.get_bearer_token_with_meta(opts)
      assert message =~ "cannot be refreshed yet"
    end

    test "checks sharing before resolving a bearer and can renew on behalf of an authorized recipient",
         %{provider: provider, owner: owner, opts: opts} do
      %{user: recipient} = user_fixture()
      recipient_opts = %{opts | actor_id: recipient.id}
      assert {:error, _} = Auth.get_bearer_token(recipient_opts)
      %{group: group} = user_group_fixture(%{users: [owner, recipient]})
      cfg = create_configuration!(owner, provider: provider)
      share_configuration!(owner, cfg, group)

      Req.Test.expect(OpenAIOAuth, fn conn ->
        Req.Test.json(conn, %{
          "access_token" => "shared",
          "refresh_token" => "next",
          "expires_in" => 3600
        })
      end)

      assert {:ok, "shared"} = Auth.get_bearer_token(recipient_opts)
      assert {:ok, "shared"} = Auth.get_bearer_token(opts)
      assert Ash.get!(LlmProvider, provider.id, actor: owner).auth_data["refresh_token"] == "next"
    end

    test "a manual reauthorization wins over a late refresh response", %{
      provider: provider,
      owner: actor,
      opts: opts
    } do
      replacement = chatgpt_credentials(%{"access_token" => "manual"})

      Req.Test.expect(OpenAIOAuth, fn conn ->
        Ash.update!(provider, %{auth_data: replacement}, action: :update, actor: actor)

        Req.Test.json(conn, %{
          "access_token" => "late",
          "refresh_token" => "late-refresh",
          "expires_in" => 3600
        })
      end)

      assert {:error, _} = Auth.get_bearer_token(opts)
      assert {:ok, "manual"} = Auth.get_bearer_token(opts)
      assert Ash.get!(LlmProvider, provider.id, actor: actor).auth_data == replacement
    end

    test "invalid grant or loss of plan consent clears unusable credentials but not the registration",
         %{owner: owner, provider: provider, opts: opts, data: data} do
      for response <- [:invalid_grant, :no_scope] do
        Ash.update!(Ash.get!(LlmProvider, provider.id, actor: owner), %{auth_data: data},
          action: :update,
          actor: owner
        )

        Req.Test.expect(OpenAIOAuth, fn conn ->
          case response do
            :invalid_grant ->
              Req.Test.json(Plug.Conn.put_status(conn, 400), %{"error" => "invalid_grant"})

            :no_scope ->
              Req.Test.json(conn, %{
                "access_token" => "no-plan",
                "refresh_token" => "no-plan-rt",
                "expires_in" => 3600,
                "scope" => "openid"
              })
          end
        end)

        assert {:error, msg, %{retryable: false}} = Auth.get_bearer_token_with_meta(opts)
        assert msg =~ "Sign in with ChatGPT"
        provider = Ash.get!(LlmProvider, provider.id, actor: owner, load: [:credentials_present])

        assert provider.auth_data ==
                 Map.take(data, ~w(version client_id ext_agent_host_id subject))

        assert provider.credentials_present == []
        assert {:error, ^msg, _} = Auth.get_bearer_token_with_meta(opts)
      end
    end

    test "temporary failures and malformed success do not publish unpersisted access or echo credentials",
         %{owner: actor, provider: provider, opts: opts, data: data} do
      Req.Test.expect(OpenAIOAuth, fn conn ->
        Req.Test.json(Plug.Conn.put_status(conn, 503), %{
          "error_description" => data["refresh_token"]
        })
      end)

      assert {:error, message, %{retryable: true}} = Auth.get_bearer_token_with_meta(opts)
      refute message =~ "refresh-private"

      Req.Test.expect(OpenAIOAuth, fn conn ->
        Req.Test.json(conn, %{"access_token" => "invalid", "expires_in" => 3600})
      end)

      assert {:error, _} = Auth.get_bearer_token(opts)
      assert Ash.get!(LlmProvider, provider.id, actor: actor).auth_data == data
    end
  end

  describe "concurrent refreshes for one provider" do
    setup do
      %{user: actor} = user_fixture()

      provider =
        create_provider!(actor,
          type: :responses,
          auth_method: :openai_oauth_refresh_token,
          auth_data: %{"refresh_token" => "rt_initial"}
        )

      %{opts: oauth_options(provider)}
    end

    test "a caller timing out does not send a second refresh request", %{opts: opts} do
      put_app_env(:openai_oauth, lock_timeout_ms: 0)
      parent = self()

      Req.Test.expect(OpenAIOAuth, 1, fn conn ->
        send(parent, {:refreshing, self()})
        assert_receive :complete_refresh, 5_000
        Req.Test.json(conn, %{"access_token" => "at_shared", "refresh_token" => "rt_rotated"})
      end)

      owner = Task.async(fn -> Auth.get_bearer_token(opts) end)
      assert_receive {:refreshing, request}, 5_000

      assert {:error, _, %{retryable: true, error_kind: "timeout"}} =
               Auth.get_bearer_token_with_meta(opts)

      send(request, :complete_refresh)
      assert Task.await(owner) == {:ok, "at_shared"}
      assert Auth.get_bearer_token(opts) == {:ok, "at_shared"}
    end

    @tag :whitebox
    test "a waiting caller reuses the published access token", %{opts: opts} do
      assert_waiter_uses_latest(opts, 3600, "at_first")
    end

    @tag :whitebox
    test "a waiting caller needing another refresh uses the rotated token", %{opts: opts} do
      assert_waiter_uses_latest(opts, 1, "at_next")
    end
  end

  defp assert_waiter_uses_latest(opts, expires_in, expected) do
    parent = self()

    Req.Test.expect(OpenAIOAuth, fn conn ->
      send(parent, {:refreshing, self()})
      assert_receive :complete_refresh, 5_000

      Req.Test.json(conn, %{
        "access_token" => "at_first",
        "expires_in" => expires_in,
        "refresh_token" => "rt_rotated"
      })
    end)

    if expected == "at_next" do
      Req.Test.expect(OpenAIOAuth, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert URI.decode_query(body)["refresh_token"] == "rt_rotated"
        Req.Test.json(conn, %{"access_token" => "at_next"})
      end)
    end

    owner = Task.async(fn -> Auth.get_bearer_token(opts) end)
    assert_receive {:refreshing, request}, 5_000

    waiter =
      Task.async(fn ->
        receive do
          :start -> Auth.get_bearer_token(opts)
        end
      end)

    # Do not release the first exchange until the second caller has missed the cache.
    mfa = {:global, :trans, 4}
    :erlang.trace_pattern(mfa, true, [:local])
    on_exit(fn -> :erlang.trace_pattern(mfa, false, [:local]) end)
    :erlang.trace(waiter.pid, true, [:call, :arity])
    send(waiter.pid, :start)
    assert_receive {:trace, _, :call, ^mfa}, 5_000
    send(request, :complete_refresh)

    assert Task.await(owner) == {:ok, "at_first"}
    assert Task.await(waiter) == {:ok, expected}
  end

  test "keeps cached tokens after the caller process exits" do
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))
    opts = codex_options(refresh_token)
    test_pid = self()

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      Req.Test.json(conn, %{
        "access_token" => "at_from_task",
        "expires_in" => 3600
      })
    end)

    task =
      Task.async(fn ->
        receive do
          :continue -> Auth.get_bearer_token(opts)
        end
      end)

    Req.Test.allow(OpenAIOAuth, test_pid, task.pid)
    send(task.pid, :continue)

    assert Task.await(task) == {:ok, "at_from_task"}
    refute Process.alive?(task.pid)

    assert :ets.info(OpenAIOAuthCache.table(), :owner) ==
             Process.whereis(OpenAIOAuthCache)

    assert Auth.get_bearer_token(opts) == {:ok, "at_from_task"}
  end

  test "uses rotated refresh token on subsequent refresh" do
    %{user: actor} = user_fixture()
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))
    refresh_token_2 = "rt_2_" <> Integer.to_string(System.unique_integer([:positive]))
    refresh_token_3 = "rt_3_" <> Integer.to_string(System.unique_integer([:positive]))

    provider =
      LlmProvider
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Responses OAuth (short lived)",
          type: :responses,
          auth_method: :openai_oauth_refresh_token,
          base_url: "https://api.openai.com/v1",
          auth_data: %{"refresh_token" => refresh_token}
        },
        actor: actor
      )
      |> Ash.create!()

    Req.Test.expect(OpenAIOAuth, 2, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)

      call = Process.get(:openai_oauth_calls, 0)
      Process.put(:openai_oauth_calls, call + 1)

      if call == 0 do
        assert params["refresh_token"] == refresh_token

        Req.Test.json(conn, %{
          "access_token" => "at_1",
          "refresh_token" => refresh_token_2,
          "expires_in" => 1
        })
      else
        assert params["refresh_token"] == refresh_token_2

        Req.Test.json(conn, %{
          "access_token" => "at_2",
          "refresh_token" => refresh_token_3,
          "expires_in" => 3600
        })
      end
    end)

    assert Auth.get_bearer_token(oauth_options(provider)) == {:ok, "at_1"}
    assert Auth.get_bearer_token(oauth_options(provider)) == {:ok, "at_2"}

    reloaded_provider = Ash.get!(LlmProvider, provider.id, actor: actor)
    assert reloaded_provider.auth_data["refresh_token"] == refresh_token_3
  end

  test "returns error on refresh failure" do
    %{user: actor} = user_fixture()
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))

    provider =
      LlmProvider
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Responses OAuth (broken)",
          type: :responses,
          auth_method: :openai_oauth_refresh_token,
          base_url: "https://api.openai.com/v1",
          auth_data: %{"refresh_token" => refresh_token}
        },
        actor: actor
      )
      |> Ash.create!()

    Req.Test.stub(OpenAIOAuth, fn conn ->
      body = Jason.encode!(%{"error_description" => "invalid_grant"})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(400, body)
    end)

    assert {:error, message} =
             Auth.get_bearer_token(oauth_options(provider))

    assert message =~ "status 400"
    assert message =~ "invalid_grant"
  end

  test "returns retryable metadata on transport refresh failure" do
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, message, meta} = Auth.get_bearer_token_with_meta(codex_options(refresh_token))

    assert message =~ "OAuth token refresh failed"
    assert meta.retryable == true
    assert meta.error_kind == "timeout"
  end

  for status <- [503, 504, 507, 520] do
    @status status

    test "returns retryable metadata on transient refresh HTTP #{status}" do
      refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))

      Req.Test.expect(OpenAIOAuth, 1, fn conn ->
        Plug.Conn.send_resp(conn, @status, "Request failed")
      end)

      assert {:error, message, meta} =
               Auth.get_bearer_token_with_meta(codex_options(refresh_token))

      assert message =~ "OAuth token refresh failed (status #{@status})"
      assert meta.status_code == @status
      assert meta.error_kind == "http"
      assert meta.retryable == true
    end
  end

  test "uses refresh token auth method in Auth.get_bearer_token/1" do
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))

    Req.Test.stub(OpenAIOAuth, fn conn ->
      Req.Test.json(conn, %{
        "access_token" => "at_from_auth",
        "refresh_token" => "rt_rotated",
        "expires_in" => 3600
      })
    end)

    assert Auth.get_bearer_token(codex_options(refresh_token)) == {:ok, "at_from_auth"}
  end

  test "uses the latest stored refresh token on a cache miss" do
    %{user: actor} = user_fixture()
    refresh_token_db = "rt_db_" <> Integer.to_string(System.unique_integer([:positive]))

    provider =
      LlmProvider
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Responses OAuth (stored token)",
          type: :responses,
          auth_method: :openai_oauth_refresh_token,
          base_url: "https://api.openai.com/v1",
          auth_data: %{"refresh_token" => refresh_token_db}
        },
        actor: actor
      )
      |> Ash.create!()

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)

      assert params["refresh_token"] == refresh_token_db

      Req.Test.json(conn, %{
        "access_token" => "at_1",
        "refresh_token" => "rt_2",
        "expires_in" => 3600
      })
    end)

    assert Auth.get_bearer_token(oauth_options(provider)) == {:ok, "at_1"}
  end

  test "responses provider forwards OAuth refresh retry metadata to common generation errors" do
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))
    parent = self()
    opts = codex_options(refresh_token)

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert :ok =
             Responses.stream_generate(
               %{
                 context: %{
                   provider_type: "responses",
                   provider_auth_method: "openai_oauth_refresh_token",
                   provider_id: opts.provider_id,
                   owner_id: opts.actor_id
                 },
                 request_payload: %{"model" => "gpt-4.1", "input" => []}
               },
               fn event -> send(parent, {:provider_event, event}) end
             )

    assert_receive {:provider_event, {:response_error, error}}, 1_000

    assert error.error_text =~ "OAuth token refresh failed"
    assert error.retryable == true
    assert error.error_kind == "timeout"
    assert error.raw_request == %{"model" => "gpt-4.1", "input" => []}
  end
end
