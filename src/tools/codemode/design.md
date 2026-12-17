# Codemode design record

The comments in this folder cite work-item IDs (`ISSUE-n`, `T-n`, `Fn`, `Cn`,
and "plan v2") from the task list the port was built against. That list lived
outside the repository, so a reader could not follow the citations. This record
gives each ID the behavior it decided; the code comment at each use site still
carries the local detail.

The IDs are historical. New work should cite the behavior or a test in this
repository, not add another ID.

## Engine and lifetime

| ID | What it decided |
|---|---|
| ISSUE-8 | The sandbox has no cancel source of its own; its interrupt handler polls the worker's cancel atomic, so Escape and every other cancel route reach one flag. |
| ISSUE-9 | A nested call's record opens before admission, so a surface reading the records during a permission wait sees the call it is blocked on. |
| ISSUE-10 | The `@options` budget header is parsed from the first non-empty line; a header anywhere else fails the call before the script runs. |
| ISSUE-20 | The bridge closes the record of a nested call whose cleanup the caller's defer cannot reach. |
| ISSUE-23a | A timeout headline names the elapsed wall, the effective budget, its source, and the `@options` fix. |
| ISSUE-23b | A failure body keeps the last nested output excerpt under the headline, before the partial output sections. |
| ISSUE-28 | A nested shell run receives min(its requested timeout, the script's remaining wall clock), sampled at the nested call's start; a request below the remaining budget keeps its requested timeout, and a stalled command cannot outlive the script deadline. |
| ISSUE-29 | The bridge owns a result's memory across the dispatch boundary. |
| ISSUE-33 | A deadline opens a short grace window so work already queued can settle; a promise no job can settle is a stall, not a spent budget (`host.EvalError.Stalled`). |
| T-33c | The raised timeout range keeps the previous cap legal. |
| C1 | The declared output-token ceiling matches the 1 MiB capture cap. |
| C4 | The model-facing description stays within its byte budget and names only the contract the script actually sees. |

## Nested calls and feedback

| ID | What it decided |
|---|---|
| ISSUE-24 | A rejected nested `tools.call` names the field the tool wanted and the fields the script sent. |
| ISSUE-25 | Common script mistakes get a model-visible correction line, not a bare engine error. |
| ISSUE-31 / T-31b | A residual JSON escape in a script gets a directed hint that says to write quotes directly. |
| ISSUE-32 | A bare string argument coerces onto the tool's single required field. |
| ISSUE-34 | The description states the recurring misuses up front in compact form, and error hints name the exact correction after a failure. |
| ISSUE-36 | The description and the `script` parameter keep one wording for the named call form and the object argument. |
| ISSUE-39 | Nested tool calls return real Promises: each call runs through a per-call task that publishes its own result or error detail, so `Promise.all` genuinely overlaps concurrent-safe calls. Awaiting `tools.call`/`tools.<name>` resolves shell results to `{exit_code, output, truncated}` and other tools to text; failures reject with Error and read-the-field-without-await mistakes get a directed hint. |
| ISSUE-43 | `searchTools`, `describeTool`, `describeNamespace`, `api`, `text`, `image`, `console`, `store`, and `load` are globals; the `tools.` prefix gets a hint naming the global form. |
| F2 | A normal return can carry a failed status or an observed cancellation; the record keeps the real outcome, not `ok`. |
| Discovery | `api(...)` prints compact TypeScript signatures from the tool catalog; comparable-name lookups resolve `tools.Bash`-style spellings; namespace proxies resolve `tools.mcp.fixture.echo`; live MCP tools join the script face as `mcp__server__tool` with `describeNamespace` metadata. |

## Result contracts, catalog, and store

| ID | What it decided |
|---|---|
| ISSUE-11 | Nested calls are UI detail (ToolDetailPayload); the model-visible body is the script's own output, so externalization never hides UI rows. |
| ISSUE-13 / T-13 | `store()`/`load()` keep JSON values across calls; only a successful script's writes reach the session, as one `codemode_store` line. |
| F1 | The failure body places the last output excerpt where the model can read it. |
| F4 / F5 | Retired with the catalog selector: the twelve-tool face is always whole, so there is no budget or omission notice to name. |
| F6 | A search limit above the cap is not a shape error; it gets its own message. |
| Image output | `image(value)` accepts a base64 data URI, `{ image_url }`, or an image block like pi; it detects PNG/JPEG/GIF/WebP, enforces the 16 MiB / 100k-item output cap, and forwards retained `ToolImage` values in the rich codemode result so image-capable models receive them. |

## Review findings without an ID

Some comments cite a review finding by letter only (`F3`, `F7`, `C1`, `C4`).
They are covered by the rows above. A finding that changes behavior gets a test
or a behavior comment in the same change, which is the citable record after the
port.
