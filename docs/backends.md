# Model backends

Which models wisp can run a conversation on, how to get their assets onto this Mac, how to name
them, what each declares it can do, and what goes wrong. The decisions are
[ADR 0013](decisions/0013-model-selection.md), [ADR 0016](decisions/0016-local-runtimes-through-an-executor.md),
[ADR 0019](decisions/0019-model-backends.md), for MLX and Core AI's windows,
[ADR 0052](decisions/0052-mlx-on-a-par-with-ollama.md), and, for llama.cpp and LM Studio,
[ADR 0058](decisions/0058-a-shared-http-executor.md).

## How selection works

`--model`, `config.json`'s `model`, and the MCP `respond` argument `model` all take the same spelling:

| Spelling | Backend | Where the model runs |
| --- | --- | --- |
| `system` (default) | Apple's Foundation Models | on device |
| `private-cloud` (alias `pcc`) | Apple's Private Cloud Compute | Apple's servers, with a note on stderr |
| `ollama:<name>` | a local Ollama server | on device, in Ollama's process |
| `llamacpp:<name>` | llama.cpp's `llama-server` | on device, in the server's process |
| `lmstudio:<name>` | LM Studio's server | on device, in LM Studio's process |
| `coreai:<name-or-path>` | Apple's Core AI framework, in wisp's process | on device |
| `mlx:<name-or-path>` | MLX Swift, in wisp's process | on device; in the release and in builds made with the `MLX` trait |

`wisp models` lists the models that can serve a conversation right now, with what wisp knows of each (runtime,
parameters, size, format, the window and how it was decided, where an MLX model lives, whether it is enabled, and
its capabilities), and `--all` adds the rest with the reason each is excluded ([wisp.md](wisp.md)); `wisp doctor`
checks the configured model resolves. A backend this build lacks is refused with the registered ones named. A model
can be turned off with `wisp models disable <name>`: it is then not offered and is refused wherever a model is
chosen; the default cannot be ([ADR 0056](decisions/0056-models-enabled-and-disabled.md)). When chat's configured
model is unavailable as it starts, chat starts on `system` and says so; `respond` and MCP fail instead.

Every backend is the same above the model: the tool loop, the approval gate, the sandbox, transcripts,
and the audit log are unchanged. When a conversation opens, wisp records `model.resolved` with the
backend, the model, the asset behind it, and its declared capabilities (`docs/logging.md`).

## Private Cloud Compute

`private-cloud` needs the managed entitlement `com.apple.developer.private-cloud-compute`, which Apple
grants to a developer account on request (one in the App Store Small Business Program, under two million
first-time downloads), for apps distributed through the App Store, and which only a provisioning profile can
authorise ([roadmap.md](roadmap.md), "Later: Private Cloud Compute", researched 2026-10-23). A command-line tool such as the Homebrew
or `swift build` binary cannot carry it, whether signed ad hoc or, as releases are from 0.30.1, with a Developer ID. The framework does not say so: on this Mac on
2026-09-20 `PrivateCloudComputeLanguageModel.availability` was `available` and `quotaUsage` below the
limit, and the first request failed with `LanguageModelError` code -1 wrapping
`ModelManagerServices.ModelManagerError` code 1046. wisp therefore checks its own code signature
before asking the framework and refuses with a sentence:

```
model 'private-cloud' is unavailable: this binary lacks the com.apple.developer.private-cloud-compute entitlement, …
```

`wisp models --all` shows the same line. Once the entitlement is present, resolving the model reads its
window from `PrivateCloudComputeLanguageModel.contextSize` (an async, throwing property; 32,768 tokens on
this Mac on 2026-09-29, read without the entitlement in a probe), so `Agent` condenses ahead of it; if
the read throws or takes over five seconds, the window stays unknown until an overflow reports it. Until wisp ships as a signed app with the entitlement, the
spelling is accepted for that future and every run of it is refused before any data leaves the Mac.

## Capabilities are declared, never assumed

A model may run a conversation, call tools, produce schema-shaped output, or reason. wisp opens a
conversation only when the model declares what the request needs, and refuses before generation with a
hint otherwise. Who declares them:

| Backend | Source of the declaration |
| --- | --- |
| `system`, `private-cloud` | the framework |
| `ollama` | the server's `/api/show` `capabilities` for that model (`tools`, `completion`, `thinking`, `vision`); a model without `completion`, such as an embedding model, is refused at resolution because it cannot hold a conversation |
| `llamacpp` | schema replies always (the server holds the reply to the schema with a grammar); tool calling when `/props` says the chat template supports tool calls and no recorded check found it fails, else `config.json` (`llamacpp.models.<name>`), declared by the operator or recorded by wisp's check (`wisp models enable` or `check`) |
| `lmstudio` | schema replies always; tool calling from `/api/v1/models` `trained_for_tool_use`, thinking from its `reasoning`; an `embedding` model is refused at resolution |
| `coreai` | the bundle: tool-call markers in the tokenizer, a thinking format, the engine's guided-generation support |
| `mlx` | `config.json`: the operator's declaration, or what wisp's check of the model recorded when it was enabled or checked (`wisp models check`); an undeclared model is text only |

A text-only model can always run a conversation with no tools: `--no-tools` on the CLI, `tools: []`
over MCP. Declared support is eligibility, not quality: a model that declares tool calling may still
call tools badly, and only an evaluation says how well.

## Thinking, per model and per call

A model that can think is asked to, or not, per request ([ADR 0053](decisions/0053-the-models-thinking-shown.md),
amended 2026-10-11 and 2026-10-17). The values mean the same on every runtime that takes them: `false` is no thinking,
`true` thinking as long as the model wants, and a level thinking within that level's measure. What each request sends is decided in this order:

1. **The call.** wisp's own calls that gain nothing from thinking ask a model that can think not to: the model
   classifier's verdict, a schema reply (`respond` with a `schema`, `triage`, `summarise_diff`, the thorough passes
   of `scan_secrets` and `redact`), the fact distiller, the running summary, and the assessment. A change draft's
   writing step keeps the model's default. On `granite4.2:8b` thinking made each of these 4 to 15 times slower and
   bought nothing measurable ([measurements.md](measurements.md), "granite4.1 against granite4.2").
2. **The conversation.** `respond`'s `think`, chosen when an MCP thread starts, asks every turn of the thread (and its
   schema replies) for what it chose ([mcp.md](mcp.md)).
3. **The model's own setting**, `<runtime>.models.<name>.think`: `ollama.models.granite4.2:8b.think false`.
4. **The runtime's**, `ollama.think`, `mlx.think`, or `llamacpp.think`.
5. **Nothing**: the runtime's and the model's own default.

How each runtime takes it:

| Runtime | Sent as | Values | Sent to |
| --- | --- | --- | --- |
| Ollama | `/api/chat`'s `think` | `true`, `false`, `low`, `medium`, `high`, `max` | a model whose `/api/show` capabilities include `thinking` |
| llama.cpp | `chat_template_kwargs.enable_thinking`; off adds `reasoning_effort: "none"` and `thinking_budget_tokens: 0`; a level adds `thinking_budget_tokens` (`llamacpp.thinkingBudget`) and, to a template that takes one, `reasoning_effort` | `true`, `false`, `low`, `medium`, `high`, `max` | a model whose chat template thinks (`/props`) or is declared `reasoning`; a configured value to every model |
| MLX | the chat template's `enable_thinking` | `true` or `false` (a level is on) | a model whose template marks thinking and takes the flag; one that does not keeps its default |
| LM Studio, Core AI, Apple's models | nothing | | LM Studio sets thinking per model in its app |

A model that cannot think is sent nothing, whatever is asked. MLX's bridge executor decides for itself.

A model asked not to think may think anyway and write it into the reply: `granite4.2:8b` through Ollama now and then
reasons and closes it with a lone `</think>`, its template having opened the block in the prompt. For a model that
can think, wisp takes such text as thinking on every runtime, not only MLX: a reply that opens with `<think>` is
thinking until the tag closes, and other text is held until a closing tag makes what came before it thinking, or the
reply ends and it was all reply; once the runtime sends thinking of its own, the text streams as it comes
([ADR 0053](decisions/0053-the-models-thinking-shown.md), amended 2026-11-01).

## Ollama

