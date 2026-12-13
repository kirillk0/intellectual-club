defmodule IntellectualClubWeb.Bff.SerializerTest do
  @moduledoc """
  Unit tests for BFF serializer ordering guarantees and runtime content merging.
  """

  use ExUnit.Case, async: true

  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageContent
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClubWeb.Bff.Serializer

  describe "message and relation payloads" do
    test "both message payloads expose historical labels without a configuration" do
      message = %ChatMessage{
        id: 1,
        role: :assistant,
        status: :done,
        llm_configuration_id: nil,
        llm_configuration_label_snapshot: "original (deleted)",
        steps: []
      }

      for payload <- [
            Serializer.branch_message(message),
            Serializer.branch_message_light(message)
          ] do
        assert payload.llm_configuration_id == nil
        assert payload.llm_configuration_label_snapshot == "original (deleted)"
      end
    end

    test "chats without a bot have a parenthesized label in every summary" do
      chat = %Chat{id: 10, bot_id: nil}

      assert Serializer.chat_summary(chat).bot_name == "(No bot)"
      assert Serializer.search_chat_summary(chat, 0).bot_name == "(No bot)"
      assert Serializer.chat_relation_summary(chat).bot_name == "(No bot)"
    end

    test "independent chats serialize absent relation kinds as null" do
      chat = %Chat{id: 10, parent_relation_kind: nil}

      assert Serializer.chat_summary(chat).parent_relation_kind == nil
      assert Serializer.chat_detail(chat).parent_relation_kind == nil
      assert Serializer.chat_relation_summary(chat).kind == nil
    end

    test "chat_relation_summary serializes spawn kind and the loaded last message status" do
      serialized =
        Serializer.chat_relation_summary(%Chat{
          id: 10,
          note: "Child",
          subagent: true,
          parent_relation_kind: :spawn,
          last_message: %ChatMessage{id: 20, status: :error}
        })

      assert serialized.active_generation_message_id == nil
      assert serialized.last_message_status == "error"
      assert serialized.background_task == false
      assert serialized.kind == "spawn"
    end

    test "branch_message sorts nested steps, items, and contents by sequence" do
      message =
        %ChatMessage{
          id: 11,
          role: :assistant,
          status: :done,
          steps: [
            %ChatMessageStep{
              id: 102,
              sequence: 2,
              status: :done,
              items: [
                %ChatMessageItem{
                  id: 202,
                  sequence: 2,
                  type: :answer,
                  contents: [
                    %ChatMessageContent{id: 302, sequence: 2, kind: :text, content_text: "beta"},
                    %ChatMessageContent{id: 301, sequence: 1, kind: :text, content_text: "alpha"}
                  ]
                },
                %ChatMessageItem{
                  id: 201,
                  sequence: 1,
                  type: :answer,
                  contents: [
                    %ChatMessageContent{id: 303, sequence: 1, kind: :text, content_text: "first"}
                  ]
                }
              ]
            },
            %ChatMessageStep{
              id: 101,
              sequence: 1,
              status: :done,
              items: [
                %ChatMessageItem{
                  id: 203,
                  sequence: 1,
                  type: :answer,
                  contents: [
                    %ChatMessageContent{id: 304, sequence: 1, kind: :text, content_text: "root"}
                  ]
                }
              ]
            }
          ]
        }

      serialized = Serializer.branch_message(message)

      assert Enum.map(serialized.steps, & &1.sequence) == [1, 2]

      [step_one, step_two] = serialized.steps
      assert Enum.map(step_one.items, & &1.sequence) == [1]
      assert Enum.map(step_two.items, & &1.sequence) == [1, 2]

      [first_item, second_item] = step_two.items
      assert Enum.map(first_item.contents, & &1.sequence) == [1]
      assert Enum.map(second_item.contents, & &1.sequence) == [1, 2]
      assert Enum.map(second_item.contents, & &1.content_text) == ["alpha", "beta"]
    end

    test "step serializes time to first token and tps" do
      started_at = ~U[2026-04-16 10:00:00.000000Z]
      first_token_at = ~U[2026-04-16 10:00:00.250000Z]
      last_token_at = ~U[2026-04-16 10:00:02.250000Z]
      finished_at = ~U[2026-04-16 10:01:00.000000Z]

      serialized =
        Serializer.step(%ChatMessageStep{
          id: 101,
          sequence: 1,
          created_at: started_at,
          first_token_at: first_token_at,
          last_token_at: last_token_at,
          finished_at: finished_at,
          status: :done,
          output_tokens: 21,
          items: []
        })

      assert serialized.time_to_first_token_ms == 250
      assert_in_delta serialized.tokens_per_second, 10.0, 0.0001
    end

    test "runtime snapshot media is projected through the serializer boundary" do
      snapshot =
        RuntimeTrace.new_step()
        |> RuntimeTrace.apply_event(
          {:set_media, "attachment", :artifact, 1,
           %{
             external_id: "content-123",
             file_id: 42,
             file: %{
               id: 42,
               external_id: "file-123",
               filename: "report.pdf",
               mime_type: "application/pdf",
               size_bytes: 128,
               sha256: "sha256",
               internal_secret: "never expose"
             }
           }}
        )
        |> RuntimeTrace.snapshot()

      assert %{items: [%{type: "artifact", contents: [%{kind: "media"}]}]} = snapshot

      normalized = Serializer.normalize_runtime_step_for_client(snapshot)

      assert [%{contents: [%{kind: "media", media: media} = content]}] = normalized.items
      refute Map.has_key?(content, :file)
      refute Map.has_key?(content, :file_id)
      refute Jason.encode!(normalized) =~ "never expose"
      assert Serializer.normalize_runtime_step_for_client(normalized) == normalized

      assert media == %{
               external_id: "content-123",
               file_external_id: "file-123",
               filename: "report.pdf",
               mime_type: "application/pdf",
               size_bytes: 128,
               sha256: "sha256",
               is_image: false,
               file_id: 42
             }
    end

    test "display item and media snapshots keep handoff item identity" do
      step = %ChatMessageStep{id: 101, sequence: 2}
      item = %ChatMessageItem{id: 202, sequence: 3, type: :handoff_summary}

      assert Serializer.display_item_snapshot(item, step) == %{
               step_id: 101,
               step_sequence: 2,
               item_id: 202,
               item_sequence: 3,
               item_type: "handoff_summary"
             }

      content = %ChatMessageContent{
        id: 303,
        external_id: "content-303",
        sequence: 4,
        kind: :media,
        content_json: %{"media_type" => "image", "url" => "https://example.test/image.png"}
      }

      snapshot = Serializer.media_content_snapshot(content, item, step)
      assert snapshot.item_type == "handoff_summary"
      assert snapshot.item_id == item.id
      assert snapshot.step_id == step.id
    end

    test "handoff history exposes only whitelisted entry metadata" do
      step = %ChatMessageStep{id: 101, sequence: 1}
      item = %ChatMessageItem{id: 202, sequence: 1, type: :handoff_history}

      content = %ChatMessageContent{
        id: 303,
        sequence: 1,
        kind: :text,
        content_text: "Original request",
        content_json: %{
          "entry_kind" => "message",
          "role" => "user",
          "created_at" => "2026-07-22T10:30:00Z",
          "omitted_count" => -1,
          "internal_note" => "must stay private"
        }
      }

      snapshot = Serializer.message_content_snapshot(content, item, step)

      assert snapshot.handoff_entry == %{
               entry_kind: "message",
               role: "user",
               created_at: "2026-07-22T10:30:00Z",
               omitted_count: nil
             }

      assert Serializer.content(content, "handoff_history").content_json == nil

      legacy_content = %{
        content
        | content_text: "Archived context note",
          content_json: %{"entry_kind" => "continuation"}
      }

      legacy_snapshot = Serializer.message_content_snapshot(legacy_content, item, step)
      assert legacy_snapshot.text == "Archived context note"
      assert legacy_snapshot.handoff_entry.entry_kind == nil
    end
  end

  describe "working summary" do
    test "includes completed duration and active step start" do
      step_1_started_at = ~U[2026-04-16 10:00:00.000000Z]
      step_1_finished_at = ~U[2026-04-16 10:00:02.250000Z]
      step_2_started_at = ~U[2026-04-16 10:00:03.000000Z]
      step_2_finished_at = ~U[2026-04-16 10:00:04.000000Z]
      active_started_at = ~U[2026-04-16 10:00:05.000000Z]

      summary =
        Serializer.working_summary([
          %{
            id: 101,
            sequence: 1,
            created_at: DateTime.to_iso8601(step_1_started_at),
            finished_at: DateTime.to_iso8601(step_1_finished_at),
            status: "done"
          },
          %{
            id: 102,
            sequence: 2,
            created_at: DateTime.to_iso8601(step_2_started_at),
            finished_at: DateTime.to_iso8601(step_2_finished_at),
            status: "done"
          },
          %{
            id: 103,
            sequence: 3,
            created_at: DateTime.to_iso8601(active_started_at),
            finished_at: nil,
            status: "waiting_tools"
          }
        ])

      assert summary.step_count == 3
      assert summary.latest_step_id == 103
      assert summary.latest_step_sequence == 3
      assert summary.latest_step_status == "waiting_tools"
      assert summary.latest_successful_step_sequence == 3
      assert summary.completed_step_duration_ms == 3250
      assert summary.active_step_started_at == DateTime.to_iso8601(active_started_at)
    end

    test "includes retry error diagnostics" do
      latest_retry_at = ~U[2026-04-16 10:00:03.000000Z]

      summary =
        Serializer.working_summary(
          [
            %{
              id: 101,
              sequence: 1,
              created_at: "2026-04-16T10:00:00Z",
              finished_at: "2026-04-16T10:00:01Z",
              status: "error"
            },
            %{
              id: 102,
              sequence: 2,
              created_at: "2026-04-16T10:00:02Z",
              finished_at: nil,
              status: "waiting_provider"
            }
          ],
          [
            %{
              step_sequence: 1,
              item_sequence: 1,
              text: "Transient provider error on attempt 1.",
              created_at: ~U[2026-04-16 10:00:01.000000Z]
            },
            %{
              step_sequence: 1,
              item_sequence: 2,
              text: "Transient provider error on attempt 2.",
              created_at: latest_retry_at
            }
          ]
        )

      assert summary.retry_error_count == 2
      assert summary.latest_retry_error_text == "Transient provider error on attempt 2."
      assert summary.latest_retry_error_at == DateTime.to_iso8601(latest_retry_at)
      assert summary.latest_retry_error_step_sequence == 1
      assert summary.latest_successful_step_sequence == nil
    end

    test "keeps the latest omitted media step across later transient retries" do
      summary =
        Serializer.working_summary([], [
          %{step_sequence: 1, retry_reason: "image_rejected", text: "Image omitted"},
          %{step_sequence: 3, retry_reason: "media_rejected", text: "Audio omitted"},
          %{step_sequence: 5, text: "Network error"}
        ])

      assert summary.latest_media_retry_step_sequence == 3
      assert summary.latest_retry_error_step_sequence == 5
    end

    test "treats waiting tools as successful provider completion after retry error" do
      latest_retry_at = ~U[2026-04-16 10:00:01.000000Z]

      summary =
        Serializer.working_summary(
          [
            %{
              id: 101,
              sequence: 1,
              created_at: "2026-04-16T10:00:00Z",
              finished_at: "2026-04-16T10:00:01Z",
              status: "error"
            },
            %{
              id: 102,
              sequence: 2,
              created_at: "2026-04-16T10:00:02Z",
              finished_at: nil,
              status: "waiting_tools"
            }
          ],
          [
            %{
              step_sequence: 1,
              item_sequence: 1,
              text: "Transient provider error on attempt 1.",
              created_at: latest_retry_at
            }
          ]
        )

      assert summary.retry_error_count == 1
      assert summary.latest_retry_error_step_sequence == 1
      assert summary.latest_step_sequence == 2
      assert summary.latest_step_status == "waiting_tools"
      assert summary.latest_successful_step_sequence == 2
    end
  end

  describe "usage summary" do
    test "keeps the latest step with token usage" do
      usage =
        Serializer.usage_summary([
          %{
            id: 101,
            sequence: 1,
            status: "done",
            input_tokens: 120,
            output_tokens: 20,
            cached_input_tokens: 12,
            reasoning_tokens: 4,
            time_to_first_token_ms: 250,
            tokens_per_second: 10.0,
            cost: 0.01
          },
          %{
            id: 102,
            sequence: 2,
            status: "waiting_provider",
            input_tokens: nil,
            output_tokens: nil,
            cost: nil
          }
        ])

      assert usage.latest_step.id == 101
      assert usage.latest_step.input_tokens == 120
      assert usage.latest_step.output_tokens == 20
      assert usage.total.input_tokens == 120
      assert usage.total.output_tokens == 20
      assert usage.total.cached_input_tokens == 12
      assert usage.total.reasoning_tokens == 4
      assert usage.total.time_to_first_token_ms == 250
      assert usage.total.tokens_per_second == 10.0
      assert usage.total.cost == 0.01
      assert usage.total_cost == 0.01
    end

    test "totals step stats across all steps" do
      usage =
        Serializer.usage_summary([
          %{
            id: 101,
            sequence: 1,
            status: "done",
            input_tokens: 120,
            output_tokens: 20,
            cached_input_tokens: 12,
            reasoning_tokens: 4,
            time_to_first_token_ms: 250,
            tokens_per_second: 10.0,
            cost: 0.01
          },
          %{
            id: 102,
            sequence: 2,
            status: "done",
            input_tokens: 80,
            output_tokens: 10,
            cached_input_tokens: 8,
            reasoning_tokens: 2,
            time_to_first_token_ms: 150,
            tokens_per_second: 5.0,
            cost: 0.02
          }
        ])

      assert usage.total.input_tokens == 200
      assert usage.total.output_tokens == 30
      assert usage.total.cached_input_tokens == 20
      assert usage.total.reasoning_tokens == 6
      assert usage.total.time_to_first_token_ms == 400
      assert_in_delta usage.total.tokens_per_second, 28 / 3.7, 0.0001
      assert usage.total.cost == 0.03
      assert usage.total_cost == 0.03
      assert usage.subchat_cost == nil
      assert usage.subchat_total == nil
      assert usage.combined_total_cost == 0.03
    end

    test "keeps message and subchat usage separate while exposing their total cost" do
      usage =
        Serializer.usage_summary(
          [%{id: 101, sequence: 1, status: "done", input_tokens: 40, cost: 0.03}],
          subchat_usage: %{
            input_tokens: 500,
            output_tokens: 70,
            cached_input_tokens: 100,
            reasoning_tokens: nil,
            cost: 0.07
          }
        )

      assert usage.total.input_tokens == 40
      assert usage.total.cost == 0.03
      assert usage.total_cost == 0.03

      assert usage.subchat_total == %{
               input_tokens: 500,
               output_tokens: 70,
               cached_input_tokens: 100,
               reasoning_tokens: nil,
               cost: 0.07
             }

      assert usage.subchat_cost == 0.07
      assert_in_delta usage.combined_total_cost, 0.1, 0.0001
    end

    test "reports known subchats with unknown usage without changing the message cost" do
      usage =
        Serializer.usage_summary([%{id: 101, sequence: 1, status: "done", cost: 0.03}],
          subchat_usage: %{input_tokens: nil, cost: nil}
        )

      assert usage.subchat_total == %{
               input_tokens: nil,
               output_tokens: nil,
               cached_input_tokens: nil,
               reasoning_tokens: nil,
               cost: nil
             }

      assert usage.subchat_cost == nil
      assert usage.combined_total_cost == 0.03
    end

    test "falls back to latest step when no token usage exists" do
      usage =
        Serializer.usage_summary([
          %{id: 101, sequence: 1, status: "done", input_tokens: nil, output_tokens: nil},
          %{id: 102, sequence: 2, status: "done", input_tokens: nil, output_tokens: nil}
        ])

      assert usage.latest_step.id == 102
    end
  end

  describe "runtime message content" do
    test "steering media keeps its instruction identity in runtime content" do
      step = %{
        id: 1,
        sequence: 2,
        items: [
          %{
            id: 3,
            sequence: 1,
            type: "steering",
            contents: [
              %{
                id: 4,
                sequence: 1,
                kind: "media",
                media: %{filename: "direction.png"}
              }
            ]
          }
        ]
      }

      content = Serializer.runtime_message_content(step, :assistant)

      assert [%{item_type: "steering", item_id: 3, media: %{filename: "direction.png"}}] =
               content.media

      assert [%{item_type: "steering", item_id: 3}] = content.items
    end

    test "assistant checkpoints keep sanitized metadata, previews and media through runtime normalization" do
      long_text = String.duplicate("History line\n", 10) <> "HISTORY_TAIL"
      metadata = %{"entry_kind" => "message", "role" => "assistant", "internal" => "PRIVATE"}
      media = %{external_id: "archive", filename: "history.md", mime_type: "text/markdown"}

      step = %{
        id: 2,
        sequence: 2,
        created_at: "2026-07-22T10:30:00Z",
        items: [
          %{
            id: 23,
            sequence: 3,
            type: "handoff_message",
            contents: [
              %{id: 231, sequence: 1, kind: "text", content_text: "Continue here"},
              %{id: 232, sequence: 2, kind: "media", media: media}
            ]
          },
          %{
            id: 22,
            sequence: 2,
            type: "handoff_history",
            contents: [
              %{
                id: 221,
                sequence: 1,
                kind: "text",
                content_text: String.slice(long_text, 0, 80),
                content_text_truncated: true,
                content_json: metadata
              },
              %{id: 222, sequence: 2, kind: "media", media: media}
            ]
          },
          %{
            id: 21,
            sequence: 1,
            type: "answer",
            contents: [%{id: 211, sequence: 1, kind: "text", content_text: "Before checkpoint"}]
          }
        ]
      }

      normalized = Serializer.normalize_runtime_step_for_client(step)
      assert Serializer.normalize_runtime_step_for_client(normalized) == normalized
      refute Jason.encode!(normalized) =~ "PRIVATE"
      content = Serializer.runtime_message_content(normalized, :assistant)

      assert Enum.map(content.items, & &1.item_type) == [
               "answer",
               "handoff_history",
               "handoff_message"
             ]

      assert Enum.map(content.parts, & &1.item_type) == [
               "answer",
               "handoff_history",
               "handoff_message"
             ]

      assert Enum.map(content.media, &{&1.item_type, &1.item_id}) == [
               {"handoff_history", 22},
               {"handoff_message", 23}
             ]

      assert Enum.all?(content.media, &(&1.media.filename == "history.md"))

      history = Enum.at(content.parts, 1)
      assert history.content_id == 221
      assert history.content_text_truncated
      refute history.text =~ "HISTORY_TAIL"
      assert history.handoff_entry.role == "assistant"
      assert history.handoff_entry.entry_kind == "message"

      previous = %{
        items: [%{step_sequence: 1, item_sequence: 3, item_type: "handoff_message"}],
        parts: [%{step_sequence: 1, item_sequence: 3, sequence: 1, text: "Earlier checkpoint"}],
        media: []
      }

      merged = Serializer.merge_runtime_message_content(previous, normalized, :assistant)
      assert hd(merged.parts).text == "Earlier checkpoint"
      assert Enum.map(merged.parts, & &1.step_sequence) == [1, 2, 2, 2]
      assert merged.media == content.media
    end

    test "persisted checkpoint text stays complete for readable message text" do
      text = String.duplicate("Readable history ", 100) <> "FULL_TAIL"
      step = %ChatMessageStep{id: 101, sequence: 1}

      for type <- [:handoff_history, :handoff_message] do
        item = %ChatMessageItem{id: 202, sequence: 2, type: type}
        content = %ChatMessageContent{id: 303, sequence: 1, kind: :text, content_text: text}
        snapshot = Serializer.message_content_snapshot(content, item, step)
        assert snapshot.content_id == 303
        refute snapshot.content_text_truncated
        assert snapshot.text == text
      end
    end

    test "merging replaces only the runtime step and ignores a runtime step without content" do
      completed = %{step_id: 1, step_sequence: 1, item_id: 11, item_sequence: 1, sequence: 1}
      stale = %{step_id: 2, step_sequence: 2, item_id: 21, item_sequence: 1, sequence: 1}

      persisted = %{
        items: [Map.delete(completed, :sequence), Map.delete(stale, :sequence)],
        parts: [Map.put(completed, :text, "Done"), Map.put(stale, :text, "Stale")],
        media: []
      }

      step = fn items -> %{id: 2, sequence: 2, created_at: nil, items: items} end

      text_item = fn id, sequence, type, text ->
        %{
          id: id,
          sequence: sequence,
          type: type,
          created_at: nil,
          contents: [%{id: id * 10, sequence: 1, kind: "text", content_text: text}]
        }
      end

      # Only items without display content (reasoning, tool calls) or no items at
      # all: the persisted payload, including the runtime step's old part, stays.
      for items <- [[], [text_item.(22, 1, "reasoning", "Thinking")]] do
        assert Serializer.merge_runtime_message_content(persisted, step.(items), :assistant) ==
                 persisted
      end

      assert Serializer.merge_runtime_message_content(persisted, nil, :assistant) == persisted

      merged =
        Serializer.merge_runtime_message_content(
          persisted,
          step.([text_item.(23, 2, "answer", "Live")]),
          :assistant
        )

      assert Enum.map(merged.parts, &{&1.step_sequence, &1.text}) == [{1, "Done"}, {2, "Live"}]
      assert Enum.map(merged.items, &{&1.step_sequence, &1.item_id}) == [{1, 11}, {2, 23}]
      assert merged.media == []
    end
  end
end
