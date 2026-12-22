%{
  groups: [
    model_resolution: [
      {ReqLLM, :model, 1},
      {ReqLLM, :model!, 1},
      {ReqLLM.ModelInput, :merge_tuple_defaults, 3},
      {ReqLLM.ModelInput, :merge_tuple_defaults_with_warnings, 3},
      {ReqLLM.Router, :implementation?, 1},
      {LLMDB.Spec, :resolve, :_},
      {LLMDB, :model, :_},
      {LLMDB.Enrich, :enrich_model, :_},
      {LLMDB.Model, :new, :_}
    ],
    provider_selection: [
      {ReqLLM.Provider.Adapter, :resolve, :_},
      {ReqLLM.ProviderDispatch, :get, :_},
      {ReqLLM.Providers, :get, :_},
      {ReqLLM, :provider, 1}
    ],
    option_translation: [
      {ReqLLM.Provider.Options, :normalize_namespaced_provider_options, 4},
      {ReqLLM.Provider.Options, :normalize_flat_provider_options, 2},
      {ReqLLM.Provider.Options, :normalize_flat_provider_options!, 2},
      {ReqLLM.Provider.Options.Namespace, :normalize, 4},
      {ReqLLM.Provider.Options.Namespace, :normalize!, 4},
      {ReqLLM.Provider.Options, :process, 4},
      {ReqLLM.Provider.Options, :process!, 4},
      {ReqLLM.Provider.Options, :process_stream!, 5}
    ],
    route_selection: [
      {ReqLLM.RequestPlan, :build, 3},
      {ReqLLM.RequestPlan, :from_resolved, 5},
      {ReqLLM.RequestPlan, :from_stream, 4},
      {ReqLLM.RequestPlan, :from_resolved_stream, 5},
      {ReqLLM.RequestPlan, :openai_surface, 1},
      {ReqLLM.Provider.Adapter, :stream_transport, 3},
      {ReqLLM.Provider.Adapter, :stream_protocol_parser, 3},
      {ReqLLM.Providers.OpenAI, :stream_transport, 2},
      {ReqLLM.Providers.OpenAI.AdapterHelpers, :responses_model?, 1}
    ],
    deadline: [
      {ReqLLM.TimeoutBudget, :deadline, 1},
      {ReqLLM.TimeoutBudget, :total_timeout, 1},
      {ReqLLM.TimeoutBudget, :request, 2}
    ],
    preparation: [
      {ReqLLM.Runtime, :prepare, 2},
      {ReqLLM.Runtime, :prepare_stream, 2},
      {ReqLLM.Provider.Adapter, :prepare_request, 5},
      {ReqLLM.Provider.Adapter, :attach_stream, 5}
    ]
  ],
  provider_callbacks: [
    option_translation: [pre_validate_options: 3, translate_options: 3],
    preparation: [prepare_request: 4, attach_stream: 4]
  ],
  successors: [
    %{
      group: :preparation,
      mfa: {ReqLLM.Providers.Anthropic, :attach_planned_stream, 4},
      replaces: [{ReqLLM.Providers.Anthropic, :attach_stream, 4}],
      pr: "#1373"
    },
    %{
      group: :preparation,
      mfa: {ReqLLM.Providers.Anthropic, :prepare_planned_request, 2},
      replaces: [{ReqLLM.Providers.Anthropic, :prepare_request, 4}],
      pr: "#1398"
    },
    %{
      group: :route_selection,
      mfa: {ReqLLM.RequestPlan, :build_resolved, 3},
      replaces: [{ReqLLM.RequestPlan, :build, 3}],
      pr: "#1396"
    },
    %{
      group: :preparation,
      mfa: {ReqLLM.Provider.Adapter, :prepare_planned, 2},
      replaces: [{ReqLLM.Provider.Adapter, :prepare_request, 5}],
      pr: "#1396"
    },
    %{
      group: :preparation,
      mfa: {ReqLLM.Providers.OpenAI, :prepare_planned_request, 2},
      replaces: [{ReqLLM.Providers.OpenAI, :prepare_request, 4}],
      pr: "#1396"
    },
    %{
      group: :preparation,
      mfa: {ReqLLM.Provider.Adapter, :attach_planned_stream, 4},
      replaces: [{ReqLLM.Provider.Adapter, :attach_stream, 5}],
      pr: "#1400"
    },
    %{
      group: :preparation,
      mfa: {ReqLLM.Providers.OpenAI, :attach_planned_stream, 4},
      replaces: [{ReqLLM.Providers.OpenAI, :attach_stream, 4}],
      pr: "#1400"
    },
    %{
      group: :model_resolution,
      mfa: {ReqLLM.ModelResolution, :resolve, 1},
      replaces: [{ReqLLM, :model, 1}],
      pr: "#1394"
    },
    %{
      group: :option_translation,
      mfa: {ReqLLM.Provider.Options.Precedence, :normalize_flat, 3},
      replaces: [{ReqLLM.Provider.Options, :normalize_flat_provider_options, 2}],
      pr: "#1397"
    },
    %{
      group: :option_translation,
      mfa: {ReqLLM.Provider.Options.Precedence, :normalize_flat!, 3},
      replaces: [{ReqLLM.Provider.Options, :normalize_flat_provider_options!, 2}],
      pr: "#1397"
    }
  ],
  retired: [
    %{
      group: :option_translation,
      mfa: {ReqLLM.Provider.Options, :normalize_flat_provider_options!, 2},
      pr: "#1397",
      successors: [{ReqLLM.Provider.Options.Precedence, :normalize_flat!, 3}]
    }
  ],
  boundaries: %{
    plan_built: [
      {ReqLLM.RequestPlan, :from_resolved, 5},
      {ReqLLM.RequestPlan, :from_stream, 4}
    ],
    provider_prepare: [
      {ReqLLM.Provider.Adapter, :prepare_request, 5},
      {ReqLLM.Provider.Adapter, :prepare_planned, 2}
    ],
    stream_start: [{ReqLLM.Streaming, :start_planned_stream, 2}],
    provider_attach: [
      {ReqLLM.Provider.Adapter, :attach_stream, 5},
      {ReqLLM.Provider.Adapter, :attach_planned_stream, 4}
    ],
    prepared: %{
      buffered: [{ReqLLM.Runtime, :prepare, 2}],
      streamed: [
        {ReqLLM.Provider.Adapter, :attach_stream, 5},
        {ReqLLM.Provider.Adapter, :attach_planned_stream, 4}
      ]
    }
  }
}