Install and run [Ollama](https://ollama.com); `ollama pull <name>` fetches a model. `config.json`:

```json
{ "model": "ollama:qwen3-coder", "ollama": { "baseURL": "http://127.0.0.1:11434", "timeoutSeconds": 120 } }
```

**The window is sized per model** ([ADR 0043](decisions/0043-context-window-from-memory.md)). When a model
is selected, wisp works out its window from the model's shape and the Mac's memory:
- the model's maximum and shape come from `/api/show`, and its weights' size from `/api/tags`;
- the key-value cache costs 2 × layers × key-value heads × head size × 2 bytes per token;
- a model that reports its layers individually (gemma4: `attention.head_count_kv` and
  `attention.sliding_window_pattern` as arrays, one entry per layer) is counted layer by layer. Only the layers
  that attend to the whole window grow with it, at their own key-value heads × (key length + value length) × 2
  bytes per token each. The sliding-window layers keep `sliding_window` tokens plus a batch of 2,048, at
  `key_length_swa` and `value_length_swa` (the model's key and value lengths when those are missing), a fixed
  cost taken off the budget first. A model whose Modelfile names a `DRAFT` (gemma4's speculative decoder) adds
  one more whole-window layer as wide as its widest, and its working buffers are counted twice. The reason says
  how the layers were counted, for example `40 of 48 layers sliding-window (1,024 tokens), with a draft model`;
- a hybrid model, which interleaves attention with recurrent (state-space) layers (`qwen35`: qwen3.8, ornith), counts
  only its attention layers per token: every `full_attention_interval`th layer, or, for a model reporting heads
  per layer, those with heads. The recurrent layers' state does not grow with the window; it is sized from the
  `ssm.*` fields as llama.cpp allocates it (32-bit, once plus once per drafted token for a model that drafts) and
  taken off the budget first. The model's own draft layers (`nextn_predict_layers`) count as a draft model's do.
  The reason names the class, for example `16 of 64 layers attention, with 1 draft layer of its own; 748 MiB
  recurrent state`;
- the window is the largest multiple of 4,096 at which the weights, the cache, and 512 MiB of buffers fit
  half the memory available now, and no more than three quarters of installed memory, capped at the
  model's maximum;
- it is never below 8,192 tokens.

On 2026-09-29, with 19.6 GB available, `granite4.1:8b` (131,072 at most) got 24,576 tokens, estimated at
9.2 GiB; Ollama loaded it in 8.95 GiB. On 2026-10-04, `gemma4:12b` was measured at exactly the 18 KiB per token
the per-layer rule estimates (16 KiB for its 8 global layers, 2 KiB for its draft model); with 30 GB available
it gets its full 262,144 tokens. On 2026-10-05, `qwen3.8:27b` was measured at the 68 KiB per token and 748 MiB of
recurrent state the hybrid rule estimates (it had been counted at 260 KiB), at 8,192 and 32,768 tokens, and
`ornith:9b` at 32 KiB and 50 MiB; with 30 GB available ornith now gets 262,144 tokens instead of 65,536. The
`model.resolved` audit event records the window and why.
Setting `contextLength` fixes one window for every model instead, and `ollama.models.<name>.contextLength` one
model's, ahead of it, so one model can be held to a size while the rest are sized from memory:

```
wisp config set ollama.models.qwen3.8:27b.contextLength 16384
```

`wisp models` (`FROM` is `model config`) and `wisp doctor` ("configured for this model") say which setting gave
the window.

Errors: `no Ollama server at <url>` when nothing listens; `Ollama has no model '<name>'; installed: …`
when the name is unknown (the `:latest` tag may be omitted). Once the server has the request: `Ollama at <url>
stopped before the reply was done (…); nothing of it was kept` when the connection is lost, or the stream ends
without the chunk that says `done`; `Ollama at <url> sent nothing for N s (ollama.timeoutSeconds); the request was
abandoned` when it goes silent. Either ends the turn with that error, recorded as the turn's `error` event: what
had streamed is not kept as a reply, and a tool call that had arrived is not run, so the conversation's next turn
goes to Ollama without it. Tested with a fake server that drops the connection, closes it early, or holds it open
(`OllamaInterruptionTests`). Ollama does not signal context overflow; it silently drops the front of the prompt once it passes the
server's window. wisp therefore asks for an explicit window on every request (the sized or configured
window, sent as `num_ctx`; larger windows cost memory) and reads the token usage every reply reports, and `Agent`
condenses the transcript ahead of the window when the last request plus the new prompt would pass 85%
of it (`docs/context-management.md`). `/tokens` in `wisp chat` shows that reported usage for these
models.

Ollama is sent each tool's JSON Schema, but its models are not held to it when they write a call's
arguments. The framework refuses a call that lacks a required property, and a refused call ends the whole
turn. On 2026-09-29 `granite4.1:8b` called `system_info` with `{"topic": "processes"}`. `process` is
required so that the on-device model always names one, and its description says "otherwise empty", so
the turn ended. The executor therefore fills a missing required string with `""`, a missing array with
`[]`, and a missing boolean with `false` before the framework sees the call. A missing number or
choice has no neutral value, so it is left out, and the call still fails. An array written as a string
ends the turn the same way: on 2026-10-27 `qwen3.8:27b` sent `plan`'s `dependsOn` as `"t1.1"` and as `""`
in three of five conversations. So an array property given a string becomes a list, `""` an empty one and
any other string the one item. The same completion applies to llama.cpp, LM Studio, and MLX.

A Mistral model can write its calls as text in its own format, `name[ARGS]{…}`, which its Ollama template leaves
in `content` instead of `tool_calls`. `ministral-3:14b` did so throughout the 2026-10-04 comparison, so wisp saw
no calls ([measurements.md](measurements.md), "The local-model comparison, 2026-10-04"). Probed on 2026-10-06 with
two files to read, it wrote the first call as text (`read_file[ARGS]{"path": "/tmp/notes.txt"}`, one token a
chunk) and Ollama parsed the second. The executor therefore holds back a reply's text while it may still be such
calls, which in practice means its first few characters, and at the reply's end reads it as calls if it is exactly
that: one or several, each an offered tool's name followed directly by `[ARGS]` and one JSON object, with nothing
else around them but whitespace and the `[TOOL_CALLS]` marker. Those calls are made before any Ollama parsed
while the text was held, in the order the model wrote them. Anything else, such as text that mentions
`read_file[ARGS]{…}` or a tool the request does not offer, is the reply as the model wrote it. The rules are the
ones wisp's MLX executor applies to calls a template states and mlx-swift-lm misses (`TextToolCalls`). Only a
request that offers tools and wants no schema reply holds anything back.

Models tried on 2026-09-23 on an M4 Max with 48 GB, Ollama 0.33.3, wisp 0.8.1, through `wisp respond`
with the default `contextLength`. Each ran five prompts three times: the git-thread instruction from
`AGENTS.md` with `git log --oneline -3`; the same with a quoted, piped command
(`git log --format='%h %s' -2 | tail -1`), to check that the command is not rewritten; a task in which the
model chooses the command (count the `.swift` files under a directory); the `current_date` loop; and a
text-only question. Every model passed all fifteen, and the audit log showed the quoted command run as
given every time. Times are warm, per turn, and include wisp's classifier and sandbox; the first turn
after a model loads is slower (the cold column).

| Model | Size | Declares | git | verbatim | task | date | text | cold |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `qwen3-coder` | 30.5B, 18.6 GB | tools | 3 s | 4 s | 3.4 s | 0.4 s | 0.2 s | 13 s |
| `granite4.1:8b` | 8.8B, 5.4 GB | tools | 3.4 s | 4.1 s | 3.8 s | 0.6 s | 0.2 s | 8 s |
| `ornith:9b` | 9.0B, 5.6 GB | tools, reasoning | 5.8 s | 7.4 s | 6 s | 1.7 s | 3 s | 24 s |
| `qwen3.8:27b` | 27.3B, 17.7 GB | tools, reasoning, vision | 12 s | 14 s | 13.5 s | 6 s | 2 s | 17 s |

The reasoning models are slower because wisp does not send Ollama's `think` option, so they think in full
on every turn. `granite4.1:8b` matched `qwen3-coder` at under a third of the memory. `ornith:9b` once
named the wrong weekday for the date; `current_date` returns an ISO timestamp without one. Five prompts
are a smoke test, not an evaluation: they show that these models drive wisp's tools, not how well they
handle longer tasks.

## llama.cpp and LM Studio

Both serve OpenAI's chat-completions API, and wisp speaks it to them through one executor with a small dialect
for what differs ([ADR 0058](decisions/0058-a-shared-http-executor.md)). What they share:

- **Requests.** Each request carries the whole conversation to `/v1/chat/completions` with `stream: true` and
  `stream_options.include_usage`, the tools with their JSON Schemas, and for a schema reply `response_format` of
  type `json_schema`. Calls carry positional ids (`call00001`, nine letters and digits, as Mistral's templates
  require) and each tool output names the call it answers. The model's thinking is never sent back.
- **The stream.** Reply text, thinking (`delta.reasoning_content` or `delta.reasoning`, shown and audited as
  Ollama's is, [ADR 0053](decisions/0053-the-models-thinking-shown.md)), and tool-call fragments gathered by
  `index` until the choice finishes; missing required strings, arrays, and booleans are filled as for Ollama,
  and calls written as text in Mistral's format are read back the same way. Usage comes from the last chunk;
  without a reasoning count from the server, each chunk of thinking counts one token.
- **The window is the server's.** The server holds the model at a window it chose, so wisp reads it instead of
  sizing one from memory; the listing's `FROM` says `server`. A request the server refuses as larger than its
  window is condensed and retried, and so is one whose reply the server stops with `finish_reason` `length` when
  wisp asked no `max_tokens`: with no limit asked, `length` is the end of the window, not of the reply.
- **Errors.** `no llama.cpp server at <url>: …; start one with llama-server -m <model.gguf>, or set
  llamacpp.baseURL` (or the LM Studio equivalent, or, under `llamacpp.server llama-app`, to start Llama.app or that
  it is not installed) when nothing answers; `llama.cpp serves no model '<name>'; it
  serves: …`; `… refused the request (HTTP 401): … set WISP_LLAMACPP_API_KEY, or llamacpp.apiKey in config.json`;
  `llama.cpp at <url> stopped before the reply was done (…); nothing of it was kept` when the stream ends before a
  choice finishes or `[DONE]` comes, or the connection is lost; `… sent nothing for N s (llamacpp.timeoutSeconds)`
  when it goes silent: `timeoutSeconds` (1 to 86,400; 120 by default, as for Ollama) is an idle limit, reset by
  every byte, not a limit on the whole reply. A cancelled request is cancelled, never "no server". A refusal's
  body is read to 4 KiB and no further. A `baseURL` that is not an `http` or `https` URL with a host, a
  `timeoutSeconds` out of range, or a `contextLength` outside 512 to 4,194,304 is refused when `config.json` loads,
  for every server section, rather than replaced by the default. Chat falls back to `system` when its configured model is unavailable, as for Ollama.
- **The key.** When the server was started with one, set `WISP_LLAMACPP_API_KEY` or `WISP_LMSTUDIO_API_KEY` (it
  wins), or `apiKey` in the section. It is sent as `Authorization: Bearer …` and never logged; `wisp config` and
  `inspect` show only `set (…)` or `unset`. The environment keeps it out of `config.json`, which a tool that reads
  files could otherwise read.

LM Studio has not been run against: it was not installed on this Mac when this was built (2026-10-09). llama.cpp
was, on 2026-10-17 (Homebrew's 0.7.0, build 11669): listing, tool calls, thinking, its levels and budgets, and the
prompt cache, with `granite4.1:8b`'s own weights served by both Ollama and `llama-server` at the same speed (72
tokens a second generated on an M4 Max; prompts read at 657 and 721 a second; both reuse the prompt's cached
prefix). The executor was first checked live against Ollama 0.35.1's own OpenAI-compatible endpoint (a tool
call through the loop, and thinking streamed as `delta.reasoning`), and every behaviour above is tested against a
fake server for each dialect (`OpenAICompatibleExecutorTests`, `OpenAICompatibleBackendTests`).

### llama.cpp

Install llama.cpp (`brew install llama.cpp`, or a release from its repository) and serve one model:

```
llama-server -m ~/models/Qwen3-8B-Q4_K_M.gguf -c 32768
```

```json
{ "model": "llamacpp:Qwen3-8B-Q4_K_M", "llamacpp": { "baseURL": "http://127.0.0.1:8080", "timeoutSeconds": 120 } }
```

- **Whose server.** `llamacpp.server` chooses ([ADR 0082](decisions/0082-a-llama-cpp-server-wisp-starts.md)):

  | Value | What wisp does |
  | --- | --- |
  | `off` (the default) | Connects to `llamacpp.baseURL` (`http://127.0.0.1:8080`), a `llama-server` you start, and starts nothing, as before 0.33.0 |
  | `llama-app` | Uses Llama.app's server and starts nothing; you add models in Llama.app |
  | `wisp` | wisp's own server, a `llama-server` router over the models you added, kept running by a LaunchAgent, on `127.0.0.1` port 8933 with a key wisp makes ("wisp's own server, end to end", below) |

  Llama.app (bundle identifier `app.llama.Llama`) runs llama.cpp's router on `127.0.0.1` port 9931, llama-server's own
  default. It writes the port nowhere wisp could find (not in its defaults, its `models.ini`, or
  `~/.config/llama/models.user.ini`; Llama.app 0.46.1, probed on 2026-10-29), so under `llama-app` wisp connects to
  `http://127.0.0.1:9931` unless `llamacpp.baseURL` is set, which wins. Its server has no API key and answers any
  origin, so any process on the Mac and any web page you open can use its models: wisp says so when the setting is
  chosen and in `wisp doctor`'s `llama.cpp server` finding, which also says whether Llama.app is installed (in
  `/Applications` or `~/Applications`) and whether its server answers, rather than refusing it. It names models by
  their Hugging Face repository and quantisation, `llamacpp:ggml-org/gemma-4-E4B-it-GGUF:Q8_0`, which wisp takes as
  given (the scheme ends at the first colon). Removing such a model is Llama.app's to do. The setting is llama.cpp's
  alone: `lmstudio.server` is refused as `config.json` loads.
- **The models wisp's server knows.** Under `wisp`, the `llamacpp:` models are the GGUF files you add with
  `wisp models add PATH` (or chat's `/models add PATH`), each linked into wisp's llama.cpp models folder,
  `~/Library/Application Support/Wisp/llamacpp/models` (ADR 0082, decision 2), as `<name>.gguf` pointing to the
  file's real path. The file is never copied or moved. wisp looks for GGUF files only when asked, in the Hugging Face cache, LM Studio's
  models, and Ollama's, for `wisp models add --list` and `Wisp.app`'s **Found on This Mac**
  ([ADR 0093](decisions/0093-find-gguf-models-and-start-the-server-from-the-app.md)); an Ollama model is added by its
  blob, under a name, with `--name`. The name
  is the file's name without `.gguf`, which is how llama-server's router names each file in `--models-dir` (probed on
  2026-10-29, [measurements.md](measurements.md), "A llama.cpp router for wisp's models"), so the folder is what the
  router will be started on. A file is added only if its name ends in `.gguf`, it begins with GGUF's magic bytes, and
  its name is 1 to 64 characters from `[A-Za-z0-9._-]`; a name linked to another file is refused. `wisp models` then
  lists the folder rather than asking a server: each link as `llamacpp:<name>`, with its file's size, `WHERE`
  `linked file`, or `broken link` when the file is gone, every one shown whether or not it can be used. Until the
  using one is refused before the server is asked: a name with no link says to add it, and a broken link that its
  file is missing. The router reads the folder only when it starts (probed on 2026-10-30: a link added while it ran
  was not listed), so adding or removing a model restarts it when its LaunchAgent is registered, and says so. `wisp models uninstall llamacpp:<name>` removes the link only, saying where the file stays, and
  clears `llamacpp.models.<name>`. Adding is the person's: the model's `models` tool does not offer it, and the
  default policy refuses `wisp models add` to the model. Under `off` and `llama-app` the folder is not read, and
  `wisp models add` is refused.
- **Which `llama-server` wisp's server runs.** The one you approve, `llamacpp.serverPath`, never the first on `PATH`
  (ADR 0082, decision 5). Approving is setting it:

  ```
  wisp config set llamacpp.serverPath /opt/homebrew/bin/llama-server
  ```

  `wisp models server on [PATH]` does that and sets `llamacpp.server wisp` in one step, as `Wisp.app`'s **Turn On…**
  does: it takes the file named, else the one approved already, else Homebrew's, and shows its path and digest
  before asking; `wisp models server off` turns the server off, and `wisp models server` says how it stands
  ([wisp.md](wisp.md#wisp-models-server-statuson-pathoff---yes)).

  wisp keeps the path as you gave it (a Homebrew link stays the link), and records the real path it resolves to, the
  file's SHA-256, and when, in `~/Library/Application Support/Wisp/llamacpp/server.json` (`$WISP_HOME/support/…`
  under `WISP_HOME`), a folder and file only you can read; `config.json` holds only the path. The file must be a
  regular file you can execute whose first bytes are a Mach-O header; its name is not checked, so a renamed copy is
  fine. Before every start, wisp's server checks the path against the record and refuses when it is not set, not
  approved (a path written into `config.json` by hand is not), resolves to another file, is missing, or has another
  digest, saying which, with both digests' first 12 digits, and the command that approves it again. Every
  `brew upgrade llama.cpp` moves the link to a new Cellar folder and changes the digest, so after one, run the same
  `wisp config set` again; it says what it replaced. `wisp config unset llamacpp.serverPath` removes the approval.
  `wisp doctor` shows the state under `llamacpp.server wisp`. Approving is the person's: the default policy refuses
  `wisp config set|unset llamacpp.serverPath` to the model, chat's `/config` sends you to a terminal for it, and a
  session's commands may not write the support folder. The digest covers the executable alone: the libraries
  `llama-server` loads from its install (Homebrew's `libllama`, `libggml*`) are not checked.
- **wisp's own server, end to end.** Under `llamacpp.server wisp` (ADR 0082, decisions 1, 4, 6, and 7):

  ```
  wisp config set llamacpp.serverPath /opt/homebrew/bin/llama-server   # approve the binary
  wisp config set llamacpp.server wisp                                 # register and start the server
  wisp models add ~/models/Ternary-Bonsai-2-9B-Q2_0.gguf               # link a model; refused until the line above
  wisp doctor                                                          # is it running, and what is loaded
  wisp --model llamacpp:Ternary-Bonsai-2-9B-Q2_0 "…"
  ```

  Setting `llamacpp.server wisp` registers a LaunchAgent, `com.pidster.wisp.llamacpp`, and says so before it does.
  From `Wisp.app` the agent is the app's own (`Contents/Library/LaunchAgents/com.pidster.wisp.llamacpp.plist`),
  registered with `SMAppService`, so it shows in System Settings > General > Login Items & Extensions as Wisp, where
  you can turn it off; macOS may ask you to allow it there first, which wisp and `wisp doctor` say. A wisp from the old
  Homebrew formula, or a build, writes `~/Library/LaunchAgents/com.pidster.wisp.llamacpp.plist` naming its own `wisp`
  (for the formula, Homebrew's `opt` link) and loads it with `launchctl bootstrap gui/<uid>`. launchd starts
  it at once and at each login, and again after any exit but a clean one, a crash or a kill such as one that frees memory (`KeepAlive`
  `SuccessfulExit` false, after 30 s at the soonest); a refusal to start exits 0 and waits for you rather than starting
  again in a loop. A killed model process is not the agent's to restart: the router starts it again on the next
  request. With `WISP_HOME` set, or
  `WISP_LLAMACPP_AGENT=off`, nothing is registered: wisp says so and you run `wisp llamacpp serve` yourself.

  The agent runs `wisp llamacpp serve`, a hidden subcommand. It reads the configuration, refuses unless the setting is
  `wisp` and the approved `llama-server` passes its check (above), makes the key file once, records
  `llamacpp.server.start`, and then replaces itself with `llama-server` (`execve`), so launchd supervises the server
  itself. The server is started as:

  ```
  llama-server --models-dir <support>/llamacpp/models --models-max 2 --ctx-size 65536 --parallel 1 \
    --sleep-idle-seconds 600 --no-ui --host 127.0.0.1 --port 8933 --api-key-file <support>/llamacpp/api-key
  ```

  with llama.cpp's own `LLAMA_*` environment variables left out, so none of them can change the host or the key.
  `--no-ui` turns off llama.cpp's web UI, which wisp does not use: `/` answers 404 rather than serving the page, and
  the router passes the setting on to each model's process (`--no-webui`, the name 0.7.0 calls deprecated, in the
  model's own arguments; probed on 2026-10-30). It
  loads a model on the first request that names it; the router passes its context, slot, and idle settings on to each
  model's process. Its output, and `wisp llamacpp serve`'s own lines, go to `~/Library/Logs/Wisp/llamacpp.log`
  (`$WISP_HOME/logs/llamacpp.log` under `WISP_HOME`), moved aside to `llamacpp.log.1` at a start once past 8 MiB.

  **The key.** 32 random bytes, written as 64 hex digits to `~/Library/Application Support/Wisp/llamacpp/api-key`,
  a file only you can read in a folder only you can open, made at the first start and kept. It is passed by file, never
  on the command line, and never logged or shown: not in the audit, `wisp doctor`, `wisp config`, or an error. Under
  `wisp` it is the only key wisp sends: `llamacpp.apiKey` and `WISP_LLAMACPP_API_KEY` are not used, since the server
  answers no other (a request without it gets 401), and `llamacpp.baseURL` is not used either: wisp asks
  `http://127.0.0.1:<llamacpp.serverPort>`.

  **The settings**, each changed with `wisp config set` from a terminal, which restarts the server when it is
  registered (`launchctl kickstart -k`), and says so; a loaded model loads again on its next request:

  | Setting | Default | What it does, and what it costs |
  | --- | --- | --- |
  | `llamacpp.serverContextLength` | 65,536 | Tokens of conversation a model holds. More costs memory: the 9B Bonsai took 3.8 GB at 32,768 and about 5 GB at 65,536, one slot (2026-10-30), 11.4 GB at llama.cpp's own 262,144 and 4 slots |
  | `llamacpp.serverSlots` | 1 | Requests a model answers at once. Each slot costs memory as more context does |
  | `llamacpp.serverModelsLoaded` | 2 | Models in memory at once; asking for one more unloads the least recently used, which then takes seconds to load again (1.4 to 2.4 s for the Bonsai models, 2026-10-29) |
  | `llamacpp.serverIdleSeconds` | 600 | Seconds without a request before a model sleeps, giving back most of its memory: the 9B fell from about 5 GB to under 400 MB; the next request woke it (2026-10-30). 0 never sleeps |
  | `llamacpp.serverPort` | 8933 | Its port on `127.0.0.1`: not 8080, where `off` looks for a server you start, nor 9931, llama-server's default and Llama.app's |

  Approving another `llama-server` (after `brew upgrade llama.cpp`) restarts it too. Turning it off: `wisp config set
  llamacpp.server off` (or `llama-app`, or `unset`) unregisters the agent, which stops the server and its models;
  `wisp uninstall`, from `Wisp.app`, unregisters it as well; turning Wisp off in Login Items stops it until you turn it
  on. Uninstalling the formula's wisp leaves its file in `~/Library/LaunchAgents`, so set the setting to `off` first;
  `brew uninstall --zap --cask pidster/tap/wisp` removes that file.
  These are the person's: the default policy refuses `wisp config set|unset llamacpp.server…` to the model, and chat's
  `/config` sends you to a terminal. Unregistering also removes a job launchd still holds for the label when
  `SMAppService` reports no agent (`launchctl bootout gui/<uid>/com.pidster.wisp.llamacpp`), and says so: on
  2026-10-30, after an update, `SMAppService` said the app's agent was not found while launchd kept its job, and
  unregistering did nothing.

  **Registered by another install.** One label serves every install, and launchd holds one job of it. A `wisp` that
  did not register that job, such as the formula's wisp or a build while `Wisp.app`'s Login Item runs the server, reads
  who did from `launchctl print gui/<uid>/com.pidster.wisp.llamacpp` (`managed_by = com.apple.xpc.ServiceManagement`
  is the Login Item; a `path` is a LaunchAgent file) and reports the agent "registered by Wisp.app's Login Item, not
  by this wisp", which `wisp doctor` passes when the server answers. It never registers a second job of the label,
  which would boot out the other or fight it: setting `llamacpp.server wisp`, a restarting setting, an approval, or a
  model change restarts the job that is there (`kickstart -k`; the router reads the same `~/.wisp`); setting it off
  and `wisp llamacpp agent repair` are refused, naming the command for the wisp that registered it, such as
  `/Applications/Wisp.app/Contents/MacOS/wisp config set llamacpp.server off`; `wisp uninstall` leaves it and says so.
  The one exception is a job whose program is gone, such as the formula's LaunchAgent file once the formula is
  uninstalled: from `Wisp.app`, turning the server on or `wisp llamacpp agent repair` removes that file and registers
  the app's Login Item in its place, and says so
  ([ADR 0084](decisions/0084-homebrew-installs-the-app-from-a-cask.md), decision 8).

  **After an update.** `wisp update`, once the new `Wisp.app` is in place, registers it with Launch Services again
  (`lsregister -f`) and, when the agent is registered, waiting for approval, or held by launchd, unregisters it and
  registers it again through the new app's own `wisp`, so launchd runs the app as it now is; the server stops and
  starts again, and each step is said. On 2026-10-30, after `wisp update` replaced the app (0.32.0 to 0.33.0), and after
  a trial app of the same bundle identifier had been registered and deleted, registering the agent left launchd
  refusing to start it (last exit code 78, `EX_CONFIG`, a launch constraint listing no code hashes), with nothing in
  the log; `lsregister -f` on the app, unregistering, and registering mended it. The cause is not proven: a record in
  Launch Services of a copy since deleted or replaced is the leading guess. A failure in these steps does not fail the
  update: it is said as a warning naming the mend. Updating to 0.33.1 runs 0.33.0's `wisp update`, which lacks this
  step, so after that one update run the mend once by hand.

  **Mending it.** `wisp llamacpp agent repair` (hidden from `--help`) does the same by hand: registers `Wisp.app` with
  Launch Services again, when the agent is its Login Item, unregisters the agent, removing a job launchd still holds,
  and registers it again. It registers nothing that is not registered; `wisp config set llamacpp.server wisp` does
  that. `wisp doctor` names it when launchd refused to start the agent, or holds a job Login Items does not list.

  ```
  wisp llamacpp agent repair    # Launch Services, then the agent, again
  wisp doctor                   # the llama.cpp server finding: LaunchAgent: registered
  ```

  **When it does not answer**, using a `llamacpp:` model says why, with what to do: the binary is not approved or has
  changed; the agent is not registered (`wisp config set llamacpp.server wisp` registers it); it waits for your
  approval in Login Items; launchd refused to start it (last exit code 78) or holds its job while Login Items lists
  none (run `wisp llamacpp agent repair`); no agent is registered for this home (run `wisp llamacpp serve`); it has not started yet
  (no key); or it is registered and not running, with the log to read. `wisp doctor`'s `llama.cpp server` finding gives
  the binary's state, the agent's, whether the server answers with the key and each model it lists with its status
  (`loaded`, `unloaded`, …), the settings, and the log.
- **Names.** `/v1/models` lists the model by the `-m` path or the `--alias` given; a path is named by its file's
  name without `.gguf` (`llamacpp:Qwen3-8B-Q4_K_M`), and the path itself is accepted too. A router serving several
  models (`--models-dir`) lists each, and wisp asks `/props` about the one it uses.
- **Window.** `/props` `default_generation_settings.n_ctx`, the window of a slot, which one request gets: `-c`
  divided among the slots (`--parallel`). Without it, 8,192, and the note says why.
- **Tools.** llama.cpp gives any model tools (`--jinja`, its default) and does not say which models call them, so
  a model is usable with tools once `config.json` declares it, or once `wisp models check llamacpp:<name>` (or
  `enable`) has asked it the three short questions of [ADR 0056](decisions/0056-models-enabled-and-disabled.md)
  and recorded what passed under `llamacpp.models.<name>`. When `/props` reports the chat template supports tool
  calls (`chat_template_caps`), that declares it, unless wisp's recorded check found the model calls no tool: the
  check outranks the server's report, which describes the template rather than the model, so such a model is text
  only, as the check said (a capability the operator declared by hand is kept). Schema replies need nothing.
- **Format.** `/v1/models` `meta.ftype`, the quantisation (`Q4_K_M`, `Q2_0`), shown where Ollama's listing shows
  its family and quantisation; llama.cpp reports no family.
- **Thinking.** A model thinks when its chat template does: `/props` gives the template, and one that takes
  `enable_thinking` (Qwen3's, Qwen3.5's), writes a `<think>` block, or takes a `reasoning_effort`
  (`chat_template_caps.supports_reasoning_effort`) is reported `reasoning`, so `wisp models` lists it as thinking,
  `/think` offers its levels, and wisp's own calls ask it not to think. `llamacpp.think` takes Ollama's values, `true`,
  `false`, or a level, for every model, and `llamacpp.models.<name>.think` for one model ahead of it; a configured
  value is sent even to a model whose template wisp does not recognise, and unset sends nothing, leaving the
  template's default. Each is sent so it means what it means to Ollama:
  - `false`: `enable_thinking: false` and `reasoning_effort: "none"`, which the server turns into no thinking
    whatever the template calls its switch, and `thinking_budget_tokens: 0`, without which llama.cpp 1.0.0 still let
    Nemotron 3.5 Bolt think before a schema reply.
  - `true`: `enable_thinking: true`, thinking as long as the model wants.
  - A level: `enable_thinking: true` and `thinking_budget_tokens`, the most it thinks for, from
    `llamacpp.thinkingBudget.<level>`: 1,024 tokens at `low`, 4,096 at `medium`, 16,384 at `high`, and no limit at
    `max` by default, 0 setting no limit. The server ends the thinking there and the model answers. A template that
    takes `reasoning_effort` (`gpt-oss`'s) is sent the level too, `max` as `high`. llama.cpp 0.7.0 takes the budget
    per request although its README documents only the server's `--reasoning-budget`, which applies to every
    request and which a request's budget replaces. So that a build that stops taking it does not go unnoticed,
    a reply that thinks past its budget (by more than 16 tokens or a twentieth of it, the end of the block) is logged
    as an error, once per model and server in a process (`WISP_LOG=error`, or Console), and `wisp doctor` asks a
    server whose model thinks to keep to 32 tokens and says whether it did (the `llama.cpp thinking budget`
    finding; 37 used on 0.7.0, 2026-10-17). After updating llama.cpp, run `wisp doctor`.

  Measured on `Ternary-Bonsai-2-9B-Q2_0` (2026-10-17), a model whose template thinks by default: a one-word risk
  verdict thought for 3,088 tokens (58 s) left to the template and none with `false`, at once, with the same verdict;
  a budget of 64 at `low` ended a timetable sum's thinking at 64 tokens and gave the same answer in 1 s instead of 4.
  Before this, wisp asked no llama.cpp model not to think unless it was declared `reasoning` by hand, so the model
  classifier's every verdict on such a model took about 24 s.

  The server separates thinking from the reply with `--reasoning-format` (`auto` by default); with `none`, thinking
  stays in the reply's text.

### LM Studio

Install [LM Studio](https://lmstudio.ai), download a model, and start the server from the Developer tab (or
`lms server start`):

```json
{ "model": "lmstudio:qwen/qwen3-8b", "lmstudio": { "baseURL": "http://127.0.0.1:1234", "timeoutSeconds": 120 } }
```

- **Names.** A model's `key` as `/api/v1/models` lists it (`lmstudio:qwen/qwen3-8b`). That listing (LM Studio
  0.4.0 and later) gives every downloaded model's parameter count, size, architecture and quantisation, and what
  it can do; an older server's `/v1/models` gives the names only, and wisp then knows nothing more.
- **Window.** A loaded model's window is the one LM Studio loaded it at. A model not loaded is loaded by LM Studio
  at its own default when the first request comes, which wisp cannot see, so it uses 8,192 (or the model's maximum
  when smaller) and says so; load it at the window you want and choose it again.
- **Tools and thinking.** As LM Studio reports them: `trained_for_tool_use` and `reasoning`. A model it does not
  report as trained for tools is usable with tools off only. Thinking is set per model in LM Studio, so the section
  has no `think`. An embedding model is refused.

## Core AI

Apple's Core AI framework runs models exported to `.aimodel` bundles. wisp drives Core AI's engine from its own
executor, with the engine, tokenizer, and constrained decoding from
[apple/coreai-models](https://github.com/apple/coreai-models), which wisp pins by commit (`harness/Package.swift`),
and reads the model's thinking and tool calls itself ([ADR 0088](decisions/0088-core-ai-through-wisps-executor.md),
proposed). coreai-models' `CoreAILanguageModel` bridge is the alternative, `coreai.executor: "bridge"`. Requires
macOS 27 and Xcode 27 to build; nothing extra to run.

Preparing an asset (once, on any Mac with `uv`; downloads the source weights from Hugging Face):

```
git clone https://github.com/apple/coreai-models.git && cd coreai-models
uv run coreai.llm.export Qwen/Qwen3-0.6B --output-dir ~/.wisp/models/coreai
```

That writes a bundle directory (`metadata.json`, the `.aimodel`, a `tokenizer/` folder) under the
models directory. `uv run coreai.model.registry --list-models` lists the supported source models; the
recipes under `models/` give per-family options such as 4-bit weights. Measured on 2026-09-20: Qwen3
0.6B exported in two minutes to 331 MB.

Naming: `coreai:<bundle-directory-name>` under the models directory, or `coreai:/absolute/path` and
`coreai:~/path`. `config.json`:

```json
{ "model": "coreai:qwen3_0_6b_4bit_dynamic", "coreai": { "modelsDirectory": "~/.wisp/models/coreai" } }
```

`modelsDirectory` defaults to `<home>/models/coreai`. wisp never exports or downloads. A models directory
that is a link, and a bundle linked into it by name, are listed and resolved through their real directories, as
MLX's are.

### What runs the model

| | wisp's executor (`coreai.executor: "wisp"`, the default) | The bridge (`coreai.executor: "bridge"`) |
| --- | --- | --- |
| Capabilities | From the chat template: tool calling when it renders tools, reasoning when it marks thinking or routes messages to `self`, guided generation | Detected by the bridge: tool-call markers in the vocabulary, a thinking format, the loaded engine |
| Tool calls | `<tool_call>` frames holding a JSON object, a JSON array, or the XML form (`<function=NAME><parameter=KEY>`, Qwen3.5 and Nemotron); ATEM blocks after a `to=TOOL` header (Muse Glimmer); harmony messages `to=functions.NAME` (gpt-oss); `[TOOL_CALLS]` and a JSON array or `name[ARGS]{…}` (Mistral). A frame that is no call stays in the reply | JSON in `<tool_call>` and ATEM; any other body is dropped silently |
| Thinking | Split by the template's tags, primed when the prompt opens a block; routed `to=self` messages. A template that takes `enable_thinking` is sent what a request asks (off for wisp's own calls, a thread's `think`), else nothing | Tags only when the model writes the opening one, so a template that opens `<think>` in the prompt leaks the thinking and a bare `</think>` into the reply |
| Window | Enforced: a prompt that does not fit is an overflow, which condenses and retries | Not enforced by the bridge |
| Token counts and usage | Exact counts from the template, without loading the weights; usage reported, with Core AI's reused prefix as cached | Reported to the framework only |
| Ctrl-C | Stops generation at the next token | Not reachable by wisp |
| At exit | Engines shut down before the process exits | Not reachable by wisp |

The template's reply format decides how a reply is read. Most templates write free text with thinking between tags
and calls in `<tool_call>` frames. Muse Glimmer's routes each message by a header instead: `to=self` for
thinking, `to=user` for the reply, a tool's name for an ATEM call, `<|eom|>` after each message and `<|eot|>` at
the end of the turn; generation stops once a tool message ends. gpt-oss's harmony format puts each message on a
channel: `analysis` is thinking, `final` the reply, and a message `to=functions.NAME` a call whose body is its JSON
arguments, ended by `<|call|>`, where generation stops. Mistral's templates write `[TOOL_CALLS]` before their calls;
the reply ends as soon as the JSON array after it closes, since Mistral goes on to write a result of its own. A reply that ends on the model's stop token still
inside the thinking block the prompt opened, having said nothing else, is taken as answered there, since Nemotron
answered after a tool result without closing the block. A template in a format wisp does not know is read as tagged
without thinking; the bridge is the fallback. The engine, one per bundle, is shared by every thread on it and
serves one request at a time. Through wisp's executor a reply may run to the end of the window, unless the request
sets its own limit.

Verified on 2026-10-08 on an M4 Max (48 GB) through a draft of wisp's executor, on bundles no longer on that Mac,
each with a one-word question and the `current_date` tool loop. The executor as it now stands has not been run on
a real bundle; its tests drive it over a scripted engine.

| Bundle | Text | Tool loop |
| --- | --- | --- |
| Agents-A1-4B (mlboydaisuke/Agents-A1-4B-CoreAI, int8) | "Paris", 19 s | Called `current_date`, answered in one sentence, 22 s |
| Nemotron-3-Nano-4B (mlboydaisuke/Nemotron-3-Nano-4B-CoreAI, int8) | "Paris", 7 s | Called `current_date`, answered in one sentence, 15 s |
| Muse Glimmer 30B (mlboydaisuke/Muse-Glimmer-30B-CoreAI, int4) | "Paris", 19 s | Called `current_date`, answered in one sentence, 34 s |

Through the bridge on 2026-10-05 the two 4B models made no call and showed their thinking in the reply; Muse
Glimmer worked, at 45 to 83 s a prompt. What wisp has verified, and with which model, is in the changelog for the
release that shipped it; treat any other model as unverified until you run it.

Through the bridge, verified on 2026-09-20 with Qwen3 0.6B (4-bit, exported as above) on an M4 Max: the bridge declared
tool calling, guided generation, and reasoning from the bundle; a text-only reply took 6 s cold and 1 s
warm and was right every time; the `current_date` tool loop ran through the framework, with the model's
thinking recorded as `reasoning` transcript entries, in 3 of 6 attempts. The other 3 ended with
"Session ended without producing a response" from the same prompt, so at this model size and bridge
revision tool calling is declared and demonstrated but not reliable. The live test
(`WISP_COREAI_TESTS=1 WISP_COREAI_MODEL=<bundle> swift test --filter CoreAILiveTests`) asserts the
declaration and the text reply and reports the tool-loop outcomes. Two things to know about thinking models on the bridge: it lets the model
think before it answers and budgets 2048 tokens for reasoning models, so a small model that never
closes its thinking ends the turn with the framework error "Session ended without producing a
response" (since 0.34.0 wisp asks the model once more from the turn's record, and ends the turn with "(the model
ended its turn without a reply)" if that is empty too, audited as `turn.empty`;
[ADR 0083](decisions/0083-an-empty-response-is-asked-once-more.md)); and Qwen3's `/no_think` switch made the
bridge fail every tool call in that probe, so do not put it in the instructions of a tool-using thread.

The context window is the one the bundle was exported for, read from `metadata.json`:
`language.max_context_length` (metadata 0.2), or `max_context_length` at the top level of a 0.1 bundle
([ADR 0052](decisions/0052-mlx-on-a-par-with-ollama.md)). wisp condenses against it as it does against any
known window, `model.resolved` records it with the note `declared by the bundle (metadata.json …)`, `wisp doctor`
says the same, and `wisp models` shows it in `CONTEXT`, with `bundle` in `FROM`. It is not sized from
memory: the export fixes the window and Core AI allocates its own cache within it. A bundle whose metadata
states none leaves the window unknown, as before (wisp assumes 8,192 tokens until an overflow tells it).
Wisp's executor refuses a prompt of the window or more as an overflow, before Core AI sees it; whether Core AI
itself refuses or truncates one, through the bridge, has not been probed.

Errors: `no Core AI bundle at <path> (no metadata.json); bundles under <dir>: …; export one with …`
when the name points nowhere; coreai-models' own message (missing asset, malformed metadata, wrong bundle
kind) when the bundle is incomplete. The bridge reads the tokenizer synchronously at resolve time, wisp's executor
when it first counts; both load the engine on first use, so the first reply after `wisp` starts is slow.

Before a bundle is used, its weights are checked against the hash exported beside them: an `.aimodel` holds
`main.mlirb` and its SHA-256, as 32 raw bytes, in `main.hash`. Core AI itself does not check them. Probed on
2026-10-08, on an M4 Max with a Nemotron-3-Nano-4B bundle (no longer on that Mac) cut short to 100 MB: a bundle Core
AI had not compiled before aborted the whole process inside its compiler on the first request (`LLVM ERROR: cannot
unwrap empty odiec_module_t`, exit 134, after `model.resolved`, with no reply and no error from wisp), and one it had
compiled before answered from Core AI's cache as if whole. A mismatch makes the model unavailable, with the file and
both hashes:

```
Error: model 'coreai:…' is unavailable: …/main.mlirb (100 MB) does not match the SHA-256 beside it (expected
0516a03c…, found 2ca85723…); the bundle is truncated or corrupt, perhaps an unfinished download: fetch or export
it again
```

Hashing reads the whole file, about 2 s a gigabyte on an M4 Max (2026-10-08), so the first use of a bundle takes
that much longer. A file that matched is remembered in `~/.wisp/cache/coreai-verified.json` by its real path, size,
and modification time, and hashed again only when one of them changes; the file is safe to delete. A bundle without
a `.hash` beside its `.mlirb` (a compiled `.aimodelc`, or an older exporter's) is not checked.

Limitations: text and tool calling only; no images or audio (the bridge supports vision models, wisp
does not pass images). Structured output is used by wisp only where a model declares guided
generation, and wisp has no structured-output feature yet. Memory is the model's: a 4B model wants
several GB.

## MLX Swift

MLX Swift ([mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm)) runs models in MLX or Hugging Face
safetensors layout in wisp's own process on the GPU. MLX compiles its Metal kernels at build time, so it is
behind the `MLX` package trait: the ordinary build and the sandboxed pre-commit hook never need the Metal
toolchain, and a build without the trait refuses every `mlx:` model with a message saying so. The release is built with the trait ([ADR 0047](decisions/0047-mlx-in-the-release.md)),
so `Wisp.app`, from the disk image or `brew install --cask pidster/tap/wisp`, runs MLX models.

MLX loads its compiled kernels, one Metal library, when the GPU is first used. It looks for
`mlx.metallib` in the directory of the binary holding its code (the real path, after links), then
`Resources/mlx.metallib` there, then `default.metallib` in a `mlx-swift_Cmlx.bundle` beside the binary
(what `swift build` leaves), then `Resources/default.metallib`. `Wisp.app`, which Homebrew's cask installs too
([ADR 0084](decisions/0084-homebrew-installs-the-app-from-a-cask.md)), carries the build's library in its resources'
`mlx-swift_Cmlx.bundle`, which `wisp` opens at start-up, since a data file in `Contents/MacOS` breaks the app's
signature ([ADR 0072](decisions/0072-a-dmg-and-a-declared-layout.md)). The release's tarball carries it as
`mlx.metallib` beside `wisp` (3.8 MB), the layout the old Homebrew formula installed in the Cellar's `libexec`.
`wisp doctor` repeats the search and loads what it finds; in the formula's layout, reproduced under a scratch prefix
on 2026-10-03, it read:

```
ok   MLX: Metal library <prefix>/Cellar/wisp/0.17.0/libexec/mlx.metallib loads
```

A self-build with the trait finds the bundle beside the built binary and needs nothing more; a copy of the
binary elsewhere needs the library copied beside it as `mlx.metallib`, which the doctor's failure says. A
build without the trait reports `not in this build` and passes. To build with it:

```
xcodebuild -downloadComponent MetalToolchain     # once for each Xcode version; about 870 MB installed
swift build --package-path harness -c release --traits MLX
```

The toolchain belongs to one Xcode build, so an Xcode update needs its own. `xcodebuild -showComponent MetalToolchain`
says whether it is installed; `xcrun -f metal` does not, since it finds Xcode's stub either way.

Preparing an asset: a model directory holding `config.json`, the `*.safetensors`, and the tokenizer files
(`tokenizer.json`, `tokenizer_config.json`). A Hugging Face snapshot works as it is, and the
`mlx-community` quantised repositories are the usual choice. Put the directory, or a link to it, under
`<home>/models/mlx` (`config.json` `mlx.modelsDirectory`), or name it by path, or have wisp fetch one from
Hugging Face:

```
wisp models pull mlx-community/Qwen3-1.7B-4bit
```

Any organisation's repository can be pulled. A publisher in `mlx.trustedPublishers` (by default
`["mlx-community"]`, and `mlx-community` always) is pulled as above. Any other is put to you first, naming the
publisher, the repository, its licence, and the download, refused unless you answer to pull it once or to trust
the publisher from now on, which adds it to `mlx.trustedPublishers`; `--trust-publisher` skips that question once
([wisp.md](wisp.md), "`wisp models pull`"; [trust.md](trust.md), "When you are asked"). Every check below applies to every
publisher alike.

The pull keeps the model in the Hugging Face cache, in `huggingface_hub`'s own layout, so a model Hugging
Face's tools fetched is reused and one wisp fetches is theirs too; `<home>/models/mlx/<name>` becomes a link
to the cache's snapshot. The cache is where `huggingface_hub` puts it: `HF_HUB_CACHE`, else
`HUGGINGFACE_HUB_CACHE`, else `$HF_HOME/hub`, else `$XDG_CACHE_HOME/huggingface/hub`, else
`~/.cache/huggingface/hub`.

```
~/.cache/huggingface/hub/models--mlx-community--Qwen3-1.7B-4bit/
  blobs/<sha256 of each weights file, git blob id of each other file>
  snapshots/<commit>/config.json -> ../../blobs/<id>      (one relative link per file)
  refs/main                                               (the commit)
~/.wisp/models/mlx/Qwen3-1.7B-4bit -> <cache>/models--mlx-community--Qwen3-1.7B-4bit/snapshots/<commit>
```

The pull lists the repository at the commit `main` is at, checks each file against the cache (there, the
listed size, and its content: each weights file's SHA-256, which reads it, and each other file's git blob id, the
name its blob takes), and says per file whether it is already in the
Hugging Face cache or to fetch. It asks before it downloads anything; when every file is already in the cache it
asks nothing and only links. It runs only from a terminal or, as `/models pull`, in chat (ADR 0059), and the default command policy refuses it to the
model. It fetches one repository, both parts of whose name are names Hugging Face accepts (no `/`, no leading
dot, no `--` or `..`), and only the top-level files a model directory needs (`json`, `safetensors`, `jinja`,
`txt`, `model`, `tiktoken`) with plain names (letters, digits, `.`, `_`, `-`, no leading dot), checks each fetched file's size and content (each
weights file's SHA-256, each other file's git blob id) against the listing, and refuses before any download when the disk lacks what it will download
plus 1 GiB. A file downloads into `blobs/<id>.incomplete` under `huggingface_hub`'s lock for it; another
program holding the lock refuses the pull. An interrupted pull keeps the files it finished and the part of the
one it was fetching; the next run fetches the rest, resuming that part with an HTTP range request (`Range:
bytes=<offset>-`), taking the answer only when its `Content-Range` starts at that offset (an answer from anywhere
else starts the file again), and checking the whole file, so a part that does not continue into the listed SHA-256 is refused
and fetched whole next time. A server that ignores the range answers with the whole file, which is fetched from the
start, and the pull says so. A real directory at `<home>/models/mlx/<name>` seeds the cache: each of its files whose
size and content (SHA-256 for weights, git blob id for the rest) match the listing is copied into `blobs/` (with `copyfile`'s clone, so on APFS it
takes no space until one copy changes) instead of being fetched.

At `<home>/models/mlx/<name>`: nothing, or a link to an older snapshot of the same repository, becomes the link;
a link to another publisher's model of that name refuses the pull, as anything else there does. A real
directory, such as a copy fetched before the pull used the cache, stays unless you answer yes to a second
question, asked once the snapshot is complete and checked; yes moves it to the Trash and links in its place.
Anything else there refuses the pull. The model is then `mlx:<name>`; `wisp models enable` checks its
capabilities and records them, or you declare them. Each pull is audited as `model.publisher`, the publisher's
decision, and `model.pull` ([logging.md](logging.md)). `wisp models` lists the complete
`mlx-community` snapshots in the cache that nothing links yet, `WHERE` `HF cache, not linked` and `ENABLED` `no`;
`wisp models enable mlx:<name>` (or the pull) links one without downloading
([ADR 0056](decisions/0056-models-enabled-and-disabled.md)).

wisp follows a linked model to its real directory when it resolves it, for the window, the weights' size, and
loading. The pull uses Hugging Face's model information (`/api/models/<repo>/revision/main`), its tree
listing at that commit, and `resolve/<commit>/<file>` downloads, tested against a repository served from memory
and a temporary cache; it has not yet been run against the Hub ([ADR 0052](decisions/0052-mlx-on-a-par-with-ollama.md)
lists what is unverified; the range request and the seeding were built the same way, refined 2026-10-09).

Capabilities come from `config.json`, because MLX never infers them, and are recorded there only once verified;
an undeclared model runs text-only conversations. wisp verifies them itself when you enable a model that declares
none, and again with `wisp models check mlx:<name>`: it loads the model and asks three short questions, each once,
greedily, within a time limit (a plain reply, a call of one trivial tool with a given word, a two-field schema
reply), and records the capabilities that pass, `toolCalling` and `guidedGeneration`, with the day, under
`verified` ([wisp.md](wisp.md#wisp-models-check-name),
[ADR 0056](decisions/0056-models-enabled-and-disabled.md), refined 2026-10-04). A model that cannot give the plain
reply has nothing recorded and enabling it is refused; one that replies but calls no tool is enabled for use with
tools off only. `reasoning` and `vision` are not checked; declare them yourself, only what you have
verified. A capability you declared by hand is kept when a check fails it, with a note. On this Mac on 2026-10-04,
enabling `mlx:Qwen3-1.7B-4bit` passed all three in 4.1 s, 2.3 s of it the first question with the weights loading.

```json
{
  "model": "mlx:Qwen3-1.7B-4bit",
  "mlx": {
    "modelsDirectory": "~/.wisp/models/mlx",
    "models": { "Qwen3-1.7B-4bit": { "capabilities": ["toolCalling", "reasoning"] } }
  }
}
```

Accepted capability names: `toolCalling`, `guidedGeneration`, `reasoning`, `vision`; another spelling is
refused at resolve. `wisp models` lists the directories that resolve, with architecture and quantisation
(`FORMAT`), the weights' size, the window, where the model lives, and the declared capabilities; `--all` shows the
others with the reason, including every MLX model in a build without the trait.

### What runs the model

Since 0.19.0 wisp's own executor runs `mlx:` models ([ADR 0052](decisions/0052-mlx-on-a-par-with-ollama.md)),
which brings them level with Ollama's:

| | wisp's executor (`mlx.executor: "wisp"`, the default) | The bridge (`mlx.executor: "bridge"`) |
| --- | --- | --- |
| The window | Sized from `config.json` and memory, or `mlx.contextLength`; a prompt that does not fit is refused as an overflow, which wisp condenses and retries | The same window, for condensing; not enforced |
| Token counts | Exact, from the model's chat template and tokenizer, without loading the weights | The same |
| Usage | Input (with the reused prefix as cached tokens) and output tokens per request, as Ollama's executor reports them | Not reported to wisp |
| The processed prompt | A thread's last prompt kept and reused (below) | Every request processed from the first token |
| Text, tool calls, schema replies | Yes: tool calls parsed in the model's own format, schema replies through the same xgrammar loop the bridge uses | Yes |
| Thinking | As `mlx.think` says; unset, asked for when `reasoning` is declared and otherwise the template's default (Qwen3 thinks), as Ollama does; a schema reply thinks before its constraint starts; split from the reply by the chat template's tags, shown, counted, and never sent back (below) | Asked for only when `reasoning` is declared, plus a think-then-call phase for reasoning models with tools |
| Images | No: `vision` is not offered | When `vision` is declared |

The bridge is mlx-swift-lm's `MLXLanguageModel`, which ran every MLX model before 0.19.0. It stays for vision
models and as the fallback until 0.20.0 has measured wisp's executor against it.

**Thinking.** A reasoning model's thinking is shown as Ollama's is ([ADR 0053](decisions/0053-the-models-thinking-shown.md),
refined 2026-10-06): wisp reads the thinking block's tags from the model's chat template (the first tag with
`think` in its name whose closing tag the template also holds, `<think>` and `</think>` for Qwen3), splits each
reply's text by them as it streams, a tag split across chunks held until it is whole and the template's newlines
around it dropped, and sends the thinking to the framework as reasoning. Chat says `thinking` while it lasts and
shows `∴ thought for 2.0 s, 181 tokens`, `/inspect thinking` lists it, usage counts it (one token a streamed
chunk, within the tokens generated), it is audited as `model.reasoning`, and no later request carries it. A
template that opens the block itself in the generation prompt is seen from the rendered prompt's end, so the
reply is thinking from its first token; thinking that is never closed stays thinking; a tool call ends it; once the
block has closed, the rest is the reply, so a tag the reply itself writes later is text, not thinking. A
model whose template has no such tags has its text left as it is.

Whether the model thinks is the template's `enable_thinking`: `mlx.models.<name>.think` sets it for one model and
`mlx.think` (`true` or `false`) for every MLX model whose template takes the flag (Qwen3's does; a template without it
ignores it), and wisp's own calls ask for no thinking ("Thinking, per model and per call", above); unset, it is `true` when
`reasoning` is declared and otherwise not set at all, so the template's own default holds, as an unset
`ollama.think` leaves a model to Ollama. Qwen3's template thinks by default. Until 2026-10-06 an undeclared model
was told not to think, which cost Qwen3 its multi-step tool calls and its drafts against the same model on
Ollama (below, "Against Ollama"). A schema reply on a model that thinks thinks first, where thinking is kept (a
change draft, or a conversation that chose it; wisp's other schema replies ask for none since 2026-10-11), as Ollama lets a model think
before it applies a `format`: it generates freely until the thinking block closes (half the reply's budget at
most; a block cut off is closed with the template's tag), streamed as thinking, and the schema's constraint then
starts from the prompt and what it thought, its limit what is left of the budget after the thinking and any closing
tag wisp added; a model that begins its reply without thinking is constrained from the
prompt. This applies to wisp's executor; the bridge decides for itself (it turns thinking off unless `reasoning`
is declared).
Measured on this Mac on 2026-10-06 with `mlx:Qwen3-1.7B-4bit`, undeclared, and `mlx.think: true`: "Is 51 prime? One
word." thought for 2.0 s and 181 tokens, then replied `No.`, the thinking folded under the `∴` line and none of it
in the reply; with `mlx.think: false` it replied `51 is not prime.` in 1.0 s with 6 tokens and no thinking.

**Against Ollama.** On 2026-10-06 the same Qwen3-1.7B weights scored far lower through wisp's executor than through
Ollama on the tool loop and on drafts (`edit_file` 2/30 against 20/30) because an undeclared model was told not to
think; leaving it to the template, MLX scored 13/30 against Ollama's 15/30 in one run, about 14 s a case. Without
thinking, the MLX 4-bit conversion of this model does not make its second call even on Ollama's exact prompt, where
Ollama's own quantisation does; `mlx-community/Qwen3-4B-4bit` does. The numbers are in
[measurements.md](measurements.md) and the probes in [ADR 0052](decisions/0052-mlx-on-a-par-with-ollama.md), refined
2026-10-06.

**The window.** An MLX directory's `config.json` gives the shape ADR 0043's rule needs: `max_position_embeddings`,
`num_hidden_layers`, `num_key_value_heads` (else `num_attention_heads`), and `head_dim` (else `hidden_size` ÷
`num_attention_heads`), read from `text_config` first in a multimodal model. A hybrid model's recurrent layers
are counted as for Ollama, from the fields mlx-swift-lm reads: with `full_attention_interval` (Qwen3.5,
Qwen3-Next) only every interval's last layer has a cache and the rest a state sized from the `linear_*` fields;
with the `mamba_*` fields (Falcon-H1) every layer has both, so the cache is counted as before and the Mamba-2
state (134 MiB for the 7B models) is a fixed cost. With the weights' size (the
`*.safetensors` files) and the Mac's memory now, wisp chooses the largest multiple of 4,096 that fits half the
available memory and three quarters of the installed, capped at the model's maximum and never below 8,192;
weights this process already holds count as available. `mlx.contextLength` sets the window for every MLX model
instead, and `mlx.models.<name>.contextLength` one model's, ahead of it. `model.resolved` and `wisp doctor` give the window and why, in the form `<window> of <maximum>: <needed> of a
<budget> budget`, as for Ollama; a directory whose `config.json` has no shape gets 8,192 with a reason saying so.

**The processed prompt.** wisp composes every request afresh ([ADR 0045](decisions/0045-layered-context.md)), so
consecutive requests of a thread share a long prefix: the instructions, the earlier block, and the turns before
the newest. wisp keeps the key-value cache of each thread's last prompt and, for the next request, processes only
what follows the longest prefix the two renderings share, trimming the cache back when a condensation or a
reference changed something earlier. One copy of the weights serves every thread on a model, one request at a
time; the threads' caches together hold at most one window, and the least recently used goes first. A schema
reply runs on a cache of its own. How much this saves has not been measured yet; 0.20.0 measures it.

**Tool calls.** mlx-swift-lm parses calls in the format the model's architecture or chat template names, the
`<tool_call>{"name": …, "arguments": {…}}</tool_call>` JSON form when neither names one, and only for the tools the
request offers. wisp's executor adds two things for formats a template states and mlx-swift-lm does not handle
(ADR 0052, refined 2026-10-05):

- **A JSON array in one frame.** When a reply has no call mlx-swift-lm recognised, a `<tool_call>` frame it
  rejected as malformed is read as `[{"name": …, "arguments": {…}}, …]`, the form Falcon-H1-Tiny-Tool-Calling's
  template asks for. Strictly: exactly one frame rejected as malformed in the reply, seen whole (two, or one cut
  short, are not read), a non-empty array, each element exactly `name`, a tool the
  request offers, and `arguments`, an object; anything else stays text.
- **ChatML's end of turn.** When the chat template uses `<|im_end|>` and the tokenizer has it as one token,
  generation stops there, as mlx-swift-lm does for the ChatML models in its own registry. A checkpoint whose
  `generation_config.json` lists only `<|end_of_text|>` (Falcon-H1-Tiny-Tool-Calling) otherwise ran on to the
  token limit, writing tool results and further turns, and a call in a turn it wrote for the user was parsed as
  its own.

What the Falcon-H1 models wrote for the capability check's tool question on 2026-10-05, through the executor,
greedy:

| Model | Reply | Check |
| --- | --- | --- |
| `Falcon-H1R-7B-4bit` | A call mlx-swift-lm parses: its template asks for the JSON form and names `tool_call.name`, from which mlx-swift-lm infers it (the reply itself was not captured) | passes, in 8.2 s |
| `Falcon-H1-7B-Instruct-4bit` | A sentence, then `</tool_call>` where `<tool_call>` belongs, a Python literal (`{'arguments': {'word': 'heron'}, 'name': 'run_function'}`, the quoting its template's example uses), and a tool name the request does not offer (`run`, `run_action`, `run_function` across variants of the prompt) | fails: no call to parse. Its template also leaves the system turn without `<|im_end|>`; closing it did not change the reply |
| `Falcon-H1-Tiny-Tool-Calling-90M-bf16` | `<tool_call>\n[{"name": "record_word", "arguments": {}}\n</tool_call>`: an array that never closes, with no argument | fails: malformed. With the tool's schema less the framework's `x-order` and `title` keys it wrote a well-formed array with `heron`, which the array reading above takes; a 90M model's reply turns on such details |

Verified on 2026-09-20 with `mlx-community/Qwen3-1.7B-4bit` (a Hugging Face cache snapshot, 938 MB)
on an M4 Max, through the CLI built with `--traits MLX`: undeclared, a text-only reply in 2.5 s
including the weight load; declared `toolCalling`, the `current_date` loop ran 3 of 3 attempts, about
4 s each, with the right arguments; undeclared with tools requested, refused before generation with the
hint. The live test runs with `scripts/check mlx-live <model directory>`, which builds with the trait in its
own scratch path and copies the library beside the test bundle's binary, where MLX looks under `swift
test`, removing the copies before it builds and when it ends, since an unsigned copy stops the next build
signing the bundle; on 2026-10-03 it passed with the same model, a text reply in 1.7 s and the tool loop 3 of 3. Those runs
were through the bridge. On 2026-10-04 the live test passed on wisp's executor with
`mlx-community/Qwen3-1.7B-4bit`, fetched with `wisp models pull`, all five tests: the window 40,960 tokens
(the model's maximum, 5.8 GiB of a 13.2 GiB budget), 18 tokens counted with the model's tokenizer before the
first request, the first request 27 input tokens in 0.98 s and the second 43 with 23 of them reused in
0.087 s, and a text conversation then the tool loop. One run on one Mac: 0.20.0 measures it properly.

Errors: `this build has no MLX support` when the trait is off; `no MLX model at <path> (no config.json);
models under <dir>: …` when the name points nowhere; `unknown capability '<x>'` for a bad declaration; MLX's
own message when weights fail to load; an overflow (`the prompt is N tokens; the window is M`) that wisp
condenses and retries. The tokenizer loads when wisp first counts and the weights on the first request, so the
first reply is slow.

## Deferred candidates

Recorded, not implemented: ONNX Runtime; PyTorch and Hugging Face Transformers; vLLM. vLLM serves an
OpenAI-compatible HTTP API, so the shared executor that serves llama.cpp and LM Studio
([ADR 0058](decisions/0058-a-shared-http-executor.md)) is most of what it needs: a dialect value. Embeddings, reranking, and other
non-conversational models need task-specific interfaces rather than a `LanguageModel`, and are a
separate design.
