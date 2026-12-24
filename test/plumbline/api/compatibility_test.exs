defmodule Plumbline.Api.CompatibilityTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Compatibility.Evidence do
    @function annotate_declarations: 1
    @function load!: 0
    @function load!: 1
    @function load: 0
    @function load: 1
    @function migrate: 1
    @function model_surface_statuses: 2
    @function record: 4
    @function support_status: 3
    @spec annotate_declarations(map(), (binary() -> {:error, term()} | {:ok, LLMDB.Model.t()})) ::
            map()
    @spec canonical_json(map()) :: binary()
    @spec classify_failure(binary() | nil) :: binary() | nil
    @spec default_path() :: Path.t()
    @spec failure_layers() :: [binary()]
    @spec fixture_surface(Path.t(), binary(), atom(), [binary()]) :: binary() | nil
    @spec freshness_days() :: pos_integer()
    @spec load!(Path.t(), keyword()) :: map()
    @spec load(Path.t(), keyword()) :: {:error, term()} | {:ok, map()}
    @spec migrate(map(), keyword()) :: map()
    @spec model_surface_statuses(map(), binary(), keyword()) :: [map()]
    @spec record(map(), [map()], DateTime.t(), binary(), keyword()) :: map()
    @spec resolve_surfaces(map(), (binary(), atom(), [binary()] -> binary() | nil)) :: map()
    @spec schema_version() :: pos_integer()
    @spec support_status(map(), binary(), atom(), keyword()) :: map()
    @spec write!(Path.t(), map()) :: :ok
    @type tier() :: :best_effort | :experimental | :first_class | :unsupported
  end

  public_api ReqLLM.Compatibility.ProviderDrift do
    @function load_config!: 0
    @function load_config!: 1
    @function plan: 1
    @function report: 2
    @function run: 2
    @spec default_config_path() :: Path.t()
    @spec evidence([map()], DateTime.t()) :: map()
    @spec failures?([map()]) :: boolean()
    @spec load_config!(Path.t(), keyword()) :: map()
    @spec markdown(map()) :: binary()
    @spec plan(map(), keyword()) :: [map()]
    @spec report(map(), [map()], keyword()) :: map()
    @spec run(map(), (map(), map() -> map()), keyword()) :: [map()]
    @spec validate_config!(map(), map()) :: map()
    @spec write_report!(Path.t(), Path.t(), map()) :: :ok
  end

  public_api ReqLLM.Compatibility.ScenarioCatalog do
    @function fixture!: 1
    @function test_file: 2
    @spec baseline_scenarios(atom()) :: [binary()]
    @spec capabilities() :: [capability()]
    @spec fetch_scenario!(atom() | binary()) :: scenario()
    @spec fetch_scenario(atom() | binary()) :: :error | {:ok, scenario()}
    @spec fixture!(atom() | binary(), non_neg_integer()) :: binary()
    @spec fixtures(atom() | binary()) :: [binary()]
    @spec historical_model?(String.t()) :: boolean()
    @spec model_compat_scenarios_for_capability(binary(), atom()) :: :error | {:ok, [binary()]}
    @spec operation_defaults(atom(), binary() | nil) :: [binary()]
    @spec operation_routes() :: [map()]
    @spec operation_test_file(atom(), atom()) :: binary()
    @spec operations() :: [operation()]
    @spec routes() :: [route()]
    @spec scenario_test_file(atom(), atom() | binary() | nil) :: binary() | nil
    @spec scenarios() :: [scenario()]
    @spec scenarios_for_capability(binary()) :: :error | {:ok, [binary()]}
    @spec test_file(atom(), atom(), atom() | binary() | nil) :: binary()
    @type capability() :: %{id: binary(), operation: atom()}
    @type operation() :: %{id: atom(), test_file: :provider_directory | binary()}
    @type route() :: %{provider: atom(), scenario: binary(), test_file: binary()}
    @type scenario() :: %{
            id: binary(),
            capability: binary(),
            operation: atom(),
            input_modalities: [atom()],
            output_modalities: [atom()],
            requirements: [atom()],
            transports: [atom()],
            fixtures: [binary()],
            proof: atom(),
            applicability: atom(),
            providers: :all | [atom()]
          }
  end

  public_api ReqLLM.Compatibility.SupportReference do
    @function render: 1
    @function rows: 1
    @spec render(map(), keyword()) :: binary()
    @spec rows(map(), keyword()) :: [map()]
  end
end
