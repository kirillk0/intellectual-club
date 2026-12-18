defmodule IntellectualClub.Tools.Drivers.NativeWebSearchTest do
  use ExUnit.Case, async: true

  # The test server reports each request before answering it and the driver is
  # synchronous, so after `execute/3` returns every request is in the mailbox.
  alias IntellectualClub.Tools.{ToolInstance, Executor}
  alias IntellectualClub.Tools.Drivers.NativeWebSearch, as: Driver
  alias IntellectualClub.TestSupport.WebSearchServer

  test "search falls through HTTP and credential errors, redacts keys, and preserves diagnostics when truncated" do
    base =
      server(fn
        "/brave/web/search", _ ->
          {402, %{"error" => "Credits exhausted: secret-brave"}}

        "/exa/search", _ ->
          {200,
           %{
             "results" => [
               %{
                 "url" => "https://example.org",
                 "title" => "Example",
                 "highlights" => [String.duplicate("content ", 100)]
               }
             ]
           }}
      end)

    tool =
      tool(base, ~w(brave tavily exa), %{
        "brave_api_key" => "secret-brave",
        "exa_api_key" => "secret-exa"
      })

    assert {:ok, result} = Driver.execute(tool, "web_search", %{"query" => "example"})
    refute result.raw["isError"]
    assert length(result.raw["warnings"]) == 2
    assert Enum.map(result.raw["attempts"], & &1["provider"]) == ~w(brave tavily exa)
    assert result.raw["provider"] == "exa"
    assert result.text =~ "Provider: exa"
    assert result.text =~ "[REDACTED]"
    refute result.text =~ "secret-brave"
    limited = Executor.limit_execution_result(result, 20)
    assert limited.raw["truncated"]
    assert limited.raw["attempts"] == result.raw["attempts"]
    assert limited.raw["warnings"] == result.raw["warnings"]
    assert limited.raw["provider"] == "exa"
    assert_receive {:web_request, "/brave/web/search", _, _}
    assert_receive {:web_request, "/exa/search", _, _}
    refute_received {:web_request, "/brave/web/search", _, _}
  end

  test "Brave 429 and empty TinyFish results fall through to Firecrawl with only supported filters" do
    query = ~s("Василий Казуров" "интервью" "Коррозия" "год")

    base =
      server(fn
        "/brave/web/search", params ->
          assert params["q"] == query
          assert params["search_lang"] == "ru"
          {429, %{"error" => "Rate limited"}}

        "/tinyfish", params ->
          assert params["query"] == query
          assert params["language"] == "ru"
          assert params["location"] == "RU"
          {200, %{"results" => [], "total_results" => 0}}

        "/firecrawl/search", params ->
          assert params["query"] == query
          assert params["country"] == "RU"
          refute Map.has_key?(params, "search_lang")

          {200,
           %{
             "data" => %{
               "web" => [%{"url" => "https://example.org/interview", "title" => "Interview"}]
             }
           }}
      end)

    assert {:ok, result} =
             Driver.execute(tool(base, ~w(brave tinyfish firecrawl)), "web_search", %{
               "query" => query,
               "country" => "RU",
               "search_lang" => "ru"
             })

    refute result.raw["isError"]
    assert Enum.map(result.raw["attempts"], & &1["provider"]) == ~w(brave tinyfish firecrawl)
    assert Enum.map(result.raw["attempts"], & &1["status"]) == ~w(error empty success)
    assert hd(result.raw["attempts"])["http_status"] == 429
    assert length(result.raw["warnings"]) == 2
    assert result.text =~ "tinyfish (tinyfish): Provider returned no search results."
    assert hd(result.raw["results"])["url"] == "https://example.org/interview"
    assert result.raw["provider"] == "firecrawl"
    assert result.text =~ "Provider: firecrawl"

    limited = Executor.limit_execution_result(result, 20)
    assert limited.raw["attempts"] == result.raw["attempts"]
    assert limited.raw["warnings"] == result.raw["warnings"]

    for path <- ["/brave/web/search", "/tinyfish", "/firecrawl/search"] do
      assert_receive {:web_request, ^path, _, _}
      refute_received {:web_request, ^path, _, _}
    end
  end

  test "nonempty search results stop fallback" do
    base =
      server(fn "/brave/web/search", _ ->
        {200, %{"web" => %{"results" => [%{"url" => "https://example.org"}]}}}
      end)

    assert {:ok, result} =
             Driver.execute(tool(base, ~w(brave tavily)), "web_search", %{"query" => "q"})

    refute result.raw["isError"]
    assert length(result.raw["attempts"]) == 1
    assert result.raw["warnings"] == []
    assert result.raw["provider"] == "brave"
    assert result.text =~ "Provider: brave"
    assert_receive {:web_request, "/brave/web/search", _, _}
    refute_received {:web_request, "/tavily/search", _, _}
  end

  test "all empty responses exhaust the chain without becoming an error" do
    base =
      server(fn
        "/brave/web/search", _ -> {200, %{"type" => "search", "query" => %{}}}
        "/tavily/search", _ -> {200, %{"results" => [], "warning" => "Provider warning"}}
        "/exa/search", _ -> {200, %{"results" => []}}
      end)

    for providers <- [~w(brave), ~w(brave tavily exa)] do
      assert {:ok, result} =
               Driver.execute(tool(base, providers), "web_search", %{"query" => "empty"})

      refute result.raw["isError"]
      assert result.raw["results"] == []
      assert result.text =~ "(no results)"
      refute result.text =~ "All configured providers failed."
      assert Map.has_key?(result.raw, "provider") and is_nil(result.raw["provider"])
      refute result.text =~ "Provider:"
      assert Enum.map(result.raw["attempts"], & &1["provider"]) == providers
      assert Enum.all?(result.raw["attempts"], &(&1["status"] == "empty"))
      if "tavily" in providers, do: assert(result.text =~ "tavily: Provider warning")
    end
  end

  test "valid empty responses remain distinct from errors in either provider order" do
    base =
      server(fn
        "/brave/web/search", %{"q" => "malformed"} -> {200, %{"unexpected" => true}}
        "/brave/web/search", _ -> {429, %{}}
        "/tavily/search", _ -> {200, %{"results" => []}}
        "/exa/search", _ -> {500, %{}}
      end)

    for providers <- [~w(brave tavily exa), ~w(tavily brave exa)],
        query <- ["rate limited", "malformed"] do
      assert {:ok, result} =
               Driver.execute(tool(base, providers), "web_search", %{"query" => query})

      refute result.raw["isError"]
      assert result.raw["results"] == []
      assert result.text =~ "(no results)"
      assert Enum.map(result.raw["attempts"], & &1["provider"]) == providers
      assert length(result.raw["warnings"]) == 3
    end

    assert {:ok, failed} =
             Driver.execute(tool(base, ~w(brave exa)), "web_search", %{"query" => "q"})

    assert failed.raw["isError"]
    assert failed.text =~ "All configured providers failed."
    assert is_nil(failed.raw["provider"])
  end

  test "providers ignore unsupported filters without dropping them for later attempts" do
    base =
      server(fn
        "/tavily/search", _ -> {200, %{"results" => []}}
        "/exa/search", _ -> {200, %{"results" => []}}
        "/brave/web/search", _ -> {200, %{"web" => %{"results" => []}}}
      end)

    filters = %{"country" => "US", "search_lang" => "en", "offset" => 2, "safesearch" => "strict"}
    tool = tool(base, ~w(tavily exa brave))
    assert {:ok, result} = Driver.execute(tool, "web_search", Map.put(filters, "query", "q"))

    refute result.raw["isError"]
    assert Enum.map(result.raw["attempts"], & &1["status"]) == ~w(empty empty empty)
    assert_received {:web_request, "/tavily/search", tavily, _}
    assert Map.take(tavily, Map.keys(filters)) == %{}
    assert_received {:web_request, "/exa/search", exa, _}
    assert exa["userLocation"] == "US"
    assert Map.take(exa, Map.keys(filters)) == %{}
    assert_received {:web_request, "/brave/web/search", brave, _}
    assert Map.take(brave, Map.keys(filters)) == %{filters | "offset" => "2"}
  end

  test "invalid arguments make no requests" do
    tool = tool(server(fn _, _ -> {500, %{}} end), ~w(tavily brave))
    assert {:error, _} = Driver.execute(tool, "web_search", %{"query" => %{"bad" => true}})
    assert {:error, _} = Driver.execute(tool, "web_search", %{"query" => "q", "offset" => -1})
    assert {:error, _} = Driver.execute(tool, "web_fetch", %{"urls" => ["file:///tmp/private"]})
    refute_received {:web_request, _, _, _}
  end

  test "fetch retries only failed URLs and preserves input order across providers" do
    urls = ["https://example.org/good", "https://example.org/bad"]

    base =
      server(fn
        "/tavily/extract",
        %{"urls" => [url], "extract_depth" => "advanced", "format" => "markdown"} ->
          if String.ends_with?(url, "/good"),
            do: {200, %{"results" => [%{"url" => url, "raw_content" => "First page"}]}},
            else:
              {200,
               %{"results" => [], "failed_results" => [%{"url" => url, "error" => "blocked"}]}}

        "/tinyfish-fetch", %{"urls" => [url], "format" => "markdown"} ->
          assert String.ends_with?(url, "/bad")
          {200, %{"results" => [%{"url" => url, "text" => "Second page"}]}}
      end)

    assert {:ok, result} =
             Driver.execute(tool(base, ~w(tavily tinyfish)), "web_fetch", %{
               "urls" => urls ++ [hd(urls)]
             })

    assert Enum.map(result.raw["results"], & &1["url"]) == urls
    assert Enum.map(result.raw["results"], & &1["provider"]) == ~w(tavily tinyfish)
    assert length(result.raw["attempts"]) == 3
    assert length(result.raw["warnings"]) == 1
    refute result.raw["isError"]
  end

  test "Brave fetch reads a complete cached document without credentials or exposing auth headers" do
    text = String.duplicate("Readable paragraph. ", 10_000) <> "FINAL_MARKER"
    base = server(fn "/document", _ -> {200, "text/plain", text} end)
    tool = tool(base, ["brave"], %{})

    for cached <- [false, true] do
      assert {:ok, result} = Driver.execute(tool, "web_fetch", %{"urls" => [base <> "/document"]})
      refute result.raw["isError"]
      assert result.text =~ "FINAL_MARKER"
      assert hd(result.raw["results"])["cached"] == cached
      assert hd(result.raw["attempts"])["backend"] == "web_reader"
      assert result.raw["warnings"] == []
    end

    assert_receive {:web_request, "/document", _, headers}

    refute Enum.any?(headers, fn {key, _} ->
             key in ["x-subscription-token", "authorization", "x-api-key"]
           end)

    refute_received {:web_request, "/document", _, _}
  end

  test "Brave fetch preserves HTML hyperlinks as Markdown with absolute destinations" do
    html = ~s(<html><body><a href="../guide?q=1&amp;p=2">Guide</a></body></html>)
    base = server(fn "/docs/page", _ -> {200, "text/html", html} end)

    assert {:ok, result} =
             Driver.execute(tool(base, ["brave"], %{}), "web_fetch", %{
               "urls" => [base <> "/docs/page"]
             })

    refute result.raw["isError"]
    assert result.text =~ "[Guide](#{base}/guide?q=1&p=2)"
    assert hd(result.raw["results"])["text"] =~ "[Guide](#{base}/guide?q=1&p=2)"
  end

  test "local reader failures fall through to a remote reader and vice versa" do
    base =
      server(fn
        "/blocked", _ ->
          {403, "text/plain", "Blocked: private-error-body-marker"}

        "/readable", _ ->
          {200, "text/plain", "Local result"}

        "/tavily/extract", %{"urls" => [url]} ->
          if String.ends_with?(url, "/blocked"),
            do: {200, %{"results" => [%{"url" => url, "raw_content" => "Remote result"}]}},
            else: {500, %{}}
      end)

    assert {:ok, remote} =
             Driver.execute(tool(base, ~w(brave tavily)), "web_fetch", %{
               "urls" => [base <> "/blocked"]
             })

    assert hd(remote.raw["results"])["provider"] == "tavily"
    assert hd(remote.raw["attempts"])["http_status"] == 403
    refute remote.text =~ "private-error-body-marker"
    refute Jason.encode!(remote.raw) =~ "private-error-body-marker"

    assert {:ok, local} =
             Driver.execute(tool(base, ~w(tavily brave)), "web_fetch", %{
               "urls" => [base <> "/readable"]
             })

    assert hd(local.raw["results"])["backend"] == "web_reader"
  end

  test "attempt deadlines trigger fallback without retrying the stalled provider" do
    parent = self()

    base =
      server(fn
        "/brave/web/search", _ -> {:wait, parent}
        "/exa/search", _ -> {200, %{"results" => []}}
      end)

    tool = tool(base, ~w(brave exa))
    tool = %{tool | config: Map.put(tool.config, "timeout_seconds", 0.1)}
    assert {:ok, result} = Driver.execute(tool, "web_search", %{"query" => "q"})
    refute result.raw["isError"]
    assert hd(result.raw["attempts"])["code"] in ["timeout", "transport_error"]
    assert_receive {:waiting, handler}
    send(handler, :continue)
    assert length(result.raw["attempts"]) == 2
  end

  for {function, args, count} <- [
        {"web_search", %{"query" => "waiting"}, 1},
        {"web_fetch", %{"urls" => ["https://example.org/one", "https://example.org/two"]}, 2}
      ] do
    @tag :whitebox
    @tag function: function, args: args, attempts: count
    test "#{function} stops local attempts when its caller exits", context do
      test = self()
      base = server(fn _, _ -> {:wait, test} end)
      tool = tool(base, ["tavily"])
      supervisor = start_supervised!(Task.Supervisor)

      caller =
        Task.Supervisor.async_nolink(supervisor, fn ->
          Driver.execute(tool, context.function, context.args)
        end)

      handlers =
        for _ <- 1..context.attempts do
          assert_receive {:waiting, handler}, 5_000
          on_exit(fn -> send(handler, :continue) end)
          handler
        end

      attempts =
        IntellectualClub.Tools.WebSearchTaskSupervisor
        |> Task.Supervisor.children()
        |> Enum.filter(fn pid ->
          case Process.info(pid, :dictionary) do
            {:dictionary, dictionary} -> caller.pid in Keyword.get(dictionary, :"$callers", [])
            nil -> false
          end
        end)

      assert length(attempts) == context.attempts
      monitors = Enum.map(attempts, &{&1, Process.monitor(&1)})
      Task.shutdown(caller, :brutal_kill)

      for {pid, monitor} <- monitors do
        assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000
      end

      Enum.each(handlers, &send(&1, :continue))
    end
  end

  test "Exa and Firecrawl request maximum cleaning and preserve provider warnings" do
    base =
      server(fn
        "/exa/contents", payload ->
          assert payload["maxAgeHours"] == 0
          assert payload["text"] == %{"verbosity" => "compact", "includeHtmlTags" => false}

          {200,
           %{
             "results" => [
               %{
                 "id" => hd(payload["urls"]),
                 "url" => "https://example.org/final",
                 "text" => "Exa content"
               }
             ]
           }}

        "/firecrawl/scrape", payload ->
          assert payload["onlyCleanContent"] and payload["onlyMainContent"]
          assert payload["formats"] == ["markdown"]

          {200,
           %{
             "data" => %{"markdown" => "Clean content", "metadata" => %{"title" => "Title"}},
             "warning" => "Cleaning limit reached"
           }}
      end)

    for provider <- ~w(exa firecrawl) do
      assert {:ok, result} =
               Driver.execute(tool(base, [provider]), "web_fetch", %{
                 "urls" => ["https://example.org"]
               })

      refute result.raw["isError"]
      if provider == "firecrawl", do: assert(result.text =~ "Cleaning limit reached")
    end
  end

  test "all errors and partial results are distinguished" do
    base =
      server(fn
        "/good", _ -> {200, "text/plain", "Good content"}
        _, _ -> {500, %{}}
      end)

    tool = tool(base, ["brave"], %{})
    assert {:ok, failed} = Driver.execute(tool, "web_fetch", %{"urls" => [base <> "/bad"]})
    assert failed.raw["isError"]

    assert {:ok, partial} =
             Driver.execute(tool, "web_fetch", %{"urls" => [base <> "/bad", base <> "/good"]})

    refute partial.raw["isError"]
    assert length(partial.raw["errors"]) == 1
    assert length(partial.raw["results"]) == 1
  end

  test "validates chain length, uniqueness, endpoints and numeric settings" do
    for config <- [
          %{"providers" => []},
          %{"providers" => ~w(brave brave)},
          %{"providers" => ~w(brave tavily tinyfish exa)},
          %{"providers" => ["unknown"]},
          %{"timeout_seconds" => 0},
          %{
            "provider_options" => %{
              "brave" => %{"api_base_url" => "https://secret:password@example.org"}
            }
          }
        ] do
      assert {:error, _} = Driver.validate_config(%ToolInstance{}, config, nil)
    end

    assert :ok = Driver.validate_config(%ToolInstance{}, %{}, nil)
  end

  defp tool(base, providers, secrets \\ nil) do
    secrets = secrets || Map.new(providers, &{&1 <> "_api_key", "secret-" <> &1})
    options = Map.new(providers, &{&1, %{"api_base_url" => base <> "/" <> &1}})

    options =
      if "tinyfish" in providers,
        do: put_in(options, ["tinyfish", "fetch_api_base_url"], base <> "/tinyfish-fetch"),
        else: options

    tool = %ToolInstance{
      id: System.unique_integer([:positive, :monotonic]),
      type: Driver.type(),
      config: %{"providers" => providers, "provider_options" => options},
      secrets: secrets
    }

    on_exit(fn ->
      File.rm_rf(Path.join([System.tmp_dir!(), "club_web_reader_cache", "tool_#{tool.id}"]))
    end)

    tool
  end

  defp server(handler) do
    {base_url, _port} =
      IntellectualClub.TestHttpServer.start_http_server!(
        {WebSearchServer, handler: handler, test_pid: self()}
      )

    base_url
  end
end
