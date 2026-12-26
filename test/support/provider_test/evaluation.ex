defmodule ReqLLM.ProviderTest.Evaluation do
  @moduledoc "Shared Decisions API coverage for providers that accept named questions."

  import ExUnit.Assertions
  alias ReqLLM.{Context, Message.ContentPart}
  alias ReqLLM.Test.CompatibilityScenario

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)

    quote bind_quoted: [provider: provider] do
      use ExUnit.Case, async: false

      alias ReqLLM.ProviderTest.Evaluation
      alias ReqLLM.Test.{CompatibilityScenario, ModelMatrix}

      @moduletag :coverage
      @moduletag provider: provider, category: :evaluate
      @provider provider

      image = ReqLLM.Compatibility.ScenarioCatalog.fetch_scenario!(:evaluate_image)

      for spec <- ModelMatrix.models_for_provider(provider, operation: :evaluate) do
        @spec_name spec

        describe spec do
          if spec in Application.compile_env!(:req_llm, :sample_evaluate_models),
            do: @describetag(:architecture)

          @describetag model: spec |> String.split(":", parts: 2) |> List.last()

          @tag CompatibilityScenario.tag!(:evaluate_basic)
          test "recognizes a late delivery" do
            Evaluation.delivery(@provider, @spec_name, :evaluate_basic, "The delivery is late.")
          end

          @tag CompatibilityScenario.tag!(:evaluate_negative)
          test "recognizes an early delivery" do
            Evaluation.delivery(
              @provider,
              @spec_name,
              :evaluate_negative,
              "The delivery arrived early."
            )
          end

          @tag CompatibilityScenario.tag!(:evaluate_mixed)
          test "answers choice, score and boolean questions about a structured state" do
            Evaluation.mixed(@provider, @spec_name)
          end

          if provider in image.providers do
            @tag CompatibilityScenario.tag!(:evaluate_image)
            test "uses an image from a message to answer a choice question" do
              Evaluation.image(@provider, @spec_name)
            end
          end
        end
      end
    end
  end

  def delivery(provider, spec, scenario, state) do
    questions = %{late: %{type: :boolean, instructions: "Is the delivery late?"}}
    answers = evaluate(provider, spec, scenario, state, questions)
    assert %{"late" => %{"type" => "boolean", "probability" => p}} = answers
    assert is_number(p) and p >= 0 and p <= 1
    if scenario == :evaluate_basic, do: assert(p > 0.5), else: assert(p < 0.5)
  end

  def mixed(provider, spec) do
    state = %{
      ticket: "I was charged twice. Please refund the duplicate charge immediately.",
      priority: "high"
    }

    questions = %{
      department: %{
        type: :choice,
        instructions: "Which team should handle this ticket?",
        criteria: %{billing: "Payments and refunds", support: "Technical issues"}
      },
      priority: %{
        type: :score,
        instructions: "Rate the stated priority.",
        criteria: ["low", "medium", "high"]
      },
      refund: %{type: :boolean, instructions: "Does the customer request a refund?"}
    }

    answers = evaluate(provider, spec, :evaluate_mixed, state, questions)
    assert %{"type" => "choice", "choice" => "billing"} = answers["department"]
    assert %{"type" => "score", "score" => score} = answers["priority"]
    assert is_number(score) and score > 1 and score <= 2
    assert %{"type" => "boolean", "probability" => p} = answers["refund"]
    assert is_number(p) and p > 0.5 and p <= 1
  end

  def image(provider, spec) do
    image = File.read!(Path.expand("../images/#{image_name(provider)}", __DIR__))

    state =
      Context.new([
        Context.user([
          ContentPart.text("Inspect this image."),
          ContentPart.image(image, "image/png")
        ])
      ])

    questions = %{
      color: %{
        type: :choice,
        instructions: "What is the dominant color of the image?",
        criteria: %{blue: "Blue", red: "Red", green: "Green"}
      }
    }

    answers = evaluate(provider, spec, :evaluate_image, state, questions)
    assert %{"type" => "choice", "choice" => "red"} = answers["color"]
  end

  # TypeSafe rejects images with a side under 280 pixels.
  defp image_name(:typesafe), do: "red_320.png"
  defp image_name(_provider), do: "red.png"

  def evaluate(provider, spec, scenario, state, questions) do
    opts = [fixture: CompatibilityScenario.fixture!(scenario), max_retries: 0]

    opts =
      if provider == :openrouter, do: Keyword.put(opts, :answer_validation, :strict), else: opts

    assert {:ok, result} = ReqLLM.evaluate(spec, state, questions, opts)
    assert %{operation: :evaluate, provider: ^provider, raw_response: raw} = result.provider_meta
    assert is_integer(result.usage.input_tokens) and result.usage.input_tokens > 0
    assert_raw(provider, spec, result, raw)
    assert MapSet.new(Map.keys(result.object)) == MapSet.new(Map.keys(questions), &to_string/1)
    result.object
  end

  # Google returns the answers and token counts without a model field.
  defp assert_raw(:google, spec, result, raw) do
    assert result.model == ReqLLM.model!(spec).id
    assert result.usage.input_tokens == raw["usage"]["total_input_tokens"]
    assert result.usage.output_tokens == raw["usage"]["total_output_tokens"]
    assert result.usage.output_tokens == 0

    for {name, answer} <- raw["answers"] do
      case answer do
        %{"type" => "noul", "noul" => p} ->
          assert %{"type" => "boolean", "probability" => ^p} = result.object[name]

        _ ->
          assert result.object[name] == answer
      end
    end
  end

  defp assert_raw(provider, spec, result, raw) do
    assert is_binary(result.model) and result.model == raw["model"]
    output_key = if provider == :trustedrouter, do: "outputTokens", else: "output_tokens"
    assert result.usage.output_tokens == raw["usage"][output_key]
    assert {:ok, decoded} = ReqLLM.Response.decode_response(raw, spec)
    assert decoded.object == result.object
  end
end
