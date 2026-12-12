defmodule ReqLLM.ProviderTest.MatrixCase do
  @moduledoc "Synchronous replay tests for one provider and operation selected by ModelMatrix."

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)
    operation = Keyword.fetch!(opts, :operation)

    quote bind_quoted: [provider: provider, operation: operation] do
      use ExUnit.Case, async: false

      import ReqLLM.Test.Helpers

      @moduletag :coverage
      @moduletag category: operation
      @moduletag provider: provider

      @provider provider
      @models ReqLLM.Test.ModelMatrix.models_for_provider(provider, operation: operation)
    end
  end
end
