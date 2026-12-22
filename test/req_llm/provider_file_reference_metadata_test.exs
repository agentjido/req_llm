defmodule ReqLLM.ProviderFileReferenceMetadataTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ProviderFileReference

  defp raw_part(reference) do
    %{type: :file, metadata: %{"req_llm" => %{"provider_file" => reference}}}
  end

  describe "metadata_path/0" do
    test "returns the reserved namespace path" do
      assert ProviderFileReference.metadata_path() == ["req_llm", "provider_file"]
    end
  end

  describe "ContentPart.owned_file_id/3 option validation" do
    test "rejects a file id that is not a string" do
      assert_raise ArgumentError, ~r/require a provider, non-empty reference ID/, fn ->
        ContentPart.owned_file_id(123, :openai)
      end
    end

    test "rejects a provider that normalizes to an empty string" do
      assert_raise ArgumentError, "provider must be a non-empty string", fn ->
        ContentPart.owned_file_id("file_1", "  ")
      end
    end

    test "rejects reserved metadata that is not a map" do
      assert_raise ArgumentError, "reserved req_llm content metadata must be a map", fn ->
        ContentPart.owned_file_id("file_1", :openai, metadata: %{"req_llm" => "oops"})
      end
    end

    test "rejects invalid option values with a message naming the option" do
      cases = [
        {[status: 123], "status must be an atom or non-empty string"},
        {[expires_at: 1_700_000_000], "expires_at must be a DateTime or ISO 8601 timestamp"},
        {[sha256: 42], "sha256 must be a non-empty string"},
        {[provider_metadata: [region: "us"]], "provider_metadata must be a map"},
        {[provider_metadata: %{1 => "x"}], "provider_metadata keys must be atoms or strings"}
      ]

      for {opts, message} <- cases do
        assert_raise ArgumentError, message, fn ->
          ContentPart.owned_file_id("file_1", :openai, opts)
        end
      end
    end

    test "normalizes atom and list provider metadata values to JSON-safe values" do
      part =
        ContentPart.owned_file_id("file_1", "OpenAI",
          purpose: :user_data,
          provider_metadata: %{state: :ready, tags: [:a, "b", 1]}
        )

      assert {:ok, reference} = ProviderFileReference.fetch(part)

      assert reference == %{
               "schema_version" => 1,
               "provider" => "openai",
               "reference_id" => "file_1",
               "purpose" => "user_data",
               "metadata" => %{"state" => "ready", "tags" => ["a", "b", 1]}
             }
    end
  end

  describe "fetch/1 and owned?/1" do
    test "reads atom-keyed ownership records and stringifies the known keys" do
      part = %{
        "type" => "file",
        "metadata" => %{
          req_llm: %{provider_file: %{provider: "openai", reference_id: "file_1", status: "ok"}}
        }
      }

      assert ProviderFileReference.fetch(part) ==
               {:ok, %{"provider" => "openai", "reference_id" => "file_1", "status" => "ok"}}

      assert ProviderFileReference.owned?(part)
    end

    test "treats parts without valid ownership metadata as unowned" do
      refute ProviderFileReference.owned?(%{type: :file, metadata: "not a map"})
      refute ProviderFileReference.owned?(%{type: :file})
      refute ProviderFileReference.owned?(raw_part(%{"provider" => "", "reference_id" => "f"}))
      refute ProviderFileReference.owned?(%{type: :text, text: "hi"})
      assert ProviderFileReference.redacted(%{type: :text}) == :error
    end
  end

  describe "redacted/1" do
    test "redacts URLs and sensitive keys inside nested provider metadata lists" do
      part =
        ContentPart.owned_file_id("file_1", :openai,
          provider_metadata: %{
            links: ["https://example.com/a", "note"],
            entries: [%{"session_token" => "abc", "label" => "kept"}]
          }
        )

      assert {:ok, redacted} = ProviderFileReference.redacted(part)
      assert redacted["reference_id"] == "[REDACTED]"
      assert redacted["metadata"]["links"] == ["[REDACTED]", "note"]

      assert redacted["metadata"]["entries"] == [
               %{"session_token" => "[REDACTED]", "label" => "kept"}
             ]
    end

    test "keeps metadata entries whose keys are not atoms or strings" do
      part = raw_part(%{"provider" => "openai", "reference_id" => "f", "metadata" => %{1 => "x"}})

      assert {:ok, %{"metadata" => %{1 => "x"}}} = ProviderFileReference.redacted(part)
    end
  end

  describe "validate_context/3" do
    test "returns :ok for values that are not contexts" do
      assert ProviderFileReference.validate_context(nil, :openai) == :ok
    end

    test "accepts matching references without a usable expiry" do
      parts = [
        ContentPart.owned_file_id("file_1", :openai),
        raw_part(%{"provider" => "openai", "reference_id" => "f2", "expires_at" => "not a date"}),
        raw_part(%{"provider" => "openai", "reference_id" => "f3", "expires_at" => 1_700_000_000})
      ]

      context = ReqLLM.Context.new([ReqLLM.Context.user(parts)])

      assert ProviderFileReference.validate_context(context, :openai,
               now: ~U[2099-01-01 00:00:00Z]
             ) == :ok
    end
  end
end
