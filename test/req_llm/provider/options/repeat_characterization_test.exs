defmodule ReqLLM.Provider.Options.RepeatCharacterizationTest do
  @moduledoc """
  Characterization of namespace and flat provider-option normalization when it runs
  more than once over the same options.

  These tests record today's behavior, not desired behavior. Where a test asserts that
  a repeat changes the result or repeats a warning, the assertion documents a known gap;
  a change that removes the gap should update the assertion in the same commit.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 2]
  import ExUnit.CaptureLog

  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.Options.Namespace
  alias ReqLLM.RequestPlan

  @moduletag contract: :public_api

  @explicit_mixed [
    provider_options: [
      custom_option: "flat",
      options_repeat: [custom_option: "namespaced", another_option: 2]
    ],
    max_tokens: 5
  ]

  @mixed_warning "Mixed legacy flat provider_options with the :options_repeat namespace; both forms were merged. Prefer provider_options: [options_repeat: [...]] without flat provider keys."

  defmodule RepeatProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :options_repeat
    def default_base_url, do: "https://options-repeat.test"
    def supported_provider_options, do: [:custom_option, :another_option, :payload, :dimensions]

    def provider_schema do
      NimbleOptions.new!(
        custom_option: [type: :string],
        another_option: [type: :integer],
        payload: [type: :map],
        dimensions: [type: :pos_integer]
      )
    end

    def prepare_request(operation, model, context, opts) do
      {owner, opts} = Keyword.pop(opts, :owner)

      result =
        ReqLLM.Provider.Options.process(
          __MODULE__,
          operation,
          model,
          Keyword.put(opts, :context, context)
        )

      send(owner, {:processed, result})
      {:error, :stop_after_options}
    end

    def attach(request, _model, _opts), do: request
    def encode_body(request), do: request
    def decode_response(response), do: response
  end

  setup_all do
    assert {:ok, :options_repeat} = ReqLLM.Providers.register(RepeatProvider)
    on_exit(fn -> ReqLLM.Providers.unregister(:options_repeat) end)
    :ok
  end

  setup do
    previous = Application.fetch_env(:req_llm, :options_repeat)
    Application.delete_env(:req_llm, :options_repeat)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :options_repeat, value)
        :error -> Application.delete_env(:req_llm, :options_repeat)
      end
    end)

    %{model: %LLMDB.Model{provider: :options_repeat, id: "m"}}
  end

  defp normalize(model, operation \\ :chat, opts) do
    Namespace.normalize(RepeatProvider, operation, model, opts)
  end

  defp normalize_twice(model, operation \\ :chat, opts) do
    assert {:ok, first, first_warnings} = normalize(model, operation, opts)
    assert {:ok, second, second_warnings} = normalize(model, operation, first)
    {first, first_warnings, second, second_warnings}
  end

  defp stderr_warning_count(output),
    do: output |> String.split("warning: ") |> length() |> Kernel.-(1)

  defp warning_count(log), do: log |> String.split("[warning]") |> length() |> Kernel.-(1)

  defp put_app_defaults(provider_options) do
    Application.put_env(:req_llm, :options_repeat, provider_options: provider_options)
  end

  describe "Namespace.normalize/4 over its own output" do
    test "options without provider_options are returned unchanged", %{model: model} do
      opts = [temperature: 0.1, max_tokens: 5]

      assert {^opts, [], ^opts, []} = normalize_twice(model, opts)
    end

    test "a namespaced container becomes a flat keyword and stays that way", %{model: model} do
      {first, first_warnings, second, second_warnings} =
        normalize_twice(model, provider_options: [options_repeat: [custom_option: "a"]])

      assert first == [provider_options: [custom_option: "a"]]
      assert first_warnings == []
      assert second == first
      assert second_warnings == []
    end

    test "a string-keyed namespaced map becomes the same flat keyword", %{model: model} do
      {first, _, second, _} =
        normalize_twice(model,
          provider_options: %{"options_repeat" => %{"custom_option" => "a"}}
        )

      assert first == [provider_options: [custom_option: "a"]]
      assert second == first
    end

    test "a flat string-keyed map is left as a map by namespace normalization", %{model: model} do
      opts = [provider_options: %{"custom_option" => "a"}]

      assert {^opts, [], ^opts, []} = normalize_twice(model, opts)
    end

    test "mixed flat and namespaced values warn on the first pass only", %{model: model} do
      {first, first_warnings, second, second_warnings} =
        normalize_twice(model,
          provider_options: [
            custom_option: "flat",
            options_repeat: [custom_option: "namespaced", another_option: 2]
          ]
        )

      assert first == [provider_options: [custom_option: "namespaced", another_option: 2]]

      assert first_warnings == [
               "Mixed legacy flat provider_options with the :options_repeat namespace; namespaced values took precedence for :custom_option. Prefer provider_options: [options_repeat: [...]] without flat provider keys."
             ]

      assert second == first
      assert second_warnings == []
    end

    test "mixed values without a collision are merged with flat keys first", %{model: model} do
      {first, first_warnings, second, second_warnings} =
        normalize_twice(model,
          provider_options: [custom_option: "flat", options_repeat: [another_option: 2]]
        )

      assert first == [provider_options: [custom_option: "flat", another_option: 2]]
      assert first_warnings == [@mixed_warning]
      assert second == first
      assert second_warnings == []
    end

    test "an explicit canonical option beats a namespaced one and warns once", %{model: model} do
      {first, first_warnings, second, second_warnings} =
        normalize_twice(model, :embedding,
          dimensions: 128,
          provider_options: [options_repeat: [dimensions: 256]]
        )

      assert first == [provider_options: [], dimensions: 128]

      assert first_warnings == [
               "Ignored namespaced :options_repeat values for :dimensions because explicit top-level canonical options take precedence."
             ]

      assert second == first
      assert second_warnings == []
    end

    test "the first pass moves provider_options to the front and the second keeps that order", %{
      model: model
    } do
      {first, _, second, _} =
        normalize_twice(model,
          temperature: 0.1,
          provider_options: [options_repeat: [custom_option: "a"]],
          max_tokens: 5
        )

      assert first == [
               provider_options: [custom_option: "a"],
               temperature: 0.1,
               max_tokens: 5
             ]

      assert second == first
    end

    test "flat keyword containers keep their position when there is no namespace", %{model: model} do
      opts = [temperature: 0.1, provider_options: [custom_option: "a"], max_tokens: 5]

      assert {^opts, [], ^opts, []} = normalize_twice(model, opts)
    end

    test "the unsupported-option policy decides whether the first pass warns, fails, or stays quiet",
         %{model: model} do
      mixed = [
        provider_options: [
          custom_option: "flat",
          options_repeat: [another_option: 2]
        ]
      ]

      assert {:ok, _opts, [_warning]} = normalize(model, mixed)
      assert {:ok, _opts, [_warning]} = normalize(model, [on_unsupported: :warn] ++ mixed)
      assert {:ok, _opts, []} = normalize(model, [on_unsupported: :ignore] ++ mixed)

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :unsupported_options} = error} =
               normalize(model, [on_unsupported: :error] ++ mixed)

      assert Exception.message(error) =~ "both forms were merged"
    end

    test "options that pass once also pass as flat output under the strict policy", %{
      model: model
    } do
      assert {:ok, first, [_warning]} =
               normalize(model,
                 provider_options: [custom_option: "flat", options_repeat: [another_option: 2]]
               )

      assert {:ok, strict, []} = normalize(model, [on_unsupported: :error] ++ first)
      assert Keyword.delete(strict, :on_unsupported) == first
    end
  end

  describe "application and model defaults" do
    test "application defaults fill an empty request and repeat identically", %{model: model} do
      put_app_defaults(custom_option: "app", another_option: 1)

      {first, first_warnings, second, second_warnings} = normalize_twice(model, [])

      assert first == [provider_options: [custom_option: "app", another_option: 1]]
      assert first_warnings == []
      assert second == first
      assert second_warnings == []
    end

    test "explicit values replace defaults per key and are listed after the remaining defaults",
         %{model: model} do
      put_app_defaults(custom_option: "app", another_option: 1)

      {first, _, second, _} =
        normalize_twice(model, provider_options: [custom_option: "explicit"])

      assert first == [provider_options: [another_option: 1, custom_option: "explicit"]]
      assert second == first
    end

    test "namespaced explicit values replace defaults the same way", %{model: model} do
      put_app_defaults(custom_option: "app", another_option: 1)

      {first, _, second, _} =
        normalize_twice(model,
          provider_options: [options_repeat: [custom_option: "explicit"]]
        )

      assert first == [provider_options: [another_option: 1, custom_option: "explicit"]]
      assert second == first
    end

    test "model defaults beat application defaults and explicit values beat both", %{model: model} do
      put_app_defaults(custom_option: "app", another_option: 1)
      model = %{model | extra: %{provider_options: [custom_option: "model", payload: %{a: 1}]}}

      {first, _, second, _} = normalize_twice(model, [])

      assert first == [
               provider_options: [another_option: 1, custom_option: "model", payload: %{a: 1}]
             ]

      assert second == first

      {explicit, _, explicit_again, _} =
        normalize_twice(model, provider_options: [custom_option: "explicit", payload: %{b: 2}])

      assert explicit == [
               provider_options: [another_option: 1, custom_option: "explicit", payload: %{b: 2}]
             ]

      assert explicit_again == explicit
    end

    test "string-keyed default maps and string-keyed explicit maps merge into one keyword", %{
      model: model
    } do
      Application.put_env(:req_llm, :options_repeat,
        provider_options: %{"custom_option" => "app"}
      )

      {first, _, second, _} =
        normalize_twice(model, provider_options: %{"another_option" => 3})

      assert first == [provider_options: [custom_option: "app", another_option: 3]]
      assert second == first
    end

    test "an explicit empty container still receives defaults", %{model: model} do
      put_app_defaults(custom_option: "app")

      assert {:ok, [provider_options: [custom_option: "app"]], []} =
               normalize(model, provider_options: [])
    end

    test "defaults with a mixed shape warn on every pass, not only the first", %{model: model} do
      put_app_defaults([{:custom_option, "app"}, {:options_repeat, [another_option: 1]}])

      {first, first_warnings, second, second_warnings} = normalize_twice(model, [])

      assert first == [provider_options: [custom_option: "app", another_option: 1]]
      assert first_warnings == [@mixed_warning]
      assert second == first
      assert second_warnings == [@mixed_warning]
    end

    test "application and model defaults each contribute their own copy of the warning", %{
      model: model
    } do
      put_app_defaults([{:custom_option, "app"}, {:options_repeat, [another_option: 1]}])

      model = %{
        model
        | extra: %{
            provider_options: [{:custom_option, "model"}, {:options_repeat, [another_option: 9]}]
          }
      }

      {first, first_warnings, _second, second_warnings} = normalize_twice(model, [])

      assert first == [provider_options: [custom_option: "model", another_option: 9]]
      assert first_warnings == [@mixed_warning, @mixed_warning]
      assert second_warnings == [@mixed_warning, @mixed_warning]
    end

    test "the unsupported-option policy applies to default layers", %{model: model} do
      put_app_defaults([{:custom_option, "app"}, {:options_repeat, [another_option: 1]}])

      assert {:ok, _opts, []} = normalize(model, on_unsupported: :ignore)

      assert {:error, %ReqLLM.Error.Validation.Error{tag: :unsupported_options}} =
               normalize(model, on_unsupported: :error)
    end

    test "invalid default containers and unknown default keys are rejected", %{model: model} do
      Application.put_env(:req_llm, :options_repeat, provider_options: "bad")

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = container_error} = normalize(model, [])
      assert Exception.message(container_error) =~ "keyword lists or maps"

      put_app_defaults(options_repeat: [unknown_key: 1])

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = key_error} = normalize(model, [])
      assert Exception.message(key_error) =~ "unknown provider option"
    end
  end

  describe "normalize_flat_provider_options/2 over its own output" do
    test "string-keyed maps become atom-keyed keywords once" do
      opts = [provider_options: %{"custom_option" => "a", another_option: 2}]

      assert {:ok, first} = Options.normalize_flat_provider_options(RepeatProvider, opts)
      assert {:ok, second} = Options.normalize_flat_provider_options(RepeatProvider, first)

      assert first == [provider_options: [another_option: 2, custom_option: "a"]]
      assert second == first
    end

    test "keyword containers and options without provider_options are returned as given" do
      for opts <- [
            [temperature: 1],
            [provider_options: [custom_option: "a"]],
            [provider_options: [{"custom_option", "a"}]]
          ] do
        assert Options.normalize_flat_provider_options(RepeatProvider, opts) == {:ok, opts}
      end
    end

    test "colliding, unknown, and non-atom-or-string keys are rejected" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = collision} =
               Options.normalize_flat_provider_options(RepeatProvider,
                 provider_options: %{"custom_option" => "a", custom_option: "b"}
               )

      assert Exception.message(collision) =~ "duplicate atom/string option names"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = unknown} =
               Options.normalize_flat_provider_options(RepeatProvider,
                 provider_options: %{"unknown" => 1}
               )

      assert Exception.message(unknown) =~ "unknown string provider option name"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = bad_key} =
               Options.normalize_flat_provider_options(RepeatProvider,
                 provider_options: %{1 => 1}
               )

      assert Exception.message(bad_key) =~ "expected an atom or string"
    end
  end

  describe "Options.process/4 over its own output" do
    setup do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      %{openai_model: model}
    end

    test "the output cannot be processed again because telemetry_original_opts is unknown", %{
      openai_model: model
    } do
      assert {:ok, processed} =
               Options.process(ReqLLM.Providers.OpenAI, :chat, model, max_tokens: 5)

      assert {:error,
              %ReqLLM.Error.Unknown.Unknown{error: %NimbleOptions.ValidationError{} = error}} =
               Options.process(ReqLLM.Providers.OpenAI, :chat, model, processed)

      assert Exception.message(error) =~ "unknown options [:telemetry_original_opts]"
    end

    test "without telemetry_original_opts the same options come back in another order", %{
      openai_model: model
    } do
      provider = ReqLLM.Providers.OpenAI
      assert {:ok, first} = Options.process(provider, :chat, model, max_tokens: 5)

      assert {:ok, second} =
               Options.process(
                 provider,
                 :chat,
                 model,
                 Keyword.delete(first, :telemetry_original_opts)
               )

      assert {:ok, third} =
               Options.process(
                 provider,
                 :chat,
                 model,
                 Keyword.delete(second, :telemetry_original_opts)
               )

      assert Enum.at(without_telemetry(first), 3) == {:on_unsupported, :warn}

      expected_second =
        first
        |> without_telemetry()
        |> List.delete({:on_unsupported, :warn})
        |> List.insert_at(-2, {:on_unsupported, :warn})

      assert List.last(expected_second) == {:auth_mode, :api_key}
      assert without_telemetry(second) == expected_second
      assert without_telemetry(third) == without_telemetry(second)
    end

    test "telemetry_original_opts records defaults from the previous pass as caller options", %{
      openai_model: model
    } do
      provider = ReqLLM.Providers.OpenAI
      assert {:ok, first} = Options.process(provider, :chat, model, max_tokens: 5)

      assert {:ok, second} =
               Options.process(
                 provider,
                 :chat,
                 model,
                 Keyword.delete(first, :telemetry_original_opts)
               )

      assert {:ok, third} =
               Options.process(
                 provider,
                 :chat,
                 model,
                 Keyword.delete(second, :telemetry_original_opts)
               )

      assert first[:telemetry_original_opts] == [max_tokens: 5]
      assert second[:telemetry_original_opts][:max_tokens] == 5
      assert second[:telemetry_original_opts][:max_retries] == 3
      assert is_list(second[:telemetry_original_opts][:provider_options])
      assert second[:telemetry_original_opts] != first[:telemetry_original_opts]
      assert third[:telemetry_original_opts] == second[:telemetry_original_opts]
    end

    test "stream? is rewritten to stream on the first pass", %{openai_model: model} do
      assert {:ok, processed} =
               Options.process(ReqLLM.Providers.OpenAI, :chat, model,
                 max_tokens: 5,
                 stream?: true
               )

      assert processed[:stream] == true
      refute Keyword.has_key?(processed, :stream?)
    end

    test "req_http_options and custom headers pass through every pass untouched", %{
      openai_model: model
    } do
      provider = ReqLLM.Providers.OpenAI
      headers = [{"x-custom", "1"}, {"a-first", "2"}]

      for http_options <- [[retry: false, headers: headers], %{headers: headers}] do
        assert {:ok, first} =
                 Options.process(provider, :chat, model,
                   max_tokens: 5,
                   req_http_options: http_options
                 )

        assert {:ok, second} =
                 Options.process(
                   provider,
                   :chat,
                   model,
                   Keyword.delete(first, :telemetry_original_opts)
                 )

        assert first[:req_http_options] === http_options
        assert second[:req_http_options] === http_options
      end
    end

    test "request planning keeps header order but sorts the surrounding Req option keys" do
      headers = [{"x-custom", "1"}, {"a-first", "2"}]

      assert {:ok, first} =
               RequestPlan.build("openai:gpt-4o-mini", :chat,
                 req_http_options: [retry: false, headers: headers]
               )

      assert {:ok, second} = RequestPlan.build(first.model, :chat, first.options)

      assert first.options[:req_http_options] == [headers: headers, retry: false]
      assert second.options == first.options
    end

    test "pre-normalizing namespaced options does not change what process returns", %{
      model: model
    } do
      opts = [
        provider_options: [
          custom_option: "flat",
          options_repeat: [custom_option: "namespaced", another_option: 2]
        ],
        max_tokens: 5
      ]

      {alone, _log} = with_log(fn -> Options.process(RepeatProvider, :chat, model, opts) end)

      {chained, _log} =
        with_log(fn ->
          with {:ok, normalized} <-
                 Options.normalize_namespaced_provider_options(RepeatProvider, :chat, model, opts) do
            Options.process(RepeatProvider, :chat, model, normalized)
          end
        end)

      assert alone == chained
      assert {:ok, processed} = alone
      assert processed[:provider_options] == [custom_option: "namespaced", another_option: 2]

      assert processed[:telemetry_original_opts][:provider_options] ==
               processed[:provider_options]
    end
  end

  describe "warnings logged by each path" do
    test "normalize_namespaced_provider_options logs once and not again for its output", %{
      model: model
    } do
      {first, first_log} =
        with_log(fn ->
          Options.normalize_namespaced_provider_options(
            RepeatProvider,
            :chat,
            model,
            @explicit_mixed
          )
        end)

      assert {:ok, normalized} = first
      assert warning_count(first_log) == 1

      {second, second_log} =
        with_log(fn ->
          Options.normalize_namespaced_provider_options(RepeatProvider, :chat, model, normalized)
        end)

      assert second == {:ok, normalized}
      assert warning_count(second_log) == 0
    end

    test "process logs once for explicit mixed options", %{model: model} do
      {result, log} =
        with_log(fn -> Options.process(RepeatProvider, :chat, model, @explicit_mixed) end)

      assert {:ok, _processed} = result
      assert warning_count(log) == 1
    end

    test "namespace normalization followed by process logs the explicit warning once", %{
      model: model
    } do
      {_result, log} =
        with_log(fn ->
          with {:ok, normalized} <-
                 Options.normalize_namespaced_provider_options(
                   RepeatProvider,
                   :chat,
                   model,
                   @explicit_mixed
                 ) do
            Options.process(RepeatProvider, :chat, model, normalized)
          end
        end)

      assert warning_count(log) == 1
    end

    test "namespace normalization followed by process logs mixed defaults twice", %{model: model} do
      put_app_defaults([{:custom_option, "app"}, {:options_repeat, [another_option: 1]}])

      {_alone, alone_log} =
        with_log(fn -> Options.process(RepeatProvider, :chat, model, max_tokens: 5) end)

      {_chained, chained_log} =
        with_log(fn ->
          with {:ok, normalized} <-
                 Options.normalize_namespaced_provider_options(RepeatProvider, :chat, model,
                   max_tokens: 5
                 ) do
            Options.process(RepeatProvider, :chat, model, normalized)
          end
        end)

      assert warning_count(alone_log) == 1
      assert warning_count(chained_log) == 2
      assert chained_log =~ "Mixed legacy flat provider_options"
    end

    test "a request plan reports warnings without logging or printing them" do
      {{result, io}, log} =
        with_log(fn ->
          with_io(:stderr, fn ->
            RequestPlan.build("openai:gpt-4o-mini", :chat,
              provider_options: [
                reasoning_summary: "auto",
                openai: [reasoning_summary: "detailed"]
              ]
            )
          end)
        end)

      assert {:ok, %RequestPlan{warnings: [_warning]}} = result
      assert io == ""
      assert log == ""
    end

    test "tuple defaults print one stderr warning per call, including when the output is merged again" do
      tuple = {:openai, "gpt-4o-mini", [temperature: 0.9, unsupported_default: true]}

      {first, first_io} =
        with_io(:stderr, fn ->
          ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat, max_tokens: 4)
        end)

      {second, second_io} =
        with_io(:stderr, fn -> ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat, first) end)

      assert first == [temperature: 0.9, max_tokens: 4]
      assert second == first
      assert first_io =~ ":unsupported_default is not accepted by this operation"
      assert second_io =~ ":unsupported_default is not accepted by this operation"
      assert stderr_warning_count(first_io) == 1
      assert stderr_warning_count(second_io) == 1
    end

    test "tuple defaults lose to caller options, which keep their own order" do
      tuple = {:openai, "gpt-4o-mini", [temperature: 0.9, top_p: 0.5]}

      assert ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat,
               max_tokens: 4,
               temperature: 0.1
             ) == [top_p: 0.5, max_tokens: 4, temperature: 0.1]

      assert ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat,
               temperature: 0.1,
               max_tokens: 4
             ) == [top_p: 0.5, temperature: 0.1, max_tokens: 4]
    end

    test "tuple defaults print nothing under the ignore policy" do
      tuple = {:openai, "gpt-4o-mini", [unsupported_default: true]}

      {_opts, quiet} =
        with_io(:stderr, fn ->
          ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat, on_unsupported: :ignore)
        end)

      assert quiet == ""
    end
  end

  describe "the generation entry point" do
    setup %{model: model} do
      %{model: Map.take(model, [:provider, :id]), opts: [owner: self(), max_tokens: 5]}
    end

    defp generate(model, opts) do
      with_log(fn -> ReqLLM.generate_text(model, "Hello", opts) end)
    end

    test "explicit mixed options log one warning across normalization and provider processing",
         %{model: model} do
      {result, log} = generate(model, [owner: self()] ++ @explicit_mixed)

      assert {:error, _reason} = result
      assert_received {:processed, {:ok, processed}}
      assert warning_count(log) == 1
      assert processed[:provider_options] == [custom_option: "namespaced", another_option: 2]
    end

    test "mixed application defaults log the same warning twice", %{model: model, opts: opts} do
      put_app_defaults([{:custom_option, "app"}, {:options_repeat, [another_option: 1]}])

      {result, log} = generate(model, opts)

      assert {:error, _reason} = result
      assert_received {:processed, {:ok, processed}}
      assert warning_count(log) == 2
      assert processed[:provider_options] == [custom_option: "app", another_option: 1]
    end

    test "the ignore policy silences both passes", %{model: model, opts: opts} do
      put_app_defaults([{:custom_option, "app"}, {:options_repeat, [another_option: 1]}])

      {_result, log} = generate(model, opts ++ [on_unsupported: :ignore])

      assert_received {:processed, {:ok, _processed}}
      assert warning_count(log) == 0
    end

    test "the provider sees flat options even when the caller used the namespace", %{
      model: model,
      opts: opts
    } do
      {_result, log} =
        generate(model, opts ++ [provider_options: [options_repeat: [custom_option: "a"]]])

      assert_received {:processed, {:ok, processed}}
      assert processed[:provider_options] == [custom_option: "a"]
      assert warning_count(log) == 0
    end
  end

  defp without_telemetry(opts), do: Keyword.delete(opts, :telemetry_original_opts)
end
