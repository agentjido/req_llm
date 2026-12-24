# Ensure ReqLLM and its regular OTP dependencies are started
Application.ensure_all_started(:req_llm)

# Reload LLMDB with custom test models merged with snapshot
custom_providers = Application.get_env(:llm_db, :custom, %{})
LLMDB.load(custom: custom_providers)

# Install fake API keys for tests when not in LIVE mode
ReqLLM.TestSupport.FakeKeys.install!()

# Logger level is configured via config/config.exs based on REQ_LLM_DEBUG

# Plumbline requires Elixir 1.20. On older versions the API contracts compile to nothing.
unless Code.ensure_loaded?(Plumbline.APICase) do
  defmodule Plumbline.APICase do
    @moduledoc false
    defmacro __using__(_opts), do: quote(do: import(Plumbline.APICase))
    defmacro public_api(_module, _block), do: nil
    defmacro internal(_module), do: nil
  end
end

# Run all offline tests by default. Integration tests require live services.
ExUnit.start(capture_log: true, exclude: [:integration])
