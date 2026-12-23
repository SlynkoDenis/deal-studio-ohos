# Codewriter architecture

The codewriter separates application operations, writing strategies and inference.
The application workflow owns planning, Jev selection, state, tools, assembly,
validation, repair attempts and cancellation.

```text
Application workflow
    → CodeRequest<R>
    → CodeRequestRouter configured with CodeWritingStages
    → task-specific writing stage
    → InferenceServer
    ← generated suffix
    ← R
    → workflow acceptance / repair
```

## Application integration

The production entry points in `vera/workflows/` implement `Workflow<I, O>`:

- `initialProgramWorkflow.run(request, host)` builds a screen and can fall back to
  writing it as one section, but never falls back to direct generation.
- `programRepairWorkflow.run(input, host)` checks an assembled program or starts
  with diagnostics from a check the caller already ran. Use `result.accepted`, not
  the presence of source, to tell whether the result passed validation.
- `programRewriteWorkflow.run(input, host)` looks up phone functions, writes a
  replacement, and checks or repairs it. The caller still decides when to rewrite
  and whether to accept screen removals.

Benchmark replay still uses the two phases in `InitialProgramBuild.ets` through
`PreparedOperation.ets`. These phases are not part of the `Workflow` interface.

`AgentHost.handleCodeRequest` and `BlockCalls.handleCodeRequest` are the injected
writing boundary. The router pairs each request with its response, and each
writing stage owns its model messages, controls, and response mapping (for
example, `stages/section/initial/Default.ets`).

Chat and direct Generate enter the same model/tool loop through
[`AppModelCalls.runGeneration`](../entry/src/main/ets/vera/harness/AppModelCalls.ets).
`ChatRunContext.models` shares a settings snapshot between the reply and any
builds it starts; `GenerateOperation.models` shares one across the initial
build, repairs, and retries. The snapshot also supplies the cloud Jev proxy
configuration and Generate's model and pricing labels. The same `AppModelCalls`
instance records completed planning, extraction, and typed-writer calls.
Candidate and selector metrics stay separate. Cancellation is passed to each
call, not used to look up settings or these measurements.

The loop gives each reply or candidate a private tool transcript. It copies
the inference options before letting the caller set that round's controls.
`GenerationToolBox` owns declarations, argument parsing, and named dispatch.
Chat executes calls in sequence; direct Generate executes them concurrently
and appends results in request order. Each caller still owns budgets,
streaming presentation, and what to carry forward as assistant text or
reasoning. Compilation, repair retries and acceptance stay with the caller.
`TrainedGenerationInference` adapts prompts and options before local execution.
Existing stores still provide saved history; in-flight work is not restored.
Prepared replay exercises typed workflows only.

`agent/AppGenerationResources.ets` loads the bundled VERA-L skill and local
signature index for both pages. `GenerationResources` renders the full base
language or a reduced UI catalogue. The Node harness and host and device
benchmarks use the same renderer with their own resource loading. Chat adds its
widget instructions separately. Discovery readiness stays with `ensureCapabilities`.

`CloudChatCompletions` owns app requests to cloud chat-completions endpoints.
Its streamed `complete` implements `InferenceServer` and serves Chat and the
writers. The cloud paths for Ask, Live, and the Jev proxy use `completeBuffered`.
Both cloud modes and the local runtime return `InferenceSuffix`. The buffered
cloud decoder also supplies reported usage and token logprobs when available.
Ask and Live await the local result directly, with deadlines that include queue
wait time. Buffered cloud calls retry temporary HTTP 429s up to twice, honoring
`Retry-After` when it fits the call's deadline. The deadline covers all attempts
and waits, including Jev's one retry without logprobs. Jev still decides when to
drop logprobs and accounts for each HTTP attempt. Streamed calls do not retry.

The router validates semantic request controls; application factories attach provider provenance and
preserve the caller's execution-error policy. Capability, input and cancellation
errors remain explicit. The application chooses its configured writer once per
operation and retains it through repairs.

## Router implementations and inference

- **Default:** existing prompt, parser and editing policies.
- **Trained model:** upstream VERA-trained prompt preparation, signature context,
  call hints, fixed non-thinking template and explicit LoRA adapter intent.
  Plain program editing and eligible repair collapse state only inside the
  stage and restore canonical source before returning.

The application's on-device model setting selects the trained composition with
the queued llama.cpp chat executor. The cloud uses the default composition.

HTTP and llama chat inference implementations consume logical
messages and return suffixes, tool calls and execution measurements. A provider
does not choose workflow operations, execute tools or rewrite the stage's
logical messages. Unsupported controls reject explicitly.

See [codewriter implementation guide](../entry/src/main/ets/vera/codewriter/README.md)
for the routing, stage and inference contracts and extension points.

## Benchmarks and host tools

[Codewriter benchmarks](../tools/codewriter-benchmarks/README.md) freeze planner
and Jev preparation decisions. A replay reconstructs the production workflow,
which creates current requests and runs the chosen composition. The host and
OHOS adapters use the same ETS runner. Actual code requests and inference are
journaled as data snapshots with diagnostic operation names, not persisted in build checkpoints as expected inputs or reconstructed at the relay.

The existing host workflow harness supports changing only the inference server:

```sh
node tools/vera-harness/agent-run.js --coder local \
  --coder-base http://127.0.0.1:PORT/v1 --coder-model MODEL_ALIAS
```

For the upstream trained-model strategy, the host harness also supports
`--local` with its trained stages; use the benchmark writer profiles
for explicit release, adapter and context configuration. Planning and other
dependencies may still invoke cloud services; local writer execution does not
imply a fully offline workflow.

See [host harness](../tools/vera-harness/README.md) for offline checks.
Historical parity traces are evidence only for their tested revisions and do
not establish current model quality, build compatibility or physical device behavior.
