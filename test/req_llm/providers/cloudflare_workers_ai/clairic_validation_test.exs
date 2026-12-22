defmodule ReqLLM.Providers.CloudflareWorkersAI.ClairicValidationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.CloudflareWorkersAI.Clairic

  @account_id "0123456789abcdef0123456789abcdef"
  @state "Invoice INV-7. Total due: $12.50."
  @fields %{total: %{type: :number, decimals: 2}}

  defp opts(extra \\ []) do
    Keyword.merge(
      [
        account_id: @account_id,
        api_key: "cf-test-token",
        req_http_options: [plug: fn _conn -> flunk("unexpected HTTP request") end]
      ],
      extra
    )
  end

  defp rejection(model, state, fields, opts) do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             Clairic.extract(model, state, fields, opts)

    parameter
  end

  test "rejects unsupported models and non-text states" do
    for {model, state} <- [{"clairic-pro", @state}, {"clairic", 42}, {"clairic", nil}] do
      assert rejection(model, state, @fields, opts()) ==
               "Clairic requires a supported model and a text state"
    end
  end

  test "rejects blank and invalid UTF-8 states" do
    for state <- ["   ", <<0xFF, 0xFE>>] do
      assert rejection("clairic", state, @fields, opts()) ==
               "Clairic state must be non-empty UTF-8 text"
    end
  end

  test "rejects empty or non-map field collections" do
    for fields <- [%{}, [total: %{type: :number}], URI.parse("https://example.com")] do
      assert rejection("clairic", @state, fields, opts()) ==
               "Clairic requires a non-empty field map"
    end
  end

  test "rejects blank field names and specs that are not maps" do
    assert rejection("clairic", @state, %{"  " => %{type: :text}}, opts()) ==
             "Clairic field names must be non-empty UTF-8 strings"

    assert rejection("clairic", @state, %{total: :number}, opts()) ==
             "Clairic fields must map names to field maps"

    assert rejection("clairic", @state, %{1 => %{type: :text}}, opts()) ==
             "Clairic fields must map names to field maps"
  end

  test "rejects field data that cannot be encoded as JSON" do
    fields = %{total: %{type: :number, instructions: {:not, :json}}}

    assert rejection("clairic", @state, fields, opts()) ==
             "Clairic fields must contain JSON data"
  end

  test "rejects unknown, mistyped and duplicated options" do
    for bad_opts <- [
          opts(temperature: 0.2),
          opts(max_retries: -1),
          opts(receive_timeout: 0)
        ] do
      assert rejection("clairic", @state, @fields, bad_opts) == "Invalid Clairic options"
    end

    assert rejection("clairic", @state, @fields, opts() ++ [api_key: "second"]) ==
             "Clairic options must be a keyword list with unique keys"

    assert rejection("clairic", @state, @fields, %{account_id: @account_id}) ==
             "Clairic options must be a keyword list with unique keys"
  end

  test "rejects base URLs that are not plain HTTP(S) endpoints" do
    for base_url <- [
          "ftp://api.example.com",
          "https://user@api.example.com",
          "https://api.example.com/?x=1",
          "not a url"
        ] do
      assert rejection("clairic", @state, @fields, opts(base_url: base_url)) ==
               "Clairic requires an HTTP or HTTPS base URL"
    end
  end

  test "requires an account ID when no options are given" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
             Clairic.extract("clairic", @state, @fields)

    assert parameter == "Clairic requires a 32-character hexadecimal account ID"
  end
end
