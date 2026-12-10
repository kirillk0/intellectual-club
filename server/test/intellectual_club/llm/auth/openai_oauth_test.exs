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
          oauth_refresh_token: refresh_token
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

    assert OpenAIOAuth.get_access_token(refresh_token, provider_id: provider.id) == {:ok, "at_1"}

    reloaded_provider = Ash.get!(LlmProvider, provider.id, actor: actor)
    assert reloaded_provider.oauth_refresh_token == next_refresh_token

    assert OpenAIOAuth.get_access_token(refresh_token, provider_id: provider.id) == {:ok, "at_1"}
  end

  describe "concurrent refreshes for one provider" do
    setup do
      %{user: actor} = user_fixture()

      provider =
        create_provider!(actor,
          type: :responses,
          auth_method: :openai_oauth_refresh_token,
          oauth_refresh_token: "rt_initial"
        )

      %{opts: [provider_id: provider.id]}
    end

    test "a caller timing out does not send a second refresh request", %{opts: opts} do
      put_app_env(:openai_oauth, lock_timeout_ms: 0)
      parent = self()

      Req.Test.expect(OpenAIOAuth, 1, fn conn ->
        send(parent, {:refreshing, self()})
        assert_receive :complete_refresh, 5_000
        Req.Test.json(conn, %{"access_token" => "at_shared", "refresh_token" => "rt_rotated"})
      end)

      owner = Task.async(fn -> OpenAIOAuth.get_access_token("rt_initial", opts) end)
      assert_receive {:refreshing, request}, 5_000

      assert {:error, _, %{retryable: true, error_kind: "timeout"}} =
               OpenAIOAuth.get_access_token_with_meta("rt_initial", opts)

      send(request, :complete_refresh)
      assert Task.await(owner) == {:ok, "at_shared"}
      assert OpenAIOAuth.get_access_token("rt_initial", opts) == {:ok, "at_shared"}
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

    owner = Task.async(fn -> OpenAIOAuth.get_access_token("rt_initial", opts) end)
    assert_receive {:refreshing, request}, 5_000

    waiter =
      Task.async(fn ->
        receive do
          :start -> OpenAIOAuth.get_access_token("rt_initial", opts)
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
          :continue -> OpenAIOAuth.get_access_token(refresh_token)
        end
      end)

    Req.Test.allow(OpenAIOAuth, test_pid, task.pid)
    send(task.pid, :continue)

    assert Task.await(task) == {:ok, "at_from_task"}
    refute Process.alive?(task.pid)

    assert :ets.info(OpenAIOAuthCache.table(), :owner) ==
             Process.whereis(OpenAIOAuthCache)

    assert OpenAIOAuth.get_access_token(refresh_token) == {:ok, "at_from_task"}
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
          oauth_refresh_token: refresh_token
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

    assert OpenAIOAuth.get_access_token(refresh_token, provider_id: provider.id) == {:ok, "at_1"}
    assert OpenAIOAuth.get_access_token(refresh_token, provider_id: provider.id) == {:ok, "at_2"}

    reloaded_provider = Ash.get!(LlmProvider, provider.id, actor: actor)
    assert reloaded_provider.oauth_refresh_token == refresh_token_3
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
          oauth_refresh_token: refresh_token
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
             OpenAIOAuth.get_access_token(refresh_token, provider_id: provider.id)

    assert message =~ "status 400"
    assert message =~ "invalid_grant"
  end

  test "returns retryable metadata on transport refresh failure" do
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, message, meta} = OpenAIOAuth.get_access_token_with_meta(refresh_token)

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

      assert {:error, message, meta} = OpenAIOAuth.get_access_token_with_meta(refresh_token)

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

    assert Auth.get_bearer_token(%{
             auth_method: "openai_oauth_refresh_token",
             oauth_refresh_token: refresh_token
           }) == {:ok, "at_from_auth"}
  end

  test "prefers stored refresh token over caller input when provider_id is present" do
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
          oauth_refresh_token: refresh_token_db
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

    assert OpenAIOAuth.get_access_token("rt_arg", provider_id: provider.id) == {:ok, "at_1"}
  end

  test "responses provider forwards OAuth refresh retry metadata to common generation errors" do
    refresh_token = "rt_" <> Integer.to_string(System.unique_integer([:positive]))
    parent = self()

    Req.Test.expect(OpenAIOAuth, 1, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert :ok =
             Responses.stream_generate(
               %{
                 context: %{
                   provider_type: "responses",
                   provider_auth_method: "openai_oauth_refresh_token",
                   provider_oauth_refresh_token: refresh_token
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
