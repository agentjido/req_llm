# Contributing to ReqLLM

Thank you for your interest in ReqLLM. Provider APIs change continuously, and
real applications find combinations and edge cases that provider documentation
does not show. ReqLLM improves when builders bring those cases back to the
project as reports, tests, and patches.

Do not wait for a perfect patch. Small fixes, partial fixes, and agent-assisted
pull requests are welcome. Keep the change focused, explain the observed API
behavior, and be available to answer review questions. Maintainers can help
with structure, style, and cleanup.

For provider behavior changes, the most valuable evidence is a focused test and
a fixture recorded from the real API. The test turns one user's edge case into
coverage that all users can replay without provider credentials.

## Table of Contents

- [Contributing to ReqLLM](#contributing-to-reqllm)
  - [Table of Contents](#table-of-contents)
  - [Core Principles](#core-principles)
  - [Types of Contributions](#types-of-contributions)
    - [Provider Edge Cases](#provider-edge-cases)
    - [ReqLLM and LLMDB](#reqllm-and-llmdb)
    - [Core Library Contributions](#core-library-contributions)
    - [Request Planning](#request-planning)
    - [New Provider Contributions](#new-provider-contributions)
    - [Provider Feature Extensions](#provider-feature-extensions)
  - [Development Setup](#development-setup)
  - [Testing Requirements](#testing-requirements)
    - [Running Tests](#running-tests)
    - [Fixture Generation](#fixture-generation)
  - [Pull Request Process](#pull-request-process)
  - [Code Quality Standards](#code-quality-standards)
    - [Formatting](#formatting)
    - [Compilation](#compilation)
    - [Static Analysis](#static-analysis)
    - [Linting](#linting)
    - [Combined Check](#combined-check)
    - [Code Style Conventions](#code-style-conventions)
  - [Questions?](#questions)
  - [License](#license)

## Core Principles

ReqLLM uses these principles:

1. **Fast, Tested Fixes**: A focused patch is better than a workaround that
   stays in one application. Add a regression test that shows the failure and
   the fix.
2. **Real API Evidence**: When a change depends on provider behavior, record the
   smallest live API fixture that proves it. If you cannot access the model or
   feature, state that clearly and include a sanitized reproduction.
3. **Replayable Reliability**: Committed fixtures let the test suite reproduce
   real provider responses without credentials or repeated API cost.
4. **Focused Quality**: Run the tests for the changed behavior and run
   `mix quality`. Run broad model checks when the change has broad effects.

Never include API keys, private prompts, or other sensitive data in a fixture.

## Types of Contributions

### Provider Edge Cases

Provider APIs can change after a fixture is recorded. If you find an edge case,
open an issue or a pull request and include:

- The provider, model, and operation
- A minimal request or reproduction
- The expected and observed behavior
- A sanitized response or error when it helps explain the problem

A pull request that changes provider behavior must include a focused regression
test. Record a live fixture when provider access permits. See the
[Fixture Testing Guide](guides/fixture-testing.md) for focused record and replay
commands.

### ReqLLM and LLMDB

ReqLLM and [LLMDB](https://github.com/agentjido/llmdb) are separate projects,
but they work closely together. Consider both projects when you prepare a
provider or model pull request:

- **ReqLLM** owns request and response handling, authentication, streaming,
  provider-specific behavior, and fixture-backed API tests.
- **LLMDB** owns provider and model metadata, aliases, pricing, limits,
  capabilities, and execution contracts.

Some fixes need linked pull requests in both repositories. For example, a new
execution contract can need an LLMDB change and a ReqLLM live API test. Link the
pull requests so that reviewers can validate the complete change. See the
[LLMDB contribution guide](https://github.com/agentjido/llmdb/blob/main/CONTRIBUTING.md)
for its source and snapshot workflow.

### Core Library Contributions

Core library contributions modify the foundational components of ReqLLM including:

- Core modules (`ReqLLM`, `LLMDB.Model`, `ReqLLM.Provider`, etc.)
- Data structures (`Context`, `Message`, `StreamChunk`, `Response`, etc.)
- Shared utilities and helpers
- Provider behavior and DSL
- Testing infrastructure

**Requirements:**

✅ **All existing tests must pass**
```bash
mix test
```

✅ **The representative architecture tests must pass**
```bash
mix test --only architecture
```

✅ **All quality checks must pass**
```bash
mix quality
# Runs: format check, compile with warnings as errors, dialyzer, credo --strict
```

On Elixir 1.20, also run `mix plumbline`. See the
[1.x contracts and offline replay checks](test/contracts/README.md#plumbline-on-1x)
for the required checks and the next quality targets.

✅ **New functionality requires comprehensive tests**
- Unit tests for new modules/functions
- Integration tests with fixtures where appropriate
- Coverage tests if new API behavior is introduced

✅ **Documentation must be updated**
- Add `@moduledoc` and `@doc` annotations
- Update relevant guides in `guides/`
- Add examples to README if introducing user-facing features

**Pull Request Checklist:**
- [ ] All existing tests pass (`mix test`)
- [ ] Architecture sample passes (`mix test --only architecture`)
- [ ] Quality checks pass (`mix quality`)
- [ ] New tests added for new functionality
- [ ] Documentation updated

### Request Planning

Use these steps to add an operation or change a planning rule in 1.x.

1. Add the execution atom to [OperationDefinition](lib/req_llm/operation_definition.ex).
   Select its model category, tuple schema, provider schema and dispatch rule.
   Add new schema families to [Schemas](lib/req_llm/operation_definition/schemas.ex).
   Keep catalog eligibility in [ModelOperation](lib/req_llm/model_operation.ex).
   For example, the text category includes chat, objects and compaction.
2. Keep input conversion in [ModelResolution](lib/req_llm/model_resolution.ex).
   A Router needs the current prompt and options. Resolve it once per call.
   A model struct from outside ReqLLM can still lack a provider ID or family.
   Keep tuple defaults in `ModelInput` and option order in
   [Precedence](lib/req_llm/provider/options/precedence.ex).
3. Use [RequestPlan](lib/req_llm/request_plan.ex) to carry the selected model,
   operation, provider, options, surface and transport. Use `resolve/2` for a
   static input when model and provider selection can run together. Use
   `buffered/4` for a Req call that needs namespace normalization, or
   `from_resolved/5` for options already prepared by the operation.
   Use `from_stream/4` to select a stream transport. Use
   `from_resolved_stream/5` when the caller already selected it.
4. Keep validation, deadlines and result handling at the operation boundary.
   Send the plan to [Runtime](lib/req_llm/runtime.ex). If the operation must
   modify or reuse a request, separate preparation from execution. Preserve the
   callback order and the options that reach the provider. A stream can use
   prepared context and options without selecting its transport again.
5. Keep authentication, payloads, headers, URL changes and response decoding
   in the provider. Only the exact module and operation pairs in the
   [adapter](lib/req_llm/provider/adapter.ex) receive an internal plan.
   Other providers keep their [1.x callbacks](COMPATIBILITY.md#provider-extensions).
   Check both the public callback and the runtime path when changing a built-in provider.

The public `ReqLLM.plan/3` diagnostic covers OpenAI and Anthropic chat and
object requests. It reports a route template, option names and warnings.
Keep it independent of credentials, fixtures and transport. A diagnostic
cannot predict a gateway route, custom base URL, callback change or later
WebSocket fallback. Keep redaction and warning policy in
[Diagnostic](lib/req_llm/request_plan/diagnostic.ex).

Update [the operation matrix](test/req_llm/operation_matrix_test.exs) and
the relevant [contract tests](test/contracts/README.md). Check
[route parity](test/req_llm/plan_execution_parity_test.exs) and
[side effects](test/req_llm/plan_side_effects_test.exs) for diagnostic changes.
Run `.agents/verify --seed 0` in offline replay mode. When moving a counted
function, record its replacement in the [planning benchmark](bench/planning/README.md).

### New Provider Contributions

Adding a new LLM provider requires implementing the `ReqLLM.Provider` behavior and testing each distinct API path.

**Requirements:**

✅ **Provider implementation complete**
- Implement all required callbacks in `lib/req_llm/providers/your_provider.ex`
- Use `ReqLLM.Provider.DSL` for provider registration
- Follow existing provider patterns (see [Adding a Provider Guide](guides/adding_a_provider.md))

✅ **Model metadata configured**
- Model metadata provided by the `llm_db` dependency (no manual sync needed)
- All models have proper metadata (capabilities, cost, context length, etc.)

✅ **Record and replay a representative model for each distinct path**

Choose the smallest set of models that covers the provider's operations,
transports and known edge cases. Record with permission and review the
result. The first command below makes a paid call. The second replays it.

```bash
mix mc "your_provider:specific-model" --scenario basic --record
mix mc "your_provider:specific-model" --scenario basic
```

✅ **Provider-specific tests added**
- Add tests in `test/req_llm/providers/your_provider_test.exs`
- Use mocked responses (no live API calls in provider tests)
- Cover edge cases, error handling, and provider-specific features

✅ **Quality checks pass**
```bash
mix quality
```

**Pull Request Checklist:**
- [ ] Provider module implemented with all callbacks
- [ ] Model metadata synced and present
- [ ] Each distinct API path has a representative fixture
- [ ] The selected models and scenarios pass offline
- [ ] Provider-specific tests added with mocks
- [ ] Quality checks pass (`mix quality`)
- [ ] Documentation added (provider-specific guide if needed)
- [ ] README updated with provider in supported list

Include the exact replay commands and explain what each model adds to coverage.

### Provider Feature Extensions

Adding new features to existing providers (e.g., file uploads, PDF support, image inputs, text-to-speech, vision capabilities).

**Requirements:**

✅ **Feature implementation complete**
- Modify provider module to support new feature
- Update encoding/decoding logic as needed
- Add parameter validation and options

✅ **Fixtures generated for new feature**
```bash
# With permission, record the affected scenario
mix mc "your_provider:specific-model" --scenario your_scenario --record
```

✅ **Tests cover new feature**
- Add coverage tests in `test/coverage/` for high-level API
- Add provider tests in `test/req_llm/providers/` with mocked responses
- Ensure fixtures demonstrate the new capability

✅ **Model compatibility maintained**
```bash
# Replay the same scenario
mix mc "your_provider:specific-model" --scenario your_scenario
```

✅ **Quality checks pass**
```bash
mix quality
```

**Pull Request Checklist:**
- [ ] Feature implemented in provider module
- [ ] Fixtures generated for new feature
- [ ] Tests added covering new functionality
- [ ] All model compatibility tests pass for affected provider
- [ ] Quality checks pass (`mix quality`)
- [ ] Documentation updated (API reference, provider guide)
- [ ] Example usage added to README or guides

## Development Setup

```bash
# Clone the repository
git clone https://github.com/agentjido/req_llm.git
cd req_llm

# Install dependencies
mix deps.get

# Set up API keys (copy and configure)
cp .env.example .env
# Edit .env with your API keys

# Install git hooks (recommended)
mix git_hooks.install

# Verify setup
mix test
mix quality
```

### Git Hooks

We use the [`git_hooks`](https://hex.pm/packages/git_hooks) package to manage git hooks in an Elixir-idiomatic way:

```bash
mix git_hooks.install
```

This installs a pre-push hook that runs `mix format --check-formatted` before each push.

This is important because Elixir 1.18 and 1.19 format some code differently (particularly guard clauses), and CI tests against multiple Elixir versions. The hook ensures your code is formatted correctly before pushing, preventing CI failures.

## Testing Requirements

ReqLLM uses the following canonical v1.x test layout:

- `test/req_llm/`: normal unit and mocked tests, mirroring `lib/req_llm/`; provider tests live in `test/req_llm/providers/`.
- `test/integration/`: opt-in integration tests, excluded by default; run with `mix test test/integration/ --include integration`.
- `test/coverage/`: provider tests that replay recorded data by default. Run them with `mix test test/coverage/`.
- `test/contracts/`: extension contract tests.
- `test/release/`: release construction tests.
- `test/support/`: shared test code and fixtures.

Run `mix test` to include existing top-level tests and Mix task tests in `test/mix/`.

`mix test` includes offline provider tests. Integration tests require an
explicit selection. See `test/test_helper.exs` for the default exclusions.

### Running Tests

```bash
mix test
mix test --only architecture
mix test --only "provider:anthropic"
mix mc "google:gemini-pro-latest" --scenario basic
```

### Fixture Generation

Use the [fixture testing guide](guides/fixture-testing.md) to record one
scenario in a separate directory. Check for sensitive data before you add a
file under `test/support/fixtures/<provider>/<model_slug>/`. Replay it without
credentials. Keep an existing example if it tests a different edge case.
Use a new recording only when it adds coverage or replaces stale data.

## Pull Request Process

1. **Fork and Branch**
   ```bash
   git checkout -b feature/your-feature-name
   ```

2. **Develop with Tests**
   - Add a test that reproduces the reported edge case
   - Include the exact provider, model, and scenario when relevant
   - Ensure the test passes with the recorded fixture
   - Run quality checks frequently

3. **Generate/Update Fixtures**
   - Record affected provider behavior with permission.
   - Check the staged input and output. Replay the selected cases offline.

4. **Verify Everything Passes**
   ```bash
   mix test                    # All tests
   mix test --only architecture # Representative sample
   mix quality                 # Code quality
   ```

5. **Update Documentation**
   - Add/update module docs
   - Update guides if needed
   - Do **NOT** edit `CHANGELOG.md` (see below)

6. **Submit Pull Request**
   - Use descriptive title
   - Reference related issues
   - Describe the observed and expected API behavior
   - Include checklist from relevant contribution type above
   - Include output from the focused test or model compatibility command

7. **Review Process**
   - Maintainers replay the sample and the affected scenarios
   - Maintainer will review code quality and tests
   - Address feedback and update PR

## Changelog

**Do NOT edit `CHANGELOG.md`** — it is auto-generated by `git_ops` during releases.

Your changes will appear in the changelog automatically based on your commit messages:
- `feat:` commits create "Added" entries
- `fix:` commits create "Fixed" entries  
- `docs:`, `chore:`, `ci:` commits are excluded

To ensure your change is documented correctly, use [Conventional Commits](https://www.conventionalcommits.org/) format with clear, descriptive messages.

### Release after v1.33.0

PR #1493 restored the 1.x behavior before the changes in #1457, #1458 and
#1460 shipped. For this release, `.agents/release-impact` and
`mix git_ops.release --dry-run` omit those three commits from the version
calculation and release notes. Any new breaking change blocks preparation.
Mix uses the standard GitOps task again after the version changes.

Run `.agents/test/release_impact_test.sh` with full history, tags and the
cached development dependencies for the historical lockfiles. It tests
release preparation in a temporary clone with no remote.

## Code Quality Standards

All contributions must meet these standards:

### Formatting
```bash
mix format
mix format --check-formatted  # In CI
```

### Compilation
```bash
mix compile --warnings-as-errors
```

### Static Analysis
```bash
mix dialyzer
```

### Linting
```bash
mix credo --strict
```

### Combined Check
```bash
mix quality  # Runs all of the above
```

GitHub CI uses the same `mix quality` alias for linting, so the local command and the PR quality gate stay aligned.

### Code Style Conventions

- **No inline comments in function bodies**: Code should be self-documenting through clear naming and structure
- **Use `@moduledoc` and `@doc`**: All public modules and functions must have documentation
- **Zoi for data structures**: Use Zoi schemas with `@schema` definitions for validation
- **Splode for errors**: Return `{:ok, result}` or `{:error, %ReqLLM.Error{}}` tuples
- **NimbleOptions for validation**: Validate public API options with schemas
- **Pattern matching over conditionals**: Prefer pattern matching when possible
- **Explicit module calls**: Minimize imports, prefer `Module.function()` style

See the project root AGENTS.md file for complete style guide and architecture details.

## Questions?

- **Documentation**: Check the guides/ directory for detailed implementation guides
- **Issues**: Open an issue for questions or bug reports
- **Discussions**: Use GitHub Discussions for general questions
- **Examples**: Look at existing providers for implementation patterns

## License

By contributing to ReqLLM, you agree that your contributions will be licensed under the Apache License 2.0.

---

Thank you for helping make ReqLLM better! Your contributions make this library more reliable, feature-rich, and valuable for the Elixir community.
