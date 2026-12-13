defmodule IntellectualClub.Tools.ExecutorTest do
  use ExUnit.Case, async: true

  alias IntellectualClub.Tools.BackgroundTasksTool
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.Executor
  alias IntellectualClub.Tools.ToolInstance

  # Limited tool instances get unique ids, so the shared RateLimiter needs no reset.

  test "only long-running native functions explicitly opt into steering interruption" do
    cases = [
      {"native-agent-management", ~w(sleep),
       ~w(spawn fork spawn_background fork_background followup_subchat followup_subchat_background steer_subchat handoff)},
      {"native-bot-subagent", [],
       ~w(spawn spawn_background followup_subchat followup_subchat_background steer_subchat)},
      {"native-web-search", ~w(web_search web_fetch), []},
      {"native-web-reader", ~w(read_url search_url), []},
      {"native-knowledge-library", ~w(search_blocks),
       ~w(list_blocks read_block create_block edit_block delete_block)},
      {"native-artifact-reader", [], ~w(read_file search_file read_image read_audio upload_file)},
      {"native-game-tools", [], ~w(random_select)},
      {"ssh", [],
       ~w(run_command run_command_background download_file upload_file read_image read_audio)}
    ]

    Enum.each(cases, fn {type, safe, ordinary} ->
      tool = %ToolInstance{type: type, config: %{}, secrets: %{}}

      Enum.each(
        safe,
        &assert(Executor.safe_to_interrupt?(%{"custom" => tool}, "custom__" <> &1, nil))
      )

      Enum.each(
        ordinary,
        &refute(Executor.safe_to_interrupt?(%{"custom" => tool}, "custom__" <> &1, nil))
      )

      refute Executor.safe_to_interrupt?(%{"custom" => tool}, "custom__unknown", nil)
    end)

    bg_tools = %{BackgroundTasksTool.alias_name() => BackgroundTasksTool.builtin_marker()}
    assert Executor.safe_to_interrupt?(bg_tools, "background_tasks__wait", nil)
    refute Executor.safe_to_interrupt?(bg_tools, "background_tasks__cancel", nil)
    refute Executor.safe_to_interrupt?(bg_tools, "background_tasks__unknown", nil)
    refute Executor.safe_to_interrupt?(%{}, "background_tasks__wait", nil)
  end

  test "pinned reader names cannot bypass the executing model's modalities" do
    context = %ExecutionContext{supports_image_input: false, supports_audio_input: false}

    for type <- ["ssh", "native-artifact-reader"], name <- ["read_audio", "read_image"] do
      tools = %{"files" => %ToolInstance{type: type}}
      result = Executor.execute_llm_tool(tools, "files__" <> name, %{}, context)
      assert result.raw["isError"]
      assert result.raw["code"] == "unsupported_media_modality"
      assert result.media == []
    end
  end

  test "sanitize_execution_result removes null bytes recursively" do
    result = %ExecutionResult{
      text: "ab" <> <<0>> <> "cd",
      raw: %{
        "stdout" => "he" <> <<0>> <> "llo",
        "nested" => [
          %{"value" => <<0>> <> "tail"},
          {"tuple" <> <<0>>, "item" <> <<0>>}
        ]
      },
      media: [%{filename: "image" <> <<0>> <> ".png"}],
      artifacts: [%{filename: "file" <> <<0>> <> ".bin"}]
    }

    sanitized = Executor.sanitize_execution_result(result)

    assert sanitized.text == "abcd"
    assert sanitized.raw["stdout"] == "hello"
    assert sanitized.raw["nested"] == [%{"value" => "tail"}, {"tuple", "item"}]
    assert sanitized.media == [%{filename: "image.png"}]
    assert sanitized.artifacts == [%{filename: "file.bin"}]
    refute contains_null_byte?(sanitized)
  end

  test "sanitize_execution_result converts invalid utf-8 recursively" do
    invalid = <<208, 194, 189>>

    result = %ExecutionResult{
      text: "head " <> invalid <> " tail",
      raw: %{
        "stdout" => invalid,
        invalid => %{"nested" => "value " <> invalid},
        "list" => [invalid, {"tuple", invalid}]
      },
      media: [%{filename: "image-" <> invalid <> ".png"}],
      artifacts: [%{filename: "file-" <> invalid <> ".bin"}]
    }

    sanitized = Executor.sanitize_execution_result(result)

    assert sanitized.text == "head ÐÂ½ tail"
    assert sanitized.raw["stdout"] == "ÐÂ½"
    assert sanitized.raw["ÐÂ½"] == %{"nested" => "value ÐÂ½"}
    assert sanitized.raw["list"] == ["ÐÂ½", {"tuple", "ÐÂ½"}]
    assert sanitized.media == [%{filename: "image-ÐÂ½.png"}]
    assert sanitized.artifacts == [%{filename: "file-ÐÂ½.bin"}]
    assert utf8_valid?(sanitized)
  end

  test "tool arguments are converted to a recursive string-key wire map" do
    tool = %ToolInstance{type: "native-game-tools", config: %{}, secrets: %{}}

    result =
      Executor.execute_llm_tool(%{"game" => tool}, "game__random_select", %{
        options: [%{option: "selected", weight: 1}]
      })

    assert result.text == "Selected option: selected"
    assert result.raw["selected_option"] == "selected"
  end

  test "limited tool calls pass through when a slot is available" do
    tool = limited_tool_instance()

    result = Executor.execute_llm_tool(%{"web" => tool}, "web__search", %{})

    assert %ExecutionResult{} = result
    assert result.raw["isError"] == true
    refute result.raw["code"] == "tool_busy"
  end

  test "limited tool calls return a tool error when backlog is too large" do
    tool = limited_tool_instance()

    _first = Executor.execute_llm_tool(%{"web" => tool}, "web__search", %{})
    result = Executor.execute_llm_tool(%{"web" => tool}, "web__search", %{})

    assert result.text == "Tool is busy. Try again later."
    assert result.raw["isError"] == true
    assert result.raw["error"] == "tool is busy"
    assert result.raw["code"] == "tool_busy"
  end

  test "background_tasks quasi-alias requires binding resolution and routes wait and cancel when enabled" do
    # Without background_tasks enabled in the resolved map, calls are rejected.
    disabled_wait =
      Executor.execute_llm_tool(%{}, "background_tasks__wait", %{"ids" => ["chat:1"]}, nil)

    assert disabled_wait.raw["isError"] == true
    assert disabled_wait.text == "Unknown tool alias"

    disabled_cancel =
      Executor.execute_llm_tool(%{}, "background_tasks__cancel", %{"id" => "chat:1"}, nil)

    assert disabled_cancel.raw["isError"] == true
    assert disabled_cancel.text == "Unknown tool alias"

    bg_tools = %{BackgroundTasksTool.alias_name() => BackgroundTasksTool.builtin_marker()}

    wait_result =
      Executor.execute_llm_tool(bg_tools, "background_tasks__wait", %{"ids" => ["chat:1"]}, nil)

    assert wait_result.raw["isError"] == true

    assert wait_result.text ==
             "Waiting for background tasks requires generation execution context."

    cancel_result =
      Executor.execute_llm_tool(bg_tools, "background_tasks__cancel", %{"id" => "chat:1"}, nil)

    assert cancel_result.raw["isError"] == true

    assert cancel_result.text ==
             "Canceling background tasks requires generation execution context."

    unknown_result = Executor.execute_llm_tool(bg_tools, "background_tasks__unknown", %{}, nil)
    assert unknown_result.raw["isError"] == true
    assert unknown_result.text == "Unknown background_tasks function: unknown"
  end

  defp limited_tool_instance do
    %ToolInstance{
      id: System.unique_integer([:positive, :monotonic]),
      type: "mcp-http",
      config: %{},
      secrets: %{},
      max_output_tokens: 20_000,
      rps_limit: 0.01
    }
  end

  defp contains_null_byte?(value) when is_binary(value) do
    :binary.match(value, <<0>>) != :nomatch
  end

  defp contains_null_byte?(%ExecutionResult{} = value) do
    value
    |> Map.from_struct()
    |> contains_null_byte?()
  end

  defp contains_null_byte?(value) when is_list(value) do
    Enum.any?(value, &contains_null_byte?/1)
  end

  defp contains_null_byte?(value) when is_map(value) do
    Enum.any?(value, fn {key, nested_value} ->
      contains_null_byte?(key) or contains_null_byte?(nested_value)
    end)
  end

  defp contains_null_byte?(value) when is_tuple(value) do
    value
    |> Tuple.to_list()
    |> Enum.any?(&contains_null_byte?/1)
  end

  defp contains_null_byte?(_value), do: false

  defp utf8_valid?(value) when is_binary(value), do: String.valid?(value)

  defp utf8_valid?(%ExecutionResult{} = value) do
    value
    |> Map.from_struct()
    |> utf8_valid?()
  end

  defp utf8_valid?(value) when is_list(value) do
    Enum.all?(value, &utf8_valid?/1)
  end

  defp utf8_valid?(value) when is_map(value) do
    Enum.all?(value, fn {key, nested_value} ->
      utf8_valid?(key) and utf8_valid?(nested_value)
    end)
  end

  defp utf8_valid?(value) when is_tuple(value) do
    value
    |> Tuple.to_list()
    |> Enum.all?(&utf8_valid?/1)
  end

  defp utf8_valid?(_value), do: true
end
