defmodule OneAndDone.PlugTest do
  @moduledoc false
  use ExUnit.Case, async: true
  import Plug.Test

  doctest OneAndDone.Plug

  defmodule TestCache do
    @moduledoc """
    Agent for storing cached responses under test.
    """

    use Agent
    @default_state %{data: %{}, ttls: %{}}

    def start_link(_) do
      Agent.start_link(fn -> @default_state end, name: __MODULE__)
    end

    def get(key) do
      Agent.get(__MODULE__, fn cache ->
        with {:ok, ttl} <- Map.fetch(cache.ttls, key),
             :gt <- DateTime.compare(ttl, DateTime.utc_now()) do
          Map.get(cache.data, key)
        else
          _ -> nil
        end
      end)
    end

    def put(key, value, opts) do
      ttl = Keyword.fetch!(opts, :ttl)

      Agent.update(__MODULE__, fn cache ->
        cache
        |> put_in([:ttls, key], DateTime.utc_now() |> DateTime.add(ttl, :millisecond))
        |> put_in([:data, key], value)
      end)
    end

    def put_new(key, value, opts) do
      ttl = Keyword.fetch!(opts, :ttl)
      now = DateTime.utc_now()

      Agent.get_and_update(__MODULE__, fn cache ->
        with {:ok, expires_at} <- Map.fetch(cache.ttls, key),
             :gt <- DateTime.compare(expires_at, now) do
          {false, cache}
        else
          _ ->
            {true,
             cache
             |> put_in([:ttls, key], DateTime.add(now, ttl, :millisecond))
             |> put_in([:data, key], value)}
        end
      end)
    end

    def dump do
      Agent.get(__MODULE__, fn cache -> cache end)
    end

    def delete(key) do
      Agent.update(__MODULE__, fn %{data: data, ttls: ttls} ->
        %{
          data: Map.delete(data, key),
          ttls: Map.delete(ttls, key)
        }
      end)
    end

    def clear do
      Agent.update(__MODULE__, fn _ -> @default_state end)
    end
  end

  defmodule BrokenPutCache do
    @moduledoc false
    defdelegate get(key), to: TestCache
    defdelegate put_new(key, value, opts), to: TestCache
    defdelegate delete(key), to: TestCache
    def put(_key, _value, _opts), do: raise("cache unavailable")
  end

  defmodule BrokenDeleteCache do
    @moduledoc false
    defdelegate get(key), to: TestCache
    defdelegate put(key, value, opts), to: TestCache
    defdelegate put_new(key, value, opts), to: TestCache
    def delete(_key), do: raise("cache unavailable")
  end

  # Stores the claim but fails to report it, like a cache whose reply times out.
  defmodule BrokenPutNewCache do
    @moduledoc false
    defdelegate get(key), to: TestCache
    defdelegate put(key, value, opts), to: TestCache
    defdelegate delete(key), to: TestCache

    def put_new(key, value, opts) do
      TestCache.put_new(key, value, opts)
      raise "cache timed out"
    end
  end

  # Misses on the first read, like a request that checks the cache just before another one
  # finishes.
  defmodule StaleFirstReadCache do
    @moduledoc false
    def get(key) do
      if Process.put(:read_before?, true), do: TestCache.get(key), else: nil
    end

    defdelegate put(key, value, opts), to: TestCache
    defdelegate put_new(key, value, opts), to: TestCache
    defdelegate delete(key), to: TestCache
  end

  setup do
    start_supervised!(TestCache)

    :ok
  end

  @empty_cache_state %{data: %{}, ttls: %{}}

  describe "init/1" do
    test "raises an error if the cache is not set" do
      assert_raise OneAndDone.Errors.CacheMissingError, fn ->
        OneAndDone.Plug.init([])
      end
    end

    test "raises an error if the max_key_length is invalid" do
      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: "invalid")
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: -1)
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: 1.5)
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: :one)
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: :infinity)
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: [1, 2, 3])
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: %{"key" => "123"})
      end

      assert_raise OneAndDone.Errors.InvalidMaxKeyLengthError, fn ->
        OneAndDone.Plug.init(cache: TestCache, max_key_length: [key: 123])
      end
    end
  end

  @pre_plugs [{Plug.Parsers, parsers: [{:json, json_decoder: Jason}], pass: ["*/*"]}]

  describe "call/2" do
    test "does nothing with non-idempotent requests" do
      [:get, :delete, :patch]
      |> Enum.each(fn method ->
        conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", "123")

        assert Plug.run(conn, [{OneAndDone.Plug, cache: TestCache}]) == conn
        assert TestCache.dump() == @empty_cache_state
      end)
    end

    test "does nothing with put/post requests missing the idempotency-key header" do
      [:post, :put]
      |> Enum.each(fn method ->
        conn = conn(method, "/hello")
        assert Plug.run(conn, [{OneAndDone.Plug, cache: TestCache}]) == conn
        assert TestCache.dump() == @empty_cache_state
      end)
    end

    test "when the idempotency-key header is set, stores put/post requests in the cache" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        original_conn =
          conn(method, "/hello", Jason.encode!("some-body"))
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.run(@pre_plugs)

        conn =
          original_conn
          |> Plug.run([{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.send_resp(200, "Okay!")

        method_str = method |> Atom.to_string() |> String.upcase()

        refute Plug.run(original_conn, [{OneAndDone.Plug, cache: TestCache}]) == conn
        struct = TestCache.get({OneAndDone.Plug, method_str, "/hello", cache_key}) |> elem(1)

        assert struct == %OneAndDone.Response{
                 request_hash:
                   OneAndDone.Parser.build_request(original_conn) |> OneAndDone.Request.hash(),
                 body: "Okay!",
                 cookies: %{"some-cookie" => %{value: "value"}},
                 headers: [
                   {"cache-control", "max-age=0, private, must-revalidate"},
                   {"content-type", "text/plain; charset=utf-8"},
                   {"some-header", "value"}
                 ],
                 status: 200
               }
      end)
    end

    test "when we've seen a request before, we get the old response back" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        original_conn =
          conn(method, "/hello", Jason.encode!("some-body"))
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.send_resp(200, "Okay!")

        new_conn =
          conn(method, "/hello", Jason.encode!("some-body"))
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])

        assert new_conn.resp_body == original_conn.resp_body
        assert new_conn.resp_cookies == original_conn.resp_cookies

        assert new_conn.resp_headers -- [{"idempotent-replayed", "true"}] ==
                 original_conn.resp_headers

        assert new_conn.status == original_conn.status
      end)
    end

    test "when we've seen a request before, it halts the processing pipeline" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        _original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.send_resp(200, "Okay!")

        new_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])

        assert new_conn.state == :sent
      end)
    end

    test "when we've seen a request before, the idempotent-replayed header is set" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.send_resp(200, "Okay!")

        new_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])

        assert Plug.Conn.get_resp_header(new_conn, "idempotent-replayed") == ["true"]
        refute Plug.Conn.get_resp_header(original_conn, "idempotent-replayed") == ["true"]
      end)
    end

    test "requests that return error 4xx are not cached" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        _original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run([{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.send_resp(400, "Not okay!")

        new_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run([{OneAndDone.Plug, cache: TestCache}])

        refute Plug.Conn.get_resp_header(new_conn, "idempotent-replayed") == ["true"]
        refute TestCache.get({OneAndDone.Plug, cache_key})
      end)
    end

    test "by default, ignores x-request-id and returns original-x-request-id for the original request's x-request-id" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.put_resp_header("x-request-id", "1234")
          |> Plug.Conn.send_resp(200, "Okay!")

        new_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.Conn.put_resp_header("x-request-id", "5678")
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])

        refute Plug.Conn.get_resp_header(new_conn, "x-request-id") ==
                 Plug.Conn.get_resp_header(original_conn, "x-request-id")

        assert Plug.Conn.get_resp_header(new_conn, "original-x-request-id") ==
                 Plug.Conn.get_resp_header(original_conn, "x-request-id")
      end)
    end

    test "ignored response headers are returned without modification, but the original matching header is still returned" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        _original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(
            @pre_plugs ++
              [
                {OneAndDone.Plug, cache: TestCache, ignored_response_headers: ["some-header"]}
              ]
          )
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.put_resp_cookie("some-cookie", "value")
          |> Plug.Conn.put_resp_header("some-header", "value")
          |> Plug.Conn.send_resp(200, "Okay!")

        new_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.Conn.put_resp_header("some-header", "not the same value")
          |> Plug.run(
            @pre_plugs ++
              [
                {OneAndDone.Plug, cache: TestCache, ignored_response_headers: ["some-header"]}
              ]
          )

        assert ["not the same value"] == Plug.Conn.get_resp_header(new_conn, "some-header")
        assert ["value"] == Plug.Conn.get_resp_header(new_conn, "original-some-header")
      end)
    end

    test "respects TTL" do
      cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

      original_conn =
        conn(:post, "/hello", Jason.encode!("some-body"))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache, ttl: 0}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "value")
        |> Plug.Conn.put_resp_header("some-header", "value")
        |> Plug.Conn.send_resp(200, "Okay!")

      Process.sleep(10)

      new_conn =
        conn(:post, "/hello")
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "different value")
        |> Plug.Conn.put_resp_header("some-header", "different value")
        |> Plug.Conn.send_resp(201, "Different response")

      refute new_conn.resp_body == original_conn.resp_body
      refute new_conn.resp_cookies == original_conn.resp_cookies
      refute new_conn.resp_headers == original_conn.resp_headers
      refute new_conn.status == original_conn.status
    end

    test "respects a dynamic TTL" do
      cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

      original_conn =
        conn(:post, "/hello", Jason.encode!("some-body"))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(
          @pre_plugs ++
            [
              {OneAndDone.Plug,
               cache: TestCache, ttl: :timer.seconds(1), build_ttl_fn: fn _, ^cache_key -> 100 end}
            ]
        )
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "value")
        |> Plug.Conn.put_resp_header("some-header", "value")
        |> Plug.Conn.send_resp(200, "Okay!")

      Process.sleep(150)

      new_conn =
        conn(:post, "/hello")
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "different value")
        |> Plug.Conn.put_resp_header("some-header", "different value")
        |> Plug.Conn.send_resp(201, "Different response")

      refute new_conn.resp_body == original_conn.resp_body
      refute new_conn.resp_cookies == original_conn.resp_cookies
      refute new_conn.resp_headers == original_conn.resp_headers
      refute new_conn.status == original_conn.status
    end

    test "if two requests share the same key and path but have different methods, it doesn't matter" do
      cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

      original_conn =
        conn(:post, "/hello", Jason.encode!("some-body"))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "value")
        |> Plug.Conn.put_resp_header("some-header", "value")
        |> Plug.Conn.send_resp(200, "Okay!")

      failed_conn =
        conn(:put, "/hello", Jason.encode!(%{"key" => "different-body"}))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "different-value")
        |> Plug.Conn.put_resp_header("some-header", "different-value")
        |> Plug.Conn.send_resp(204, "Different Okay!")

      refute failed_conn.resp_body == original_conn.resp_body
      refute failed_conn.resp_cookies == original_conn.resp_cookies
      refute failed_conn.resp_headers == original_conn.resp_headers
      refute failed_conn.status == original_conn.status
    end

    test "if two requests share the same key and method but have different paths, it doesn't matter" do
      cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

      original_conn =
        conn(:post, "/hello", Jason.encode!("some-body"))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "value")
        |> Plug.Conn.put_resp_header("some-header", "value")
        |> Plug.Conn.send_resp(200, "Okay!")

      failed_conn =
        conn(:post, "/hello-again", Jason.encode!(%{"key" => "different-body"}))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "different-value")
        |> Plug.Conn.put_resp_header("some-header", "different-value")
        |> Plug.Conn.send_resp(204, "Different Okay!")

      refute failed_conn.resp_body == original_conn.resp_body
      refute failed_conn.resp_cookies == original_conn.resp_cookies
      refute failed_conn.resp_headers == original_conn.resp_headers
      refute failed_conn.status == original_conn.status
    end

    test "if two requests share the same key but don't match, it fails" do
      cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

      original_conn =
        conn(:post, "/hello", Jason.encode!(%{"key" => "some-body"}))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.put_resp_cookie("some-cookie", "value")
        |> Plug.Conn.put_resp_header("some-header", "value")
        |> Plug.Conn.send_resp(200, "Okay!")

      failed_conn =
        conn(:post, "/hello", Jason.encode!(%{"key" => "different-body"}))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])

      refute failed_conn.resp_body == original_conn.resp_body
      refute failed_conn.resp_cookies == original_conn.resp_cookies
      refute failed_conn.resp_headers == original_conn.resp_headers
      refute failed_conn.status == original_conn.status
    end

    test "requests that return error 5xx are cached by default" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        _original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(500, "Internal Server Error")

        method_str = method |> Atom.to_string() |> String.upcase()

        assert TestCache.get({OneAndDone.Plug, method_str, "/hello", cache_key}) != nil
      end)
    end

    test "requests that return error 5xx are not cached when capture_5xx_responses is false" do
      [:post, :put]
      |> Enum.each(fn method ->
        cache_key = :rand.uniform(1_000_000) |> Integer.to_string()

        _original_conn =
          conn(method, "/hello")
          |> Plug.Conn.put_req_header("idempotency-key", cache_key)
          |> Plug.run(
            @pre_plugs ++ [{OneAndDone.Plug, cache: TestCache, capture_5xx_responses: false}]
          )
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(500, "Internal Server Error")

        method_str = method |> Atom.to_string() |> String.upcase()

        assert TestCache.get({OneAndDone.Plug, method_str, "/hello", cache_key}) == nil
      end)
    end

    test "returns 400 for idempotency keys which are too long" do
      cache_key = String.duplicate("a", 259)

      conn =
        conn(:post, "/hello", Jason.encode!(%{"key" => "some-body"}))
        |> Plug.Conn.put_req_header("idempotency-key", cache_key)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, cache: TestCache}])

      assert conn.halted
      assert conn.status == 400
      assert ["application/json" <> _] = Plug.Conn.get_resp_header(conn, "content-type")
      assert conn.resp_body == ~s({"error": "idempotency_key_too_long"})
    end
  end

  describe "call/2 with claims" do
    @cache_key {OneAndDone.Plug, "POST", "/hello", "abc"}

    test "a second request gets a 409 while the first is being processed, then the response" do
      first = run_request(claim_ttl: 60_000)
      refute first.halted

      second = run_request(claim_ttl: 60_000)
      assert second.halted
      assert second.status == 409
      assert Plug.Conn.get_resp_header(second, "retry-after") == ["1"]
      assert ["application/json" <> _] = Plug.Conn.get_resp_header(second, "content-type")

      assert %{"error" => "A request with this idempotency key" <> _} =
               Jason.decode!(second.resp_body)

      Plug.Conn.send_resp(first, 200, "Okay!")

      third = run_request(claim_ttl: 60_000)
      assert third.status == 200
      assert third.resp_body == "Okay!"
      assert Plug.Conn.get_resp_header(third, "idempotent-replayed") == ["true"]
    end

    test "only one of many concurrent requests is processed" do
      results =
        1..50
        |> Enum.map(fn _ -> Task.async(fn -> run_request(claim_ttl: 60_000).status end) end)
        |> Task.await_many()

      assert Enum.count(results, &is_nil/1) == 1
      assert Enum.count(results, &(&1 == 409)) == 49
    end

    test "requests are all processed when claims are disabled" do
      refute run_request([]).halted
      refute run_request([]).halted
    end

    test "replays the response if the first request finishes while we claim the key" do
      run_request(claim_ttl: 60_000) |> Plug.Conn.send_resp(200, "Okay!")

      conn = run_request(claim_ttl: 60_000, cache: StaleFirstReadCache)
      assert conn.status == 200
      assert conn.resp_body == "Okay!"
    end

    test "releases the claim when the response isn't cached" do
      opts = [claim_ttl: 60_000, capture_5xx_responses: false]

      for status <- [400, 422, 500, 503] do
        conn = run_request(opts)
        refute conn.halted
        Plug.Conn.send_resp(conn, status, "Error")
        assert TestCache.get(@cache_key) == nil
      end
    end

    test "doesn't release a claim that belongs to another request" do
      conn = run_request(claim_ttl: 60_000)
      other_claim = OneAndDone.Claim.new()
      TestCache.put(@cache_key, other_claim, ttl: 60_000)

      Plug.Conn.send_resp(conn, 400, "Error")
      assert TestCache.get(@cache_key) == other_claim
    end

    test "still sends the response when releasing the claim fails" do
      attach_telemetry([:one_and_done, :request, :claim_release_failed])

      conn =
        run_request(claim_ttl: 60_000, cache: BrokenDeleteCache)
        |> Plug.Conn.send_resp(400, "Error")

      assert conn.status == 400
      assert_received {:telemetry, %{reason: %RuntimeError{}}}
    end

    test "releases the claim when the response can't be written to the cache" do
      opts = [claim_ttl: 60_000, cache: BrokenPutCache]

      conn = run_request([raise_on_cache_put_error: false] ++ opts)
      assert Plug.Conn.send_resp(conn, 200, "Okay!").status == 200
      assert TestCache.get(@cache_key) == nil

      conn = run_request(opts)

      assert_raise RuntimeError, "cache unavailable", fn ->
        Plug.Conn.send_resp(conn, 200, "Okay!")
      end

      assert TestCache.get(@cache_key) == nil
    end

    test "releases the claim when the cache fails after storing it" do
      assert_raise RuntimeError, "cache timed out", fn ->
        run_request(claim_ttl: 60_000, cache: BrokenPutNewCache)
      end

      assert TestCache.get(@cache_key) == nil
    end

    test "a claim can be replaced once it expires" do
      refute run_request(claim_ttl: 10).halted
      Process.sleep(20)
      refute run_request(claim_ttl: 10).halted
    end

    test "build_claim_ttl_fn enables claims per request" do
      refute run_request(build_claim_ttl_fn: fn _conn, "abc" -> nil end).halted
      assert TestCache.get(@cache_key) == nil

      refute run_request(build_claim_ttl_fn: fn _conn, "abc" -> 60_000 end).halted
      assert %OneAndDone.Claim{} = TestCache.get(@cache_key)
    end

    test "build_claim_ttl_fn falls back to claim_ttl" do
      refute run_request(claim_ttl: 60_000, build_claim_ttl_fn: fn _, _ -> nil end).halted
      assert %OneAndDone.Claim{} = TestCache.get(@cache_key)
    end
  end

  describe "call/2 when the response can't be cached" do
    test "raises by default" do
      conn = run_request(cache: BrokenPutCache)

      assert_raise RuntimeError, "cache unavailable", fn ->
        Plug.Conn.send_resp(conn, 200, "Okay!")
      end
    end

    test "sends the response and reports the failure when raise_on_cache_put_error is false" do
      attach_telemetry([:one_and_done, :request, :cache_put, :exception])

      conn =
        run_request(cache: BrokenPutCache, raise_on_cache_put_error: false)
        |> Plug.Conn.send_resp(200, "Okay!")

      assert conn.status == 200
      assert conn.resp_body == "Okay!"
      assert_received {:telemetry, %{reason: %RuntimeError{}}}
    end
  end

  defp run_request(opts) do
    conn(:post, "/hello", Jason.encode!(%{"key" => "some-body"}))
    |> Plug.Conn.put_req_header("idempotency-key", "abc")
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.run(@pre_plugs ++ [{OneAndDone.Plug, Keyword.merge([cache: TestCache], opts)}])
  end

  defp attach_telemetry(event) do
    test_pid = self()
    handler_id = make_ref()

    # Handlers are global and tests run concurrently, so only forward our own events.
    :telemetry.attach(
      handler_id,
      event,
      fn _, _, meta, _ -> if self() == test_pid, do: send(test_pid, {:telemetry, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end
end
