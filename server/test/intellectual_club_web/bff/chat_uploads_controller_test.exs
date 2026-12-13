defmodule IntellectualClubWeb.Bff.ChatUploadsControllerTest do
  @moduledoc """
  BFF chunked chat upload tests.
  """

  use IntellectualClubWeb.ConnCase, async: false
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Files.UploadStaging

  test "POST /api/bff/chat-uploads/:chat_id rejects files above the bot size limit", %{
    conn: conn
  } do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)

    bot =
      create_artifact_bot!(actor, "Tiny upload bot", max_file_size_bytes: 4)

    chat =
      Chat
      |> Ash.Changeset.for_create(
        :create,
        %{note: "", bot_id: bot.id},
        actor: actor
      )
      |> Ash.create!(actor: actor)

    conn =
      post(conn, ~p"/api/bff/chat-uploads/#{chat.id}", %{
        "filename" => "big.txt",
        "mime_type" => "text/plain",
        "size_bytes" => 5
      })

    payload = json_response(conn, 422)
    assert payload["error"] == ~s(File "big.txt" exceeds the maximum size of 4 B.)
  end

  test "POST /api/bff/chat-uploads/:chat_id validates against a requested configuration", %{
    conn: conn
  } do
    %{user: actor, password: password} = user_fixture()
    %{user: stranger} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)

    text_only = create_configuration!(actor)
    with_images = create_configuration!(actor, supports_image_input: true)
    foreign = create_configuration!(stranger, supports_image_input: true)
    chat = create_empty_chat!(actor, llm_configuration_id: text_only.id)
    image = %{"filename" => "pic.png", "mime_type" => "image/png", "size_bytes" => 10}

    assert json_response(post(conn, ~p"/api/bff/chat-uploads/#{chat.id}", image), 422)["error"] ==
             "File uploads are disabled for the current bot and configuration."

    payload =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> post(
        ~p"/api/bff/chat-uploads/#{chat.id}",
        Map.put(image, "llm_configuration_id", with_images.id)
      )
      |> json_response(200)

    assert get_in(payload, ["upload", "status"]) == "uploading"

    for configuration_id <- [foreign.id, "latest"] do
      conn =
        build_conn()
        |> sign_in_conn(actor.username, password)
        |> post(
          ~p"/api/bff/chat-uploads/#{chat.id}",
          Map.put(image, "llm_configuration_id", configuration_id)
        )

      assert json_response(conn, 422)["error"] == "Configuration is invalid or not accessible."
    end
  end

  test "native audio requires both a configuration opt-in and an adapter that supports it", %{
    conn: conn
  } do
    %{user: actor} = fixture = user_fixture()

    audio =
      create_configuration!(actor,
        provider_attrs: [type: :openrouter_chat_completion],
        supports_audio_input: true
      )

    images = create_configuration!(actor, supports_image_input: true)
    unsupported = create_configuration!(actor, supports_audio_input: true)
    chat = create_empty_chat!(actor, llm_configuration_id: audio.id)
    path = ~p"/api/bff/chat-uploads/#{chat.id}"
    attrs = %{"filename" => "clip.wav", "mime_type" => "audio/wav", "size_bytes" => 9}

    upload = conn |> sign_in_conn(fixture) |> post(path, attrs) |> json_response(200)
    assert get_in(upload, ["upload", "status"]) == "uploading"

    for rejected <- [
          Map.put(attrs, "mime_type", "image/png"),
          Map.put(attrs, "mime_type", "video/mp4"),
          Map.put(attrs, "llm_configuration_id", images.id),
          Map.put(attrs, "llm_configuration_id", unsupported.id)
        ] do
      assert %{"error" => _} =
               build_conn() |> sign_in_conn(fixture) |> post(path, rejected) |> json_response(422)
    end

    upload_id = get_in(upload, ["upload", "upload_id"])

    assert {:ok, _} =
             IntellectualClub.Chat.Uploads.append_chunk(chat.id, upload_id, 0, "not audio", actor)

    policy = IntellectualClub.Chat.UploadPolicy.load_for_chat(chat.id, actor)

    assert {:error, "The attached audio file is invalid or unsupported."} =
             IntellectualClub.Chat.Uploads.materialize_uploads(chat.id, [upload_id], actor,
               policy: policy
             )

    assert {:ok, _} = IntellectualClub.Chat.Uploads.abort_upload(chat.id, upload_id, actor)
  end

  test "chunk upload tracks progress and rejects wrong offsets", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    bot = create_artifact_bot!(actor, "Chunk bot")

    chat =
      Chat
      |> Ash.Changeset.for_create(
        :create,
        %{note: "", bot_id: bot.id},
        actor: actor
      )
      |> Ash.create!(actor: actor)

    upload = create_upload!(conn, chat.id, "hello.txt", "text/plain", 11)

    conn =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-upload-offset", "0")
      |> put(~p"/api/bff/chat-uploads/#{chat.id}/#{upload["upload_id"]}/chunk", "hello ")

    payload = json_response(conn, 200)
    assert get_in(payload, ["upload", "uploaded_bytes"]) == 6
    assert get_in(payload, ["upload", "status"]) == "uploading"

    conn =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-upload-offset", "0")
      |> put(~p"/api/bff/chat-uploads/#{chat.id}/#{upload["upload_id"]}/chunk", "oops")

    payload = json_response(conn, 409)
    assert payload["next_offset"] == 6

    conn =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-upload-offset", "6")
      |> put(~p"/api/bff/chat-uploads/#{chat.id}/#{upload["upload_id"]}/chunk", "world")

    payload = json_response(conn, 200)
    assert get_in(payload, ["upload", "uploaded_bytes"]) == 11
    assert get_in(payload, ["upload", "status"]) == "uploaded"
  end

  test "DELETE /api/bff/chat-uploads/:chat_id/:upload_id removes the staged file", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    bot = create_artifact_bot!(actor, "Abort cleanup bot")

    chat =
      Chat
      |> Ash.Changeset.for_create(
        :create,
        %{note: "", bot_id: bot.id},
        actor: actor
      )
      |> Ash.create!(actor: actor)

    upload = create_upload!(conn, chat.id, "cleanup.txt", "text/plain", 5)
    upload_path = UploadStaging.chat_upload_path(upload["upload_id"])

    assert File.exists?(upload_path)

    conn =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> delete(~p"/api/bff/chat-uploads/#{chat.id}/#{upload["upload_id"]}")

    payload = json_response(conn, 200)
    assert get_in(payload, ["upload", "status"]) == "aborted"
    refute File.exists?(upload_path)
  end

  test "oversized chunk is rejected without advancing upload progress", %{conn: conn} do
    %{user: actor, password: password} = user_fixture()
    conn = sign_in_conn(conn, actor.username, password)
    bot = create_artifact_bot!(actor, "Oversized chunk bot")

    chat =
      Chat
      |> Ash.Changeset.for_create(
        :create,
        %{note: "", bot_id: bot.id},
        actor: actor
      )
      |> Ash.create!(actor: actor)

    upload =
      create_upload!(conn, chat.id, "large.bin", "application/octet-stream", 6 * 1024 * 1024)

    oversized_chunk = :binary.copy(<<0>>, upload["chunk_size_bytes"] + 1)

    conn =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-upload-offset", "0")
      |> put(~p"/api/bff/chat-uploads/#{chat.id}/#{upload["upload_id"]}/chunk", oversized_chunk)

    payload = json_response(conn, 422)
    assert payload["error"] == "Upload chunk exceeds the allowed chunk size."

    conn =
      build_conn()
      |> sign_in_conn(actor.username, password)
      |> get(~p"/api/bff/chat-uploads/#{chat.id}/#{upload["upload_id"]}")

    payload = json_response(conn, 200)
    assert get_in(payload, ["upload", "uploaded_bytes"]) == 0
    assert get_in(payload, ["upload", "status"]) == "uploading"
  end

  defp create_upload!(conn, chat_id, filename, mime_type, size_bytes) do
    conn =
      post(conn, ~p"/api/bff/chat-uploads/#{chat_id}", %{
        "filename" => filename,
        "mime_type" => mime_type,
        "size_bytes" => size_bytes
      })

    json_response(conn, 200)["upload"]
  end
end
