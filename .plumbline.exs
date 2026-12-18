Code.require_file("checks/provider_replay.exs", __DIR__)

[
  plugins: [ReqLLM.Checks.ProviderReplay],
  usage_rules: true,
  api: [
    enabled: true,
    required: ["ReqLLM", "ReqLLM.Provider", "ReqLLM.Router.Request", "ReqLLM.StreamChunk"]
  ],
  obligations: [
    enabled: true,
    required: ["req_llm.routing.I1", "req_llm.stream.I1"]
  ]
]
