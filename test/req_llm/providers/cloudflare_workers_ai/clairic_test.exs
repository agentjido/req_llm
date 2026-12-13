defmodule ReqLLM.Providers.CloudflareWorkersAI.ClairicTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.CloudflareWorkersAI.Clairic
  alias ReqLLM.Response

  @account_id "0123456789abcdef0123456789abcdef"
  @state "Invoice INV-7 from Northwind Supply. Total due: $0.00."
  @fields %{
    invoice_id: %{type: :text, instructions: "The invoice identifier."},
    total: %{type: :number, instructions: "The total amount due.", decimals: 2},
    po_number: %{type: :text, instructions: "The purchase order number, if printed."}
  }
  @fixture Path.expand("../fixtures/cloudflare_workers_ai/clairic-flash.json", __DIR__)

  test "posts native fields and retains spans, zero, null and usage" do
    native = @fixture |> File.read!() |> Jason.decode!()
    envelope = %{"success" => true, "errors" => [], "result" => native}

    adapter = fn request ->
      assert request.method == :post

      assert to_string(request.url) ==
               "https://api.cloudflare.com/client/v4/accounts/#{@account_id}/ai/run/@cf/cloudflare/clairic-flash"

      assert ReqLLM.HTTP.Request.get_header(request, "authorization") == "Bearer fixture-only"
      assert ReqLLM.HTTP.Request.get_header(request, "content-type") == "application/json"
      assert request.options.pool_timeout == 30_000
      body = Jason.decode!(request.body)
      assert body["state"] == @state
      assert body["model"] == "clairic-flash"
      assert body["fields"]["invoice_id"]["type"] == "text"
      assert body["fields"]["total"]["decimals"] == 2
      refute Map.has_key?(body, "questions")
      reply(200, envelope)
    end

    assert {:ok, %Response{} = response} =
             Clairic.extract("clairic-flash", @state, @fields, options(adapter))

    assert response.object["invoice_id"]["value"] == "INV-7"
    assert response.object["invoice_id"]["span"] == [8, 13]
    assert response.object["total"]["value"] == 0
    assert response.object["po_number"]["value"] == nil
    assert response.object["po_number"]["valid"]
    assert is_number(response.object["po_number"]["p_null"])
    assert response.usage.input_tokens == native["usage"]["input_tokens"]
    assert response.provider_meta.raw_response == envelope
  end

  test "preserves an incomplete field for the caller to handle" do
    answer = %{"type" => "text", "value" => nil, "valid" => false, "complete" => false}

    adapter = fn _request ->
      reply(200, %{
        "result" => %{
          "model" => "clairic",
          "answers" => %{"invoice_id" => answer},
          "usage" => %{},
          "truncated" => true
        }
      })
    end

    assert {:ok, %Response{object: %{"invoice_id" => ^answer}}} =
             Clairic.extract(
               "clairic",
               @state,
               Map.take(@fields, [:invoice_id]),
               options(adapter)
             )
  end

  test "reports failed and malformed Workers AI responses" do
    for body <- [
          %{"success" => false, "errors" => [%{"message" => "Request failed"}]},
          %{
            "success" => true,
            "result" => %{"model" => "clairic", "usage" => %{}, "answers" => %{}}
          },
          %{
            "success" => true,
            "result" => %{
              "model" => "clairic",
              "usage" => %{},
              "answers" => %{"invoice_id" => %{"type" => "number", "value" => 0}}
            }
          }
        ] do
      assert {:error, error} =
               Clairic.extract(
                 "clairic",
                 @state,
                 Map.take(@fields, [:invoice_id]),
                 options(fn _ -> reply(200, body) end)
               )

      assert Exception.message(error) =~ "Invalid or unsuccessful Clairic extraction response"
    end
  end

  test "rejects malformed account IDs, unsupported fields and colliding names before HTTP" do
    opts = [
      account_id: @account_id,
      api_key: "fixture-only",
      http_options: [adapter: fn _conn -> flunk("unexpected HTTP") end]
    ]

    for {fields, call_opts} <- [
          {@fields, Keyword.put(opts, :account_id, "../other")},
          {%{due: %{type: "date"}}, opts},
          {%{"invoice_id" => %{type: "text"}, invoice_id: %{type: "text"}}, opts}
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Clairic.extract("clairic", @state, fields, call_opts)
    end
  end

  test "preserves the HTTP status of a Workers AI error" do
    adapter = fn _ ->
      reply(401, %{"success" => false, "errors" => [%{"message" => "Unauthorized"}]})
    end

    assert {:error, %{status: 401}} =
             Clairic.extract("clairic", @state, @fields, options(adapter))
  end

  test "rejects invalid data and options before dispatch" do
    opts = options(fn _ -> flunk("unexpected dispatch") end)

    for {model, state, fields, extra} <- [
          {"unsupported", @state, @fields, []},
          {"clairic", "   ", @fields, []},
          {"clairic", @state, %{}, []},
          {"clairic", @state, %{nil => %{type: "text"}}, []},
          {"clairic", @state, %{bad: :text}, []},
          {"clairic", @state, %{name: %{type: "text", data: self()}}, []},
          {"clairic", @state, @fields, [base_url: "https://user@example.com"]},
          {"clairic", @state, @fields, [unknown: true]},
          {"clairic", @state, @fields, [account_id: @account_id]}
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Clairic.extract(model, state, fields, extra ++ opts)
    end
  end

  test "an old adapter cannot send a request through the legacy options" do
    opts = [
      account_id: @account_id,
      api_key: "offline",
      base_url: "http://127.0.0.1:1",
      req_http_options: [adapter: fn _ -> flunk("unexpected dispatch") end]
    ]

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             Clairic.extract("clairic", @state, @fields, opts)

    assert message =~ ":adapter"
  end

  defp reply(status, body) do
    {:ok, ReqLLM.HTTP.Response.new(status: status, body: Jason.encode!(body))}
  end

  defp options(adapter) do
    [
      account_id: @account_id,
      api_key: "fixture-only",
      max_retries: 0,
      http_options: [adapter: adapter]
    ]
  end
end
