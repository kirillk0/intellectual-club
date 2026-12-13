defmodule IntellectualClubWeb.OutletController do
  @moduledoc """
  Outlet runner API (HTTP long polling + device-flow pairing).

  The runner endpoints (`poll`, `complete`, `pair_start`, `pair_poll`) are authenticated
  with a bearer token stored in a `ToolInstance` of type `outlet`.

  Pair approval is performed by an authenticated user session.
  """

  use IntellectualClubWeb, :controller

  require Logger

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.BackgroundTasks
  alias IntellectualClub.Chat.ContentFiles
  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Files
  alias IntellectualClub.Files.UploadStaging
  alias IntellectualClub.Outlets.{Auth, Pairing, Runtime}
  alias IntellectualClub.Secrets.Resolver, as: SecretResolver
  alias IntellectualClub.Tools.Discovery
  alias IntellectualClub.Tools.Drivers.Outlet, as: OutletDriver
  alias IntellectualClubWeb.Bff.Helpers
  alias IntellectualClubWeb.Bff.ImageControllerHelpers
  alias IntellectualClubWeb.RequestLimits

  @body_read_length_bytes 1 * 1024 * 1024

  def metadata(conn, _params) do
    payload = conn.body_params || %{}
    token = extract_token(conn, payload)
    tool_instance = Auth.tool_instance_for_token(token)

    if tool_instance == nil do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "Unauthorized."})
    else
      json(conn, %{
        status: "ok",
        metadata: %{
          tool_instance: %{
            id: tool_instance.id,
            type: tool_instance.type,
            name: tool_instance.name
          }
        }
      })
    end
  end

  def poll(conn, _params) do
    payload = conn.body_params || %{}
    token = extract_token(conn, payload)
    tool_instance = Auth.tool_instance_for_token(token)

    if tool_instance == nil do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "Unauthorized."})
    else
      case with_runtime(fn -> Runtime.poll(tool_instance, payload) end) do
        {:ok, {:ok, %{} = response}} ->
          json(conn, response)

        {:ok, {:error, :runner_already_active}} ->
          conn
          |> put_status(:conflict)
          |> json(%{error: "Runner already connected."})

        {:error, :runtime_unavailable} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime is unavailable."})

        {:error, {:runtime_timeout, reason}} ->
          log_runtime_error(:poll, conn, payload, tool_instance, reason)

          conn
          |> put_status(:gateway_timeout)
          |> json(%{error: "Outlet runtime timed out."})

        {:error, {:runtime_exit, reason}} ->
          log_runtime_error(:poll, conn, payload, tool_instance, reason)

          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime failed."})

        {:error, {:runtime_exception, exception}} ->
          log_runtime_error(:poll, conn, payload, tool_instance, exception)

          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime failed."})
      end
    end
  end

  def complete(conn, _params) do
    payload = conn.body_params || %{}
    token = extract_token(conn, payload)
    tool_instance = Auth.tool_instance_for_token(token)

    if tool_instance == nil do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "Unauthorized."})
    else
      call_id =
        payload
        |> Map.get("call_id", "")
        |> to_string()
        |> String.trim()

      if call_id == "" do
        conn
        |> put_status(:bad_request)
        |> json(%{error: "call_id is required."})
      else
        running_call =
          case with_runtime(fn -> Runtime.fetch_running_call(tool_instance, call_id) end) do
            {:ok, {:ok, %{} = call}} -> call
            _other -> nil
          end

        _ = maybe_log_large_complete_payload(conn, payload, tool_instance, call_id)

        case with_runtime(fn ->
               Runtime.complete(tool_instance, Map.put(payload, "call_id", call_id))
             end) do
          {:ok, :ok} ->
            _ = maybe_sync_auto_discovery(tool_instance, running_call, payload)
            json(conn, %{status: "ok"})

          {:ok, {:error, :not_found}} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "Call not found."})

          {:ok, {:error, :runner_already_active}} ->
            conn
            |> put_status(:conflict)
            |> json(%{error: "Runner already connected."})

          {:error, :runtime_unavailable} ->
            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "Outlet runtime is unavailable."})

          {:error, {:runtime_timeout, reason}} ->
            log_runtime_error(:complete, conn, payload, tool_instance, reason)

            conn
            |> put_status(:gateway_timeout)
            |> json(%{error: "Outlet runtime timed out."})

          {:error, {:runtime_exit, reason}} ->
            log_runtime_error(:complete, conn, payload, tool_instance, reason)

            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "Outlet runtime failed."})

          {:error, {:runtime_exception, exception}} ->
            log_runtime_error(:complete, conn, payload, tool_instance, exception)

            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "Outlet runtime failed."})
        end
      end
    end
  end

  def upload_file(conn, %{"call_id" => call_id} = params) do
    payload = params
    token = extract_token(conn, payload)
    tool_instance = Auth.tool_instance_for_token(token)

    if tool_instance == nil do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "Unauthorized."})
    else
      with {:ok, :foreground, _execution_context} <- outlet_call_context(tool_instance, call_id),
           {:ok, conn, file} <- persist_outlet_upload(conn, payload),
           {:ok, :ok} <-
             with_runtime(fn -> Runtime.register_uploaded_file(tool_instance, call_id, file) end) do
        json(conn, %{
          file: %{
            file_id: file.id,
            file_external_id: file.external_id,
            filename: file.filename,
            mime_type: file.mime_type,
            size_bytes: file.size_bytes,
            sha256: file.sha256,
            is_image: Media.image_mime_type?(file.mime_type)
          }
        })
      else
        {:ok, :background, _execution_context} ->
          conn
          |> put_status(:forbidden)
          |> json(%{error: "File uploads are not supported for background outlet tasks."})

        result when result in [{:error, :not_found}, {:ok, {:error, :not_found}}] ->
          conn
          |> put_status(:not_found)
          |> json(%{error: "Call not found."})

        {:error, :runtime_unavailable} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime is unavailable."})

        {:error, {:runtime_timeout, _reason}} ->
          conn
          |> put_status(:gateway_timeout)
          |> json(%{error: "Outlet runtime timed out."})

        {:error, {:runtime_exit, _reason}} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime failed."})

        {:error, {:runtime_exception, _exception}} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime failed."})

        {:error, %Plug.Conn{} = conn, message} when is_binary(message) ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: message})

        {:error, %Plug.Conn{} = conn, error} ->
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: inspect(error)})
      end
    end
  end

  def download_file(conn, %{"call_id" => call_id, "file_id" => file_external_id} = params) do
    payload = params
    token = extract_token(conn, payload)
    tool_instance = Auth.tool_instance_for_token(token)

    if tool_instance == nil do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "Unauthorized."})
    else
      case outlet_call_context(tool_instance, call_id) do
        {:ok, _mode, execution_context} ->
          case ContentFiles.load_path_for_execution(file_external_id, execution_context) do
            {:ok, {_content, file, path}} ->
              disposition =
                if Media.image_mime_type?(file.mime_type), do: :inline, else: :attachment

              ImageControllerHelpers.send_file_path(conn, file, path, disposition: disposition)

            {:error, _reason} ->
              conn
              |> put_status(:not_found)
              |> json(%{error: "File not found."})
          end

        {:error, :not_found} ->
          conn
          |> put_status(:not_found)
          |> json(%{error: "Call not found."})

        {:error, :runtime_unavailable} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime is unavailable."})

        {:error, {:runtime_timeout, _reason}} ->
          conn
          |> put_status(:gateway_timeout)
          |> json(%{error: "Outlet runtime timed out."})

        {:error, {:runtime_exit, _reason}} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime failed."})

        {:error, {:runtime_exception, _exception}} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime failed."})
      end
    end
  end

  def fetch_secret(conn, %{"call_id" => call_id, "name" => name} = params) do
    token = extract_token(conn, params)
    tool_instance = Auth.tool_instance_for_token(token)

    if tool_instance == nil do
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "Unauthorized."})
    else
      case outlet_call_context(tool_instance, call_id) do
        {:ok, _mode, execution_context} ->
          case SecretResolver.resolve_selected(tool_instance, [name], execution_context) do
            {:ok, %{^name => value}} ->
              json(conn, %{name: name, value: value})

            {:ok, values} ->
              normalized_name = name |> to_string() |> String.trim()

              case Map.fetch(values, normalized_name) do
                {:ok, value} -> json(conn, %{name: normalized_name, value: value})
                :error -> render_secret_not_found(conn)
              end

            {:error, _message} ->
              render_secret_not_found(conn)
          end

        {:error, :not_found} ->
          conn |> put_status(:not_found) |> json(%{error: "Call not found."})

        {:error, :runtime_unavailable} ->
          conn
          |> put_status(:service_unavailable)
          |> json(%{error: "Outlet runtime is unavailable."})

        {:error, {:runtime_timeout, _reason}} ->
          conn |> put_status(:gateway_timeout) |> json(%{error: "Outlet runtime timed out."})

        {:error, {:runtime_exit, _reason}} ->
          conn |> put_status(:service_unavailable) |> json(%{error: "Outlet runtime failed."})

        {:error, {:runtime_exception, _exception}} ->
          conn |> put_status(:service_unavailable) |> json(%{error: "Outlet runtime failed."})
      end
    end
  end

  defp render_secret_not_found(conn) do
    conn
    |> put_status(:not_found)
    |> json(%{error: "Secret not found."})
  end

  defp outlet_call_context(tool_instance, call_id) do
    runtime_result =
      with_runtime(fn -> Runtime.fetch_running_call(tool_instance, call_id) end)

    case runtime_result do
      {:ok, {:ok, %{operation: "execute", execution_context: context}}} ->
        {:ok, :foreground, context}

      {:ok, {:ok, %{execution_context: context}}} ->
        {:ok, :background, context}

      {:ok, {:error, :not_found}} ->
        background_call_context(tool_instance, call_id)

      {:error, _reason} = runtime_error ->
        case background_call_context(tool_instance, call_id) do
          {:error, :not_found} -> runtime_error
          result -> result
        end
    end
  end

  defp background_call_context(tool_instance, call_id) do
    with {:ok, context} <- BackgroundTasks.fetch_outlet_execution_context(tool_instance, call_id) do
      {:ok, :background, context}
    end
  end

  defp maybe_log_large_complete_payload(conn, payload, tool_instance, call_id)
       when is_map(payload) do
    # This endpoint is commonly hit with huge stdout/stderr payloads from tools.
    # Logging size metrics helps diagnose delivery failures (e.g., body limits,
    # connection resets) without dumping sensitive contents.
    content_length =
      conn
      |> get_req_header("content-length")
      |> List.first()
      |> parse_optional_int()

    result_text_bytes =
      payload
      |> Map.get("result_text", "")
      |> to_string()
      |> byte_size()

    result_raw = Map.get(payload, "result_raw")
    result_raw = if is_map(result_raw), do: result_raw, else: %{}

    stdout_bytes =
      case Map.get(result_raw, "stdout") do
        value when is_binary(value) -> byte_size(value)
        _ -> 0
      end

    stderr_bytes =
      case Map.get(result_raw, "stderr") do
        value when is_binary(value) -> byte_size(value)
        _ -> 0
      end

    threshold_bytes = 500_000

    if (is_integer(content_length) and content_length >= threshold_bytes) or
         result_text_bytes >= threshold_bytes or stdout_bytes >= threshold_bytes or
         stderr_bytes >= threshold_bytes do
      tool_instance_id =
        case tool_instance do
          %{id: id} when is_integer(id) -> id
          _ -> nil
        end

      runner_id = Map.get(payload, "runner_id")

      runner_session_id =
        Map.get(payload, "runner_session_id")

      Logger.warning(
        "Outlet complete payload large tool_instance_id=#{inspect(tool_instance_id)} " <>
          "runner_id=#{inspect(runner_id)} runner_session_id=#{inspect(runner_session_id)} " <>
          "call_id=#{inspect(call_id)} content_length=#{inspect(content_length)} " <>
          "result_text_bytes=#{result_text_bytes} stdout_bytes=#{stdout_bytes} stderr_bytes=#{stderr_bytes}"
      )
    end
  end

  def pair_start(conn, _params) do
    payload = conn.body_params || %{}

    result = Pairing.start_pairing!(conn, payload)

    json(conn, %{
      status: "ok",
      device_code: result.device_code,
      user_code: result.user_code,
      verification_url: result.verification_url,
      expires_in: result.expires_in,
      interval: result.interval,
      suggested_tool_name: result.suggested_tool_name
    })
  end

  def pair_poll(conn, _params) do
    payload = conn.body_params || %{}

    device_code =
      payload
      |> Map.get("device_code", "")
      |> to_string()
      |> String.trim()

    case Pairing.poll_pairing!(device_code) do
      {:ok, %{} = response} ->
        json(conn, response)

      {:error, %{} = response} ->
        status =
          case Map.get(response, :error) do
            "Pairing is approved but token is missing." -> :internal_server_error
            _ -> :bad_request
          end

        conn
        |> put_status(status)
        |> json(response)
    end
  end

  def pair_approve(conn, _params) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      payload = conn.body_params || %{}

      user_code =
        payload
        |> Map.get("user_code", Map.get(payload, "code", ""))
        |> to_string()
        |> String.trim()

      tool_name =
        payload
        |> Map.get("tool_name", "")
        |> to_string()
        |> String.trim()

      case Pairing.approve_pairing!(user_code, actor, tool_name) do
        {:ok, %{tool_instance_id: tool_instance_id, tool_name: tool_name}} ->
          json(conn, %{status: "ok", tool_instance_id: tool_instance_id, tool_name: tool_name})

        {:error, message} ->
          {http_status, message} = normalize_pair_approve_error(message)

          conn
          |> put_status(http_status)
          |> json(%{error: message})
      end
    end
  end

  defp normalize_pair_approve_error(message) when is_binary(message) do
    case message do
      "Pairing code not found." -> {:not_found, message}
      "Pairing code expired." -> {:bad_request, message}
      "Pairing code is not pending." -> {:bad_request, message}
      "user_code is required." -> {:bad_request, message}
      other -> {:unprocessable_entity, other}
    end
  end

  defp with_runtime(fun) when is_function(fun, 0) do
    try do
      {:ok, fun.()}
    rescue
      exception ->
        {:error, {:runtime_exception, exception}}
    catch
      :exit, {:noproc, _} -> {:error, :runtime_unavailable}
      :exit, {:timeout, _} = reason -> {:error, {:runtime_timeout, reason}}
      :exit, :timeout = reason -> {:error, {:runtime_timeout, reason}}
      :exit, reason -> {:error, {:runtime_exit, reason}}
    end
  end

  defp log_runtime_error(kind, conn, payload, tool_instance, reason)
       when kind in [:poll, :complete] and is_map(payload) do
    tool_instance_id =
      case tool_instance do
        %{id: id} when is_integer(id) -> id
        _ -> nil
      end

    runner_id = Map.get(payload, "runner_id")

    runner_session_id =
      Map.get(payload, "runner_session_id")

    call_id = Map.get(payload, "call_id")

    content_length =
      conn
      |> get_req_header("content-length")
      |> List.first()
      |> parse_optional_int()

    Logger.warning(
      "Outlet runtime error kind=#{kind} tool_instance_id=#{inspect(tool_instance_id)} " <>
        "runner_id=#{inspect(runner_id)} runner_session_id=#{inspect(runner_session_id)} " <>
        "call_id=#{inspect(call_id)} content_length=#{inspect(content_length)} " <>
        "reason=#{inspect(reason)}"
    )
  end

  defp maybe_sync_auto_discovery(
         %{owner_id: owner_id, id: tool_instance_id} = tool_instance,
         %{function_name: "outlet.list_tools", auto_discovery: true},
         payload
       )
       when is_integer(owner_id) and is_map(payload) do
    actor = %User{id: owner_id}

    try do
      case normalize_outlet_status(payload) do
        "done" ->
          result_raw = normalize_result_raw(payload)

          case OutletDriver.discovered_tools_from_raw(result_raw) do
            {:ok, discovered} ->
              _ = Discovery.sync_discovered_functions!(tool_instance, discovered, actor)
              :ok

            {:error, message} ->
              _ = Discovery.record_discovery_error!(tool_instance, actor, message)
              :ok
          end

        _other ->
          error_text =
            payload
            |> Map.get("error_text", "")
            |> to_string()
            |> blank_to_default("Outlet discovery failed.")

          _ = Discovery.record_discovery_error!(tool_instance, actor, error_text)
          :ok
      end
    rescue
      exception ->
        Logger.warning(
          "Failed to sync outlet auto-discovery tool_instance_id=#{inspect(tool_instance_id)} " <>
            "error=#{Exception.message(exception)}"
        )

        :ok
    end
  end

  defp maybe_sync_auto_discovery(_tool_instance, _running_call, _payload), do: :ok

  defp normalize_outlet_status(payload) when is_map(payload) do
    payload
    |> Map.get("status", "done")
    |> to_string()
    |> String.trim()
    |> case do
      "error" -> "error"
      _ -> "done"
    end
  end

  defp normalize_result_raw(payload) when is_map(payload) do
    case Map.get(payload, "result_raw") do
      %{} = raw -> raw
      nil -> %{}
      other -> %{"result" => other}
    end
  end

  defp parse_optional_int(nil), do: nil

  defp parse_optional_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_optional_int(_other), do: nil

  defp blank_to_default(value, default) when is_binary(value) and is_binary(default) do
    if String.trim(value) == "", do: default, else: value
  end

  defp persist_outlet_upload(conn, payload) when is_map(payload) do
    with {:ok, conn, path, size_bytes} <- read_body_to_temp_file(conn) do
      try do
        with :ok <- require_non_empty_body(size_bytes),
             {:ok, filename} <- uploaded_filename(conn, payload),
             {:ok, mime_type} <- uploaded_mime_type(conn, payload),
             {:ok, file} <- Files.create_from_path(filename, mime_type, path) do
          {:ok, conn, file}
        else
          {:error, reason} -> {:error, conn, reason}
        end
      after
        _ = UploadStaging.cleanup_path(path)
      end
    end
  end

  defp read_body_to_temp_file(conn) do
    with {:ok, path} <- UploadStaging.new_temp_path(:outlet) do
      max_bytes = RequestLimits.max_body_length_bytes()

      case File.open(path, [:write, :binary], fn io ->
             read_body_to_file(conn, io, 0, max_bytes)
           end) do
        {:ok, {:ok, conn, size_bytes}} ->
          {:ok, conn, path, size_bytes}

        {:ok, {:error, conn, reason}} ->
          _ = UploadStaging.cleanup_path(path)
          {:error, conn, reason}

        {:error, reason} ->
          {:error, conn, "Failed to prepare upload storage: #{inspect(reason)}"}
      end
    else
      {:error, reason} ->
        {:error, conn, "Failed to prepare upload storage: #{inspect(reason)}"}
    end
  end

  defp read_body_to_file(conn, io, total_bytes, max_bytes) do
    case read_body(conn,
           length: @body_read_length_bytes,
           read_length: @body_read_length_bytes,
           read_timeout: 30_000
         ) do
      {:ok, chunk, conn} ->
        write_body_chunk(conn, io, total_bytes, chunk, max_bytes, false)

      {:more, chunk, conn} ->
        write_body_chunk(conn, io, total_bytes, chunk, max_bytes, true)

      {:error, reason} ->
        {:error, conn, "Failed to read request body: #{inspect(reason)}"}
    end
  end

  defp write_body_chunk(conn, io, total_bytes, chunk, max_bytes, more?) do
    next_total = total_bytes + byte_size(chunk)

    cond do
      next_total > max_bytes ->
        case drain_request_body(conn) do
          {:ok, conn} -> {:error, conn, "Request body is too large."}
          {:error, conn, reason} -> {:error, conn, reason}
        end

      true ->
        try do
          :ok = IO.binwrite(io, chunk)

          if more? do
            read_body_to_file(conn, io, next_total, max_bytes)
          else
            {:ok, conn, next_total}
          end
        rescue
          exception ->
            {:error, conn, "Failed to write uploaded file: #{Exception.message(exception)}"}
        catch
          :exit, reason ->
            {:error, conn, "Failed to write uploaded file: #{inspect(reason)}"}
        end
    end
  end

  defp drain_request_body(conn) do
    case read_body(conn,
           length: @body_read_length_bytes,
           read_length: @body_read_length_bytes,
           read_timeout: 30_000
         ) do
      {:ok, _chunk, conn} ->
        {:ok, conn}

      {:more, _chunk, conn} ->
        drain_request_body(conn)

      {:error, reason} ->
        {:error, conn, "Failed to read request body: #{inspect(reason)}"}
    end
  end

  defp require_non_empty_body(size_bytes) when is_integer(size_bytes) do
    if size_bytes > 0, do: :ok, else: {:error, "Request body is empty."}
  end

  defp uploaded_filename(conn, payload) do
    value =
      Map.get(payload, "filename") ||
        conn |> get_req_header("x-filename") |> List.first()

    case value |> to_string() |> String.trim() do
      "" -> {:error, "filename is required."}
      filename -> {:ok, filename}
    end
  end

  defp uploaded_mime_type(conn, payload) do
    header_content_type = conn |> get_req_header("content-type") |> List.first()

    value =
      Map.get(payload, "mime_type") ||
        header_content_type || "application/octet-stream"

    case value |> to_string() |> String.trim() do
      "" -> {:ok, "application/octet-stream"}
      mime_type -> {:ok, mime_type}
    end
  end

  defp extract_token(conn, payload) when is_map(payload) do
    auth =
      conn
      |> get_req_header("authorization")
      |> List.first()
      |> to_string()
      |> String.trim()

    token =
      if String.starts_with?(String.downcase(auth), "bearer ") do
        auth
        |> String.split(" ", parts: 2)
        |> List.last()
        |> to_string()
        |> String.trim()
      else
        ""
      end

    token =
      if token != "" do
        token
      else
        conn
        |> get_req_header("x-outlet-token")
        |> List.first()
        |> to_string()
        |> String.trim()
      end

    token =
      if token != "" do
        token
      else
        payload
        |> Map.get("token", "")
        |> to_string()
        |> String.trim()
      end

    token
  end
end
