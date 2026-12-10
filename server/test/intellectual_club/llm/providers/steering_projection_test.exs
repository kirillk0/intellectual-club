defmodule IntellectualClub.Llm.Providers.SteeringProjectionTest do
  use ExUnit.Case, async: true

  alias IntellectualClub.Generation.{Continuation, History}
  alias IntellectualClub.Chat.HandoffRolloff
  alias IntellectualClub.Llm.Providers.AnthropicMessages
  alias IntellectualClub.Llm.Providers.Common.ChatHistory
  alias IntellectualClub.Llm.Providers.Demo
  alias IntellectualClub.Llm.Providers.GoogleInteractions
  alias IntellectualClub.Llm.Providers.GoogleInteractions.Payload, as: GooglePayload
  alias IntellectualClub.Llm.Providers.OpenRouterChatCompletion
  alias IntellectualClub.Llm.Providers.Responses
  alias IntellectualClub.Llm.Providers.Responses.HistoryInput
  alias IntellectualClub.Llm.Providers.ResponsesWss

  describe "inject_steering/3" do
    for provider <- [:responses, :anthropic, :openrouter, :google, :demo] do
      @provider provider

      test "#{provider} appends steering after the live input and tool results" do
        {module, raw_request, steering, context, key, expected} = steering_case(@provider)
        result = module.inject_steering(raw_request, steering, context)

        assert result.raw_request[key] == expected
        assert Map.delete(result.raw_request, key) == Map.delete(raw_request, key)
        assert result.request_snapshot.model_input == expected

        for equivalent <- equivalent_adapters(module) do
          assert equivalent.inject_steering(raw_request, steering, context) == result
        end
      end
    end
  end

  test "steering attachments survive injection and canonical history projection for every provider" do
    file = %IntellectualClub.Files.File{
      id: 42,
      external_id: "11111111-1111-4111-8111-111111111111",
      filename: "direction.png",
      mime_type: "image/png",
      size_bytes: 3,
      sha256: String.duplicate("a", 64)
    }

    media = %{
      kind: :media,
      sequence: 2,
      external_id: Ash.UUID.generate(),
      file_id: file.id,
      file: file
    }

    text = %{kind: :text, sequence: 1, content_text: "Use this image"}

    for contents <- [[media], [text, media]],
        {provider, key, image_type} <- [
          {Responses, "input", "input_image"},
          {ResponsesWss, "input", "input_image"},
          {AnthropicMessages, "messages", "image"},
          {OpenRouterChatCompletion, "messages", "image_url"},
          {IntellectualClub.Llm.Providers.NvidiaBuildChatCompletion, "messages", "image_url"},
          {GoogleInteractions, "input", "image"}
        ] do
      context = %{supports_image_input: true, cache_control_enabled: false}
      request = %{"model" => "test-model", key => []}
      injected = provider.inject_steering(request, [%{contents: contents}], context).raw_request
      [user] = injected[key]
      assert Enum.any?(user["content"], &(&1["type"] == image_type))
      assert Jason.encode!(user) =~ file.external_id
      assert Jason.encode!(user) =~ "direction.png"

      history = [
        %{
          role: :assistant,
          steps: [
            %{
              sequence: 1,
              items: [
                %{
                  type: :steering,
                  sequence: 1,
                  contents: contents
                }
              ]
            }
          ]
        }
      ]

      rebuilt =
        provider.build_initial_request(
          Map.merge(context, %{
            history: history,
            model_name: "test-model",
            parameters: %{},
            tools: [],
            system_prompt: nil
          })
        ).raw_request

      assert rebuilt[key] == injected[key]
    end
  end

  test "actual continuations replay even when the truncated turn and its receiver have no model output" do
    start = %{role: :user, content: "Start"}
    notice = %{text: Continuation.notice(), continuation?: true, placement: :before_response}

    file = %IntellectualClub.Files.File{
      id: 42,
      external_id: Ash.UUID.generate(),
      filename: "sample.png",
      mime_type: "image/png",
      size_bytes: 3,
      sha256: String.duplicate("a", 64)
    }

    media = %{
      kind: :media,
      sequence: 1,
      external_id: Ash.UUID.generate(),
      file_id: file.id,
      file: file
    }

    steering = %{type: :steering, sequence: 2, contents: [media]}

    context = %{
      supports_image_input: true,
      cache_control_enabled: false,
      model_name: "test",
      parameters: %{},
      tools: []
    }

    # The first truncated reasoning disappears after mode filtering; the
    # second cut-off has no trace at all. The terminal cut-off has no successor.
    turn = %{
      role: :assistant,
      steps: [
        %{sequence: 1, stop_reason: :max_tokens, items: [historical_reasoning_item(1)]},
        %{sequence: 2, stop_reason: :max_tokens, items: []},
        %{
          sequence: 3,
          stop_reason: :max_tokens,
          items: [trace_item(1, :steering, "Direction"), steering]
        }
      ]
    }

    for {provider, key} <- [
          {OpenRouterChatCompletion, "messages"},
          {IntellectualClub.Llm.Providers.NvidiaBuildChatCompletion, "messages"},
          {AnthropicMessages, "messages"},
          {Responses, "input"},
          {ResponsesWss, "input"},
          {GoogleInteractions, "input"}
        ] do
      initial = provider.build_initial_request(Map.put(context, :history, [start])).raw_request
      live = provider.inject_steering(initial, [notice], context).raw_request

      live =
        provider.inject_steering(live, [notice, %{text: "Direction"}, steering], context).raw_request

      for mode <- [:agent, :chat, :full] do
        history = History.for_mode([start, turn], mode, nil)
        rebuilt = provider.build_initial_request(Map.put(context, :history, history)).raw_request
        assert rebuilt[key] == live[key], inspect({provider, mode, rebuilt[key], live[key]})
        assert [user] = rebuilt[key]

        assert Enum.map(user["content"], & &1["text"]) |> Enum.reject(&is_nil/1) |> Enum.take(4) ==
                 ["Start", Continuation.notice(), Continuation.notice(), "Direction"]

        assert Jason.encode!(user) =~ file.external_id
      end
    end
  end

  test "an empty assistant output block is omitted from a continuation request" do
    for {provider, key, response} <- [
          {Responses, "input",
           %{"output" => [%{"type" => "message", "role" => "assistant", "content" => []}]}},
          {GoogleInteractions, "input",
           %{"steps" => [%{"type" => "model_output", "content" => []}]}},
          {AnthropicMessages, "messages", %{"content" => []}}
        ] do
      context = %{model_name: "test", history: [%{role: :user, content: "Start"}]}
      initial = provider.build_initial_request(context).raw_request

      step = %{
        IntellectualClub.Generation.RuntimeTrace.new_step(raw_request: initial)
        | raw_response: response
      }

      followup =
        provider.build_followup_request(%{
          context: context,
          runtime_step: step,
          results: [],
          tools: []
        })

      assert followup.raw_request[key] == initial[key]
    end
  end

  test "a visible truncated reply separates the initial user turn from the notice; a terminal truncation adds none" do
    turn = %{
      role: :assistant,
      steps: [
        %{sequence: 1, stop_reason: :max_tokens, items: [trace_item(1, :answer, "partial")]}
      ]
    }

    start = %{role: :user, content: "Start"}

    assert [_, %{"role" => "assistant", "content" => "partial"}] =
             ChatHistory.build_messages([start, turn])

    continued =
      Map.update!(
        turn,
        :steps,
        &(&1 ++ [%{sequence: 2, items: [trace_item(1, :answer, "rest")]}])
      )

    assert [
             _,
             %{"role" => "assistant"},
             %{"role" => "user", "content" => text},
             %{"role" => "assistant"}
           ] = ChatHistory.build_messages([start, continued])

    assert text == Continuation.notice()
  end

  test "canonical steering is projected at its exact position for every history format" do
    history = IntellectualClub.Generation.History.for_mode(canonical_history(), :agent, nil)

    assert HistoryInput.build_input_items(history) == [
             assistant_responses_message("Checking", "commentary"),
             %{
               "type" => "function_call",
               "id" => "fc_call_1",
               "call_id" => "call_1",
               "name" => "lookup",
               "arguments" => ~s({"query":"old"})
             },
             %{
               "type" => "function_call_output",
               "id" => "fco_call_1",
               "call_id" => "call_1",
               "output" => "done"
             },
             user_responses_message("Use the new source"),
             assistant_responses_message("Updated answer", "final_answer")
           ]

    assert ChatHistory.build_messages(history) == [
             %{
               "role" => "assistant",
               "content" => "Checking",
               "tool_calls" => [
                 %{
                   "id" => "call_1",
                   "type" => "function",
                   "function" => %{"name" => "lookup", "arguments" => ~s({"query":"old"})}
                 }
               ]
             },
             %{"role" => "tool", "content" => "done", "tool_call_id" => "call_1"},
             %{"role" => "user", "content" => "Use the new source"},
             %{"role" => "assistant", "content" => "Updated answer"}
           ]

    assert GooglePayload.build_input_steps(history) == [
             google_model_output("Checking"),
             %{
               "type" => "function_call",
               "id" => "call_1",
               "name" => "lookup",
               "arguments" => %{"query" => "old"}
             },
             %{
               "type" => "function_result",
               "call_id" => "call_1",
               "name" => "lookup",
               "result" => [%{"type" => "text", "text" => "done"}]
             },
             google_user_input("Use the new source"),
             google_model_output("Updated answer")
           ]
  end

  test "handoff request, summary and checkpoint use user and assistant wire roles" do
    checkpoint_text = "History\n\n\n\nHandoff message\n\nContinue here\n"

    history = [
      %{
        role: :user,
        steps: [%{sequence: 1, items: [trace_item(1, :handoff_request, "Prepare transfer")]}]
      },
      %{
        role: :assistant,
        steps: [%{sequence: 1, items: [trace_item(1, :handoff_summary, "Transfer ready")]}]
      },
      %{
        role: :user,
        steps: [
          %{
            sequence: 1,
            items: [
              %{sequence: 1, type: :handoff_history, contents: []},
              trace_item(2, :handoff_message, "Continue here")
            ]
          }
        ]
      }
    ]

    assert HistoryInput.build_input_items(history) == [
             user_responses_message("Prepare transfer"),
             assistant_responses_message("Transfer ready", "final_answer"),
             user_responses_message(checkpoint_text)
           ]

    assert ChatHistory.build_messages(history) == [
             %{"role" => "user", "content" => "Prepare transfer"},
             %{"role" => "assistant", "content" => "Transfer ready"},
             %{"role" => "user", "content" => checkpoint_text}
           ]

    assert GooglePayload.build_input_steps(history) == [
             google_user_input("Prepare transfer"),
             google_model_output("Transfer ready"),
             google_user_input(checkpoint_text)
           ]

    base_opts = %{
      history: history,
      system_prompt: nil,
      parameters: %{},
      tools: [],
      supports_image_input: false,
      cache_control_enabled: false
    }

    responses = Responses.build_initial_request(Map.put(base_opts, :model_name, "gpt-5"))

    assert responses.raw_request["input"] == [
             user_responses_message("Prepare transfer"),
             assistant_responses_message("Transfer ready", "final_answer"),
             user_responses_message(checkpoint_text)
           ]

    openrouter =
      OpenRouterChatCompletion.build_initial_request(
        Map.put(base_opts, :model_name, "openai/gpt-5")
      )

    assert openrouter.raw_request["messages"] == [
             %{"role" => "user", "content" => "Prepare transfer"},
             %{"role" => "assistant", "content" => "Transfer ready"},
             %{"role" => "user", "content" => checkpoint_text}
           ]

    anthropic =
      AnthropicMessages.build_initial_request(Map.put(base_opts, :model_name, "claude-sonnet-4"))

    assert anthropic.raw_request["messages"] == [
             %{
               "role" => "user",
               "content" => [%{"type" => "text", "text" => "Prepare transfer"}]
             },
             %{
               "role" => "assistant",
               "content" => [%{"type" => "text", "text" => "Transfer ready"}]
             },
             %{"role" => "user", "content" => [%{"type" => "text", "text" => checkpoint_text}]}
           ]

    google =
      GoogleInteractions.build_initial_request(
        Map.put(base_opts, :model_name, "gemini-2.5-flash")
      )

    assert google.raw_request["input"] == [
             google_user_input("Prepare transfer"),
             google_model_output("Transfer ready"),
             google_user_input(checkpoint_text)
           ]
  end

  test "structured handoff history has the same model projection for every provider" do
    history = [
      %{
        role: :user,
        steps: [
          %{
            sequence: 1,
            items: [
              %{
                sequence: 1,
                type: :handoff_history,
                contents: [
                  handoff_history_content(
                    1,
                    "Original goal",
                    "user",
                    "2026-07-22T10:30:00Z"
                  ),
                  handoff_history_content(
                    2,
                    "Completed step",
                    "assistant",
                    "2026-07-22T10:31:00Z"
                  )
                ]
              },
              trace_item(2, :handoff_message, "Continue from here.")
            ]
          }
        ]
      }
    ]

    expected_prompt =
      HandoffRolloff.render_prompt(
        [
          %{
            kind: :message,
            role: :user,
            timestamp: "2026-07-22T10:30:00Z",
            text: "Original goal"
          },
          %{
            kind: :message,
            role: :assistant,
            timestamp: "2026-07-22T10:31:00Z",
            text: "Completed step"
          }
        ],
        "Continue from here."
      )

    assert HistoryInput.build_input_items(history) == [user_responses_message(expected_prompt)]

    assert ChatHistory.build_messages(history) == [
             %{"role" => "user", "content" => expected_prompt}
           ]

    assert GooglePayload.build_input_steps(history) == [google_user_input(expected_prompt)]

    base_opts = %{
      history: history,
      system_prompt: nil,
      parameters: %{},
      tools: [],
      supports_image_input: false,
      cache_control_enabled: false
    }

    responses = Responses.build_initial_request(Map.put(base_opts, :model_name, "gpt-5"))
    assert responses.raw_request["input"] == [user_responses_message(expected_prompt)]

    openrouter =
      OpenRouterChatCompletion.build_initial_request(
        Map.put(base_opts, :model_name, "openai/gpt-5")
      )

    assert openrouter.raw_request["messages"] == [
             %{"role" => "user", "content" => expected_prompt}
           ]

    anthropic =
      AnthropicMessages.build_initial_request(Map.put(base_opts, :model_name, "claude-sonnet-4"))

    assert anthropic.raw_request["messages"] == [
             %{
               "role" => "user",
               "content" => [%{"type" => "text", "text" => expected_prompt}]
             }
           ]

    google =
      GoogleInteractions.build_initial_request(
        Map.put(base_opts, :model_name, "gemini-2.5-flash")
      )

    assert google.raw_request["input"] == [google_user_input(expected_prompt)]
  end

  test "leading canonical steering stays before a restarted provider response" do
    history = [
      %{
        role: :assistant,
        steps: [
          %{
            sequence: 1,
            items: [
              trace_item(1, :steering, "Do not make that change"),
              trace_item(2, :answer, "Understood")
            ]
          }
        ]
      }
    ]

    assert HistoryInput.build_input_items(history) == [
             user_responses_message("Do not make that change"),
             assistant_responses_message("Understood", "final_answer")
           ]

    assert ChatHistory.build_messages(history) == [
             %{"role" => "user", "content" => "Do not make that change"},
             %{"role" => "assistant", "content" => "Understood"}
           ]

    assert GooglePayload.build_input_steps(history) == [
             google_user_input("Do not make that change"),
             google_model_output("Understood")
           ]
  end

  defp equivalent_adapters(Responses), do: [ResponsesWss]
  defp equivalent_adapters(_module), do: []

  # {module, raw_request, steering, context, input key, expected input}
  defp steering_case(:responses) do
    input = [
      user_responses_message("Start"),
      %{"type" => "reasoning", "encrypted_content" => "opaque"},
      %{"type" => "function_call_output", "call_id" => "call_1", "output" => "done"}
    ]

    {Responses,
     %{
       "model" => "gpt-5",
       "input" => input,
       "instructions" => "System",
       "custom_parameter" => true
     }, [%{text: "Change direction", placement: :after_response}, "And be concise"], %{}, "input",
     input ++
       [user_responses_message("Change direction"), user_responses_message("And be concise")]}
  end

  defp steering_case(:anthropic) do
    start = %{"role" => "user", "content" => [%{"type" => "text", "text" => "Start"}]}

    tool_use = %{
      "role" => "assistant",
      "content" => [
        %{"type" => "tool_use", "id" => "toolu_1", "name" => "lookup", "input" => %{}}
      ]
    }

    tool_result = %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "done"}

    {AnthropicMessages,
     %{
       "model" => "claude-sonnet-4",
       "messages" => [start, tool_use, %{"role" => "user", "content" => [tool_result]}],
       "max_tokens" => 100,
       "stream" => true
     }, [%{text: "Change direction"}, %{text: "And be concise"}], %{cache_control_enabled: false},
     "messages",
     [
       start,
       tool_use,
       %{
         "role" => "user",
         "content" => [
           tool_result,
           %{"type" => "text", "text" => "Change direction"},
           %{"type" => "text", "text" => "And be concise"}
         ]
       }
     ]}
  end

  defp steering_case(:openrouter) do
    messages = [
      %{"role" => "user", "content" => "Start"},
      %{
        "role" => "assistant",
        "content" => "",
        "tool_calls" => [
          %{
            "id" => "call_1",
            "type" => "function",
            "function" => %{"name" => "lookup", "arguments" => "{}"}
          }
        ]
      },
      %{"role" => "tool", "tool_call_id" => "call_1", "content" => "done"}
    ]

    {OpenRouterChatCompletion,
     %{"model" => "openai/gpt-5", "messages" => messages, "stream" => true},
     ["Change direction", %{text: "And be concise"}], %{cache_control_enabled: false}, "messages",
     messages ++
       [
         %{"role" => "user", "content" => "Change direction"},
         %{"role" => "user", "content" => "And be concise"}
       ]}
  end

  defp steering_case(:google) do
    input = [
      %{"type" => "user_input", "content" => [%{"type" => "text", "text" => "Start"}]},
      %{"type" => "function_result", "call_id" => "call_1", "result" => "done"}
    ]

    {GoogleInteractions,
     %{"model" => "gemini-2.5-flash", "input" => input, "stream" => true, "store" => false},
     [%{text: "Change direction"}, "And be concise"], %{}, "input",
     input ++ [google_user_input("Change direction"), google_user_input("And be concise")]}
  end

  defp steering_case(:demo) do
    start = %{"role" => "user", "content" => "Start"}

    {Demo, %{"messages" => [start]}, ["Change direction"], %{}, "messages",
     [start, %{"role" => "user", "content" => "Change direction"}]}
  end

  defp canonical_history do
    [
      %{
        role: :assistant,
        steps: [
          %{
            sequence: 1,
            items: [
              trace_item(1, :answer, "Checking"),
              historical_reasoning_item(2),
              tool_call_item(3),
              tool_result_item(4),
              orphan_tool_call_item(5),
              trace_item(6, :steering, "Use the new source")
            ]
          },
          %{sequence: 2, items: [trace_item(1, :answer, "Updated answer")]}
        ]
      }
    ]
  end

  defp trace_item(sequence, type, text) do
    %{
      sequence: sequence,
      type: type,
      contents: [%{sequence: 1, kind: :text, content_text: text}]
    }
  end

  defp handoff_history_content(sequence, text, role, created_at) do
    %{
      sequence: sequence,
      kind: :text,
      content_text: text,
      content_json: %{
        "entry_kind" => "message",
        "role" => role,
        "created_at" => created_at
      }
    }
  end

  defp historical_reasoning_item(sequence) do
    %{
      sequence: sequence,
      type: :reasoning,
      contents: [
        %{sequence: 1, kind: :text, content_text: "Persisted reasoning must not be replayed"},
        %{
          sequence: 10_000,
          kind: :opaque,
          content_json: %{
            "google_interaction_step" => %{
              "type" => "thought",
              "signature" => "historical_thought_signature",
              "summary" => [
                %{"type" => "text", "text" => "Persisted reasoning must not be replayed"}
              ]
            }
          }
        }
      ]
    }
  end

  defp tool_call_item(sequence) do
    %{
      id: 101,
      sequence: sequence,
      type: :tool_call,
      contents: [
        %{
          sequence: 10_000,
          kind: :opaque,
          content_json: %{
            "tool_call_id" => "call_1",
            "name" => "lookup",
            "arguments" => %{"query" => "old"}
          }
        }
      ]
    }
  end

  defp tool_result_item(sequence) do
    %{
      sequence: sequence,
      type: :tool_result,
      tool_call_item_id: 101,
      contents: [
        %{sequence: 1, kind: :text, content_text: "done"},
        %{
          sequence: 10_000,
          kind: :opaque,
          content_json: %{"tool_call_id" => "call_1", "name" => "lookup"}
        }
      ]
    }
  end

  defp orphan_tool_call_item(sequence) do
    %{
      id: 102,
      sequence: sequence,
      type: :tool_call,
      contents: [
        %{
          sequence: 10_000,
          kind: :opaque,
          content_json: %{
            "tool_call_id" => "call_orphan",
            "name" => "lookup",
            "arguments" => %{"query" => "never completed"}
          }
        }
      ]
    }
  end

  defp user_responses_message(text) do
    %{
      "type" => "message",
      "role" => "user",
      "content" => [%{"type" => "input_text", "text" => text}]
    }
  end

  defp assistant_responses_message(text, phase) do
    %{
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "phase" => phase,
      "content" => [
        %{"type" => "output_text", "text" => text, "annotations" => []}
      ]
    }
  end

  defp google_user_input(text) do
    %{"type" => "user_input", "content" => [%{"type" => "text", "text" => text}]}
  end

  defp google_model_output(text) do
    %{"type" => "model_output", "content" => [%{"type" => "text", "text" => text}]}
  end
end
