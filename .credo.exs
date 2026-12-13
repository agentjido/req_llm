%{
  configs: [
    %{
      name: "default",
      files: %{included: ["lib/", "maintainer/lib/", "test/"]},
      checks: %{
        extra: [
          {Credo.Check.Refactor.CyclomaticComplexity, max_complexity: 19},
          {Credo.Check.Refactor.Nesting, max_nesting: 5},
          {Credo.Check.Warning.StructFieldAmount, max_fields: 43}
        ],
        disabled: [
          {Credo.Check.Design.AliasUsage, []},
          {Credo.Check.Refactor.LongQuoteBlocks, []}
        ]
      }
    }
  ]
}
