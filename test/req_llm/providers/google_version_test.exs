defmodule ReqLLM.Providers.GoogleVersionTest do
  @moduledoc """
  Tests for Google API version selection and validation.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Providers.Google.ModelSupport

  test "family hints affect the major version but do not select modern parameters" do
    model = %LLMDB.Model{provider: :google, id: "custom", family: "gemini-3.8-flash"}
    assert ModelSupport.gemini_3_family?(model)
    assert ModelSupport.gemini_3_or_later?(model)
    refute ModelSupport.legacy_gemini_version?(model)
    refute ModelSupport.modern_gemini_parameters?(model)

    assert ModelSupport.modern_gemini_parameters?(%{
             model
             | provider_model_id: "models/gemini-3.8-flash"
           })
  end

  test "an explicit capability key wins even if its value is nil or false" do
    for value <- [nil, false] do
      caps = %{"reasoning" => true, reasoning: value}
      assert ModelSupport.get_nested(caps, [:reasoning]) == value
    end

    assert ModelSupport.get_nested(%{reasoning: %{"effort" => :low}}, [:reasoning, :effort]) ==
             :low
  end

  describe "API version validation" do
    test "rejects v1 with grounding enabled" do
      result =
        ReqLLM.generate_text(
          "google:gemini-2.0-flash",
          "test",
          provider_options: [
            google_api_version: "v1",
            google_grounding: %{enable: true}
          ]
        )

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} = result
      assert error.parameter =~ "google_grounding requires google_api_version"
    end

    test "allows v1beta with grounding enabled" do
      opts = [
        provider_options: [
          google_api_version: "v1beta",
          google_grounding: %{enable: true}
        ]
      ]

      assert {:ok, request} =
               ReqLLM.Providers.Google.prepare_request(
                 :chat,
                 "google:gemini-2.0-flash",
                 "test",
                 opts
               )

      assert request.base_url == "https://generativelanguage.googleapis.com/v1beta"
    end

    test "defaults to v1beta without explicit version" do
      opts = [provider_options: []]

      assert {:ok, request} =
               ReqLLM.Providers.Google.prepare_request(
                 :chat,
                 "google:gemini-2.0-flash",
                 "test",
                 opts
               )

      assert request.base_url == "https://generativelanguage.googleapis.com/v1beta"
    end
  end
end
