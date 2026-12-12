defmodule IntellectualClubWeb.Bff.AppTokensControllerTest do
  use IntellectualClubWeb.ConnCase, async: true

  alias IntellectualClub.Accounts.AppToken
  alias IntellectualClub.Repo

  @path "/api/bff/me/app-tokens"

  setup %{conn: conn} do
    owner = user_fixture()
    %{owner: owner.user, session: sign_in_conn(conn, owner)}
  end

  describe "session-only management" do
    test "returns plaintext only once and lists only the owner's active keys", %{
      session: session,
      owner: owner
    } do
      other = user_fixture(%{is_admin: true})
      response = post(session, @path, %{name: "  CLI  ", owner_id: other.user.id})
      assert get_resp_header(response, "cache-control") == ["no-store"]

      assert %{"app_token" => summary, "token" => "icapp_" <> _ = secret} =
               json_response(response, 201)

      assert %{"id" => id, "name" => "CLI", "created_at" => _} = summary
      assert map_size(summary) == 3
      assert get(session, @path) |> json_response(200) == %{"app_tokens" => [summary]}
      stored = Ash.get!(AppToken, id, actor: owner)
      assert byte_size(stored.api_key_hash) == 32
      refute inspect(stored) =~ secret

      other_session = sign_in_conn(build_conn(), other)
      assert get(other_session, @path) |> json_response(200) == %{"app_tokens" => []}
      assert delete(other_session, "#{@path}/#{id}").status == 404
      assert delete(session, "#{@path}/invalid").status == 404
      assert delete(session, "#{@path}/#{id}").status == 204
      assert delete(session, "#{@path}/#{id}").status == 404
      assert get(session, @path) |> json_response(200) == %{"app_tokens" => []}
    end

    test "requires a valid name and a CSRF-protected session", %{conn: conn, session: session} do
      assert get(conn, @path).status == 401

      for name <- [nil, 42, "  ", String.duplicate("a", 81)] do
        assert post(session, @path, %{name: name}).status == 422
      end

      assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
        session
        |> put_private(:plug_skip_csrf_protection, false)
        |> post(@path, %{name: "script"})
      end
    end

    test "an app token cannot manage keys or browser sessions, even with a cookie", %{
      session: session
    } do
      %{"app_token" => %{"id" => id}, "token" => token} =
        post(session, @path, %{name: "CLI"}) |> json_response(201)

      conn = bearer(session, token)
      assert get(conn, @path).status == 401
      assert post(conn, @path, %{name: "replacement"}).status == 401
      assert delete(conn, "#{@path}/#{id}").status == 401
      assert get(conn, "/api/bff/auth/bootstrap").status == 401

      for path <- ~w(auth/login auth/logout me/change-password) do
        assert post(conn, "/api/bff/" <> path, %{}).status == 401
      end
    end
  end

  describe "Bearer authentication" do
    test "revocation takes effect on the next BFF and JSON:API requests without affecting other credentials",
         %{session: session, owner: owner, conn: conn} do
      %{"app_token" => %{"id" => id}, "token" => first} =
        post(session, @path, %{name: "first"}) |> json_response(201)

      %{"token" => second} = post(session, @path, %{name: "second"}) |> json_response(201)
      first_conn = bearer(conn, first)
      response = get(first_conn, "/api/bff/me")
      assert json_response(response, 200)["user"]["id"] == owner.id
      assert get_resp_header(response, "set-cookie") == []
      assert response |> recycle() |> get("/api/bff/me") |> Map.fetch!(:status) == 401
      assert json_api_get(first_conn, "/api/ash/user-knowledge-blocks").status == 200
      assert json_api_get(first_conn, "/api/ash/users").status == 403
      assert delete(session, "#{@path}/#{id}").status == 204
      assert get(bearer(session, first), "/api/bff/me").status == 401
      assert json_api_get(first_conn, "/api/ash/user-knowledge-blocks").status == 401
      assert get(bearer(conn, second), "/api/bff/me").status == 200
      assert get(session, "/api/bff/me").status == 200
    end

    test "uses only the key's owner and accepts writes without CSRF", %{
      session: session,
      owner: owner
    } do
      %{"token" => token} = post(session, @path, %{name: "CLI"}) |> json_response(201)

      conn =
        build_conn()
        |> sign_in_conn(user_fixture())
        |> bearer(token)
        |> put_private(:plug_skip_csrf_protection, false)

      result = patch(conn, "/api/bff/me", %{preferred_theme: "dark"}) |> json_response(200)
      assert result["user"]["id"] == owner.id
      assert result["user"]["preferred_theme"] == "dark"
      assert get(conn, "/api/bff/chat-drafts/999999999").status == 404
    end

    test "uses current permissions and stops working after the owner is deleted", %{
      session: session,
      owner: owner,
      conn: conn
    } do
      %{user: admin} = user_fixture(%{is_admin: true})
      %{"token" => key} = post(session, @path, %{name: "CLI"}) |> json_response(201)
      bearer = bearer(conn, key)
      owner = Ash.update!(owner, %{is_admin: true}, action: :update, actor: admin)
      assert json_api_get(bearer, "/api/ash/users").status == 200
      password = "password-not-allowed"

      data = %{
        "type" => "users",
        "id" => to_string(owner.id),
        "attributes" => %{"password" => password, "password_confirmation" => password}
      }

      assert json_api_patch(bearer, "/api/ash/users/#{owner.id}/reset-password", %{"data" => data}).status ==
               403

      owner = Ash.update!(owner, %{is_admin: false}, action: :update, actor: admin)
      assert json_api_get(bearer, "/api/ash/users").status == 403
      Ash.destroy!(owner, action: :destroy, actor: admin)
      assert get(bearer, "/api/bff/me").status == 401
    end

    test "lookup failures are retryable and do not log the secret", %{session: session} do
      %{"token" => key} = post(session, @path, %{name: "CLI"}) |> json_response(201)
      original = Repo.put_dynamic_repo(:unavailable_for_this_request)

      try do
        {response, log} =
          ExUnit.CaptureLog.with_log(fn -> get(bearer(session, key), "/api/bff/me") end)

        refute log =~ key
        assert response.status == 503
        assert get_resp_header(response, "retry-after") == ["1"]
      after
        Repo.put_dynamic_repo(original)
      end
    end

    test "malformed or ambiguous credentials never fall back to the session", %{session: session} do
      for header <- ["Basic abc", "Bearer bad", "Bearer icapp_bad", "Bearer icapp_1_2", ""] do
        assert session
               |> put_req_header("authorization", header)
               |> get("/api/bff/me")
               |> Map.fetch!(:status) == 401
      end

      %{"token" => key} = post(session, @path, %{name: "CLI"}) |> json_response(201)
      conn = bearer(session, key)

      assert get(
               %{conn | req_headers: [{"authorization", "Bearer " <> key} | conn.req_headers]},
               "/api/bff/me"
             ).status == 401

      assert get(build_conn(), "/api/bff/me?api_key=#{key}").status == 401
    end
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)
end
