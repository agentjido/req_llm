#!/usr/bin/env bash
# Compile an isolated consumer from the exact contents of a local Hex archive.
set -euo pipefail
root="$(git rev-parse --show-toplevel)"
cd "$root"
export HEX_OFFLINE=1 LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
unset LLMDB_CHECKOUT
app="$(mktemp -d)"
app="$(cd "$app" && pwd -P)"
trap 'rm -rf "$app"' EXIT
mkdir "$app/pkg" "$app/lib"
MIX_ENV=test mix hex.build --output "$app/req_llm.tar" > "$app/build.log" || {
  cat "$app/build.log" >&2
  exit 1
}
tar -xOf "$app/req_llm.tar" contents.tar.gz | tar -xz -C "$app/pkg"
cp mix.lock "$app/"
cat > "$app/mix.exs" <<'ELIXIR'
defmodule Consumer.MixProject do
  use Mix.Project
  def project, do: [app: :consumer, version: "0.1.0", deps: [{:req_llm, path: "pkg"}]]
end
ELIXIR
cat > "$app/lib/source.ex" <<'ELIXIR'
defmodule Consumer.Source do
  defstruct [:host]
end

defimpl ReqLLM.Telemetry.RequestSource, for: Consumer.Source do
  def server(source), do: %{address: source.host}
end

defmodule Consumer.Provider do
  use ReqLLM.Provider, id: :consumer, default_base_url: "http://127.0.0.1:1"

  @impl true
  def build_body(operation, model, input, opts) do
    Map.put(super(operation, model, input, opts), "client", "consumer")
  end

  @impl true
  def attach_stream(model, context, opts, pool) do
    with {:ok, request} <- super(model, context, opts, pool) do
      {:ok, %{request | path: "/consumer", headers: [{"x-owner", "app"} | request.headers]}}
    end
  end
end
ELIXIR

# The locked dependency sources are already available in the checkout.
cp -R deps "$app/"
cd "$app"
export MIX_ENV=prod
mix compile --warnings-as-errors
env -i PATH="$PATH" HOME="$HOME" LIVE=false MIX_ENV=prod ERL_FLAGS="${ERL_FLAGS:-+S 4:4}" \
  elixir -pa '_build/prod/lib/*/ebin' -pa '_build/prod/lib/consumer/consolidated' \
  "$root/scripts/compat/consumer.exs"

if [[ $# == 2 ]]; then
  elixir "$root/scripts/compat/api.exs" "$1" "$(pwd -P)" "$2"
fi
