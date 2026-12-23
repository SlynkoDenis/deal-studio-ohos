# Codewriter contracts and extension points

## Layout

```text
codewriter/
  routing/
    CodeRequestRouter.ets     # stage request/response types and dispatch
    implementations/          # routers composed from concrete writing stages
  stages/
    section/{initial,edit,rewrite}/
    function/{bodies,repair}/
    widget/{initial,repair}/
    program/{edit,rewrite,repair,surface}/
  inference/
    InferenceServer.ets
    implementations/
  CodeRequestHandlers.ets     # application boundary policy
```

## Typed operations

The public router contract owns the stage requests and responses, the generic
`Stage` interface, and `CodeWritingStages`, which configures eleven writing
operations: section initial/edit/rewrite, function bodies/repair, widget
initial/repair, and program edit/rewrite/repair/surface. Shared prompt
helpers live under their operation family; callers construct stage requests from
`routing/CodeRequestRouter.ets`. Each operation directory identifies its typed
contract; filenames identify concrete implementations (Default.ets, Trained.ets, Compact.ets).
Family-shared resources remain at the family level. No contract files or
implementation-specific subdirectories are needed.

```ts
class SectionEditRequest extends SectionRequest<SectionEditResponse> { /* inputs */ }
class SectionEditResponse extends CodeResponse { /* outputs */ }
type SectionEditStage = Stage<SectionEditRequest, SectionEditResponse>
```

The generic `CodeRequestHandler` preserves the request/response association.
Concrete response identity is nominal at type level and class-based at runtime.
The base response carries text, finish reason and separate metadata. Operation
outputs such as function bodies and program repair format belong on the
corresponding specialized responses.

A stage receives its semantic request and an abstract inference executor.
Its implementation shows the logical messages, options, each inference call,
decoding and output composition directly. Shared helpers provide literal prompt
rules, language context and low-level formatting or parsing. Each stage
assembles its own complete messages; no shared role renderer or stage policy
decides their contents. Helpers never call another stage or execute inference.
There is no intermediate prompt DTO or generic operation-response projection: each
implementation passes its actual inference prompt to the executor and maps its
own operation result. Planning, application state, tools and authoritative
workflow acceptance remain outside. Multi-call implementations allocate their
own per-call allowances and compose their measurements; cancellation must be
passed through to each call.

## Router implementations and dispatch

The concrete `CodeRequestRouter` binds the supplied inference server and typed operation
slots by concrete request class. A null slot means unsupported. It snapshots
slot methods, returns operation results unchanged and adds no fallback or retries.

```ts
let stages = promptCodeWritingStages()
stages.sectionEdit = new MySectionEditStage()
let router = new CodeRequestRouter(inference, stages, cancellation)
let result: FunctionBodiesResponse = await router.handleCodeRequest(
  new FunctionBodiesRequest(1000))
```

Router implementations in `routing/implementations/` compose concrete operation slots:

- `DefaultCodeRequestRouter.ets`: default prompt stages.
- `TrainedModelRouter.ets`: trained prompt/response strategy, independent
  of whether inference executes on host or phone.
- `InstalledTrainedModelRouter.ets`: configures the trained strategy from
  the installed release.
- `CompactSectionRouter.ets`: illustration-only benchmark writer with compact prompts for ordinary section operations. It deliberately trades prompt completeness for inference speed; production defaults are unchanged.

Benchmark profile selection lives in `vera/benchmarks/BenchmarkWriters.ets`, outside the router implementation directory.

The concrete composed router checks semantic request controls. Application handlers in `CodeRequestHandlers.ets` attach
provider provenance. The application error policy converts inference execution
failures into correctly typed unavailable responses. It does not suppress
unsupported capabilities, invalid inputs or cancellation. Source extraction is
an explicit stage option; production cloud and its benchmark default
composition both enable it for source-producing operations.

## Inference

`InferenceServer.complete(prompt, options, cancellation)` consumes ordered
complete logical messages plus optional unfinished assistant prefill, returning
only newly generated output. Options include output allowance, thinking,
sampling, grammar, tools, tool choice and model adapter. Observation labels are
diagnostic. Executors apply model framing and transport serialization; they
must honor supported controls or reject explicitly.

- `HttpInferenceServer`: delegates HTTP execution to its endpoint adapter.
- `LlamaChatInferenceServer`: upstream queued trained llama.cpp chat execution,
  using prepared messages and an explicit adapter. The fixed trained release
  uses thinking off; unsupported prefill/grammar reject.

Trained stages explicitly construct their messages, cut language context,
add signatures and call hints for the selected model release, and select
an available adapter before the inference call. No shared stage policy
object or other stage renderer is involved. Typed operations select refine/repair
intent explicitly; direct conversational generation retains upstream textual
intent classification. Trained plain-program edit/repair transforms
model-relative edits back into canonical program source before returning it.
The executor never performs that workflow transformation.

## Benchmarks

Requests are constructed and consumed in process. Benchmark and harness journals record data-only snapshots for diagnostics; no code requests are decoded or routed by the relay.

Build checkpoints in [codewriter benchmarks](../../../../../../tools/codewriter-benchmarks/README.md)
freeze planning decisions, not rendered prompts or expected CodeRequests. The
workflow reconstructs current requests and the selected composition executes
them. Host and device share the runner in `vera/benchmarks/`.

## Offline checks

```sh
# Set VERA_TYPESCRIPT_PATH to the available TypeScript module if needed.
node tools/vera-harness/codewriter-contract-check.js
node tools/vera-harness/codewriter-response-check.js
node tools/vera-harness/codewriter-response-type-check.js
node tools/vera-harness/codewriter-pipeline-check.js
node tools/vera-harness/program-pipeline-check.js
node tools/vera-harness/program-workflow-check.js
node tools/vera-harness/local-model-check.js
node tools/vera-harness/local-passthrough-check.js
node tools/vera-harness/observed-codewriter-check.js
node tools/codewriter-benchmarks/check.js
node tools/codewriter-benchmarks/check-device.js
node tools/codewriter-benchmarks/check-compact-section.js
```

These are host checks using real workflow sources and mocked inference/platform
execution. They are not an OHOS SDK build, device launch or measured model-quality
baseline.
