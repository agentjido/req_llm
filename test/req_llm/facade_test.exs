defmodule ReqLLM.FacadeTest do
  use ExUnit.Case, async: false

  test "application keys and environment variables use separate namespaces" do
    ReqLLM.TestSupport.ApplicationConfig.restore_on_exit([:demo_api_key])
    ReqLLM.Test.Env.restore_on_exit(["REQ_LLM_DEMO_KEY"])
    System.put_env("REQ_LLM_DEMO_KEY", "env")
    assert :ok = ReqLLM.put_key(:demo_api_key, "app")
    assert ReqLLM.get_key(:demo_api_key) == "app"
    assert ReqLLM.get_key("REQ_LLM_DEMO_KEY") == "env"
    assert_raise ArgumentError, fn -> ReqLLM.put_key("REQ_LLM_DEMO_KEY", "no") end
  end

  test "a single message and a custom schema validator retain their identities" do
    message = ReqLLM.Context.user("hi")
    assert ReqLLM.context(message) == ReqLLM.context([message])
    schema = [name: [type: :string, required: true]]
    validator = &is_map/1

    assert ReqLLM.json_schema(schema, validate: validator) ==
             Map.put(ReqLLM.json_schema(schema), :validate, validator)

    assert ReqLLM.json_schema(schema)["required"] == ["name"]
  end

  test "cosine similarity handles magnitude, sign, zero vectors and incompatible dimensions" do
    for {a, b, score} <- [
          {[1, 2], [3, 6], 1.0},
          {[2], [-3], -1.0},
          {[1, 0], [0, 3], 0.0},
          {[2], [0], 0.0},
          {[], [], 0.0}
        ] do
      assert_in_delta ReqLLM.cosine_similarity(a, b), score, 1.0e-12
    end

    assert_raise ArgumentError, ~r/same length/, fn -> ReqLLM.cosine_similarity([1], []) end
  end

  @tag :tmp_dir
  test "file OCR reports missing input before model resolution", %{tmp_dir: dir} do
    path = Path.join(dir, "missing.pdf")
    assert {:error, message} = ReqLLM.ocr_file("absent_provider:ocr", path)
    assert message =~ path

    assert_raise RuntimeError, ~r/Cannot read/, fn ->
      ReqLLM.ocr_file!("absent_provider:ocr", path)
    end
  end

  test "video lifecycle functions return the same resolution failure for unknown providers" do
    model = "absent_provider:video"

    for call <- [
          &ReqLLM.query_video/2,
          &ReqLLM.wait_video/2,
          &ReqLLM.upload_video_file/2,
          &ReqLLM.retrieve_video_file/2
        ] do
      assert {:error, :unknown_provider} = call.(model, "id")
    end
  end

  test "bang operations reject missing model identifiers without invoking transport" do
    spec = %{provider: :openai}

    for call <- [
          &ReqLLM.generate_text!/2,
          &ReqLLM.speak!/2,
          &ReqLLM.speak_detailed!/2,
          fn m, _ -> ReqLLM.transcribe!(m, {:binary, "data", "audio/wav"}) end,
          fn m, _ -> ReqLLM.transcribe_detailed!(m, {:binary, "data", "audio/wav"}) end
        ] do
      assert_raise ReqLLM.Error.Validation.Error, ~r/require :id or :model/, fn ->
        call.(spec, "demo")
      end
    end

    assert_raise ReqLLM.Error.Validation.Error, ~r/require :id or :model/, fn ->
      ReqLLM.generate_object!(spec, "demo", name: [type: :string])
    end
  end
end
