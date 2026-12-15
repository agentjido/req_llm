[
  package_rules: true,
  inventory: [enabled: true, components: ["ReqLLM"], usage_rules: true, load: true, bench: true],
  api: [enabled: true, required: ["ReqLLM"]],
  examples: true,
  usage_rules: true,
  components: [enabled: true, required: ["ReqLLM"]],
  obligations: true,
  performance: true
]
