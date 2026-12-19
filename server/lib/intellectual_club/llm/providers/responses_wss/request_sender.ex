defmodule IntellectualClub.Llm.Providers.ResponsesWss.RequestSender do
  @moduledoc """
  Writes one Responses JSON message as masked WebSocket frames.

  Mint's text encoder requires a contiguous binary and buffers the whole
  compressed frame. Keep the negotiated compressor and frame helpers here,
  feeding the socket one fragment at a time instead.
  """

  alias Mint.WebSocket
  alias Mint.WebSocket.{Extension, Frame, PerMessageDeflate}

  @chunk_bytes 256 * 1024

  @spec write(WebSocket.t(), map(), acc, (acc, iodata() -> {:ok, acc} | {:error, acc, term()})) ::
          {:ok, acc} | {:error, term()} | {:error, acc, term()}
        when acc: term()
  def write(websocket, payload, conn, send_frame) do
    with {:ok, json} <- Jason.encode_to_iodata(payload),
         {:ok, compressor} <- compressor(websocket) do
      write_chunks(:erlang.iolist_to_iovec(json), compressor, :text, conn, send_frame)
    end
  end

  # This is the only extension offered by Session. The zlib stream belongs
  # to the socket and may retain its dictionary between messages.
  defp compressor(%WebSocket{extensions: []}), do: {:ok, nil}

  defp compressor(%WebSocket{
         extensions: [%Extension{module: PerMessageDeflate, state: %PerMessageDeflate{} = state}]
       }),
       do: {:ok, state}

  defp compressor(_websocket), do: {:error, :unsupported_websocket_extensions}

  defp write_chunks(vec, compressor, opcode, conn, send_frame) do
    {chunk, rest} = take_chunk(vec, @chunk_bytes, [])
    final? = rest == []

    case encode_frame(chunk, compressor, opcode, final?) do
      :buffered ->
        write_chunks(rest, compressor, opcode, conn, send_frame)

      {:ok, frame} ->
        case send_frame.(conn, frame) do
          {:ok, conn} when not final? ->
            write_chunks(rest, compressor, :continuation, conn, send_frame)

          {:ok, conn} when opcode == :continuation ->
            # The session can sit idle waiting for the first token. Release
            # spent fragment buffers now, without forcing a GC per frame.
            :erlang.garbage_collect()
            {:ok, conn}

          result ->
            result
        end

      {:error, reason} when opcode == :text ->
        {:error, reason}

      {:error, reason} ->
        {:error, conn, reason}
    end
  end

  # Iovec elements may be much larger than one frame (e.g. a Base64 image).
  defp take_chunk(rest, 0, acc), do: {Enum.reverse(acc), rest}
  defp take_chunk([], _, acc), do: {Enum.reverse(acc), []}

  defp take_chunk([head | tail], left, acc) when byte_size(head) <= left do
    take_chunk(tail, left - byte_size(head), [head | acc])
  end

  defp take_chunk([head | tail], left, acc) do
    <<part::binary-size(^left), rest::binary>> = head
    {Enum.reverse([part | acc]), [rest | tail]}
  end

  defp encode_frame(chunk, compressor, opcode, final?) do
    data = compress(chunk, compressor, final?)

    if data == <<>> and not final? do
      # DEFLATE can consume input without emitting a block. Only advance
      # the opcode once the first fragment has actually been sent.
      :buffered
    else
      fin = if final?, do: 1, else: 0
      rsv1 = if opcode == :text and not is_nil(compressor), do: 1, else: 0
      code = if opcode == :text, do: 1, else: 0
      length = Frame.encode_payload_length(opcode, byte_size(data))
      mask = Frame.new_mask()
      header = <<fin::1, rsv1::1, 0::2, code::4, 1::1, length::bitstring, mask::binary>>
      {:ok, [header, Frame.apply_mask(data, mask)]}
    end
  rescue
    _error in [ErlangError, ArgumentError, MatchError] ->
      {:error, :websocket_frame_encoding_failed}
  catch
    {:mint, reason} -> {:error, reason}
  end

  defp compress(chunk, nil, _final?), do: IO.iodata_to_binary(chunk)

  defp compress(chunk, state, false) do
    state.deflate |> :zlib.deflate(chunk, :none) |> IO.iodata_to_binary()
  end

  defp compress(chunk, state, true) do
    # RFC 7692 §7.2.1: flush and strip the trailer once per message.
    flushed = state.deflate |> :zlib.deflate(chunk, :sync) |> IO.iodata_to_binary()
    size = byte_size(flushed) - 4
    <<payload::binary-size(^size), 0, 0, 255, 255>> = flushed
    unless state.deflate_takeover?, do: :zlib.deflateReset(state.deflate)
    payload
  end
end
