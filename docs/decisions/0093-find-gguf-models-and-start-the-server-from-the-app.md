# ADR 0093: Find GGUF models on the Mac, and turn on wisp's llama.cpp server from the app

Date: 2026-11-29. Status: proposed 2026-11-29, at the operator's request. Amends
[ADR 0082](0082-a-llama-cpp-server-wisp-starts.md) (decision 2: "wisp does not look for GGUF files anywhere
else") and extends [ADR 0091](0091-wisp-app-window.md) (`Wisp.app`'s window).

## Context

wisp's own llama.cpp server (ADR 0082) is a `llama-server` router over the GGUF files the person links with
`wisp models add`. Turning it on takes two terminal commands: approve a `llama-server` binary by its path and digest,
`wisp config set llamacpp.serverPath PATH`, then `wisp config set llamacpp.server wisp`, which registers its Login
Item. ADR 0082 also chose that wisp looks for GGUF files nowhere but where the person points it.

On 2026-11-29 the operator asked whether the app could offer to start the server and list the relevant models. The
same day they chose:

- **Where to look:** the Hugging Face cache, Ollama's models, and LM Studio's models. A folder of the person's own
  (this Mac's two linked models are in `~/models`) stays added by hand.
- **How to turn the server on:** find `llama-server` in Homebrew's `bin`, show its path and digest in a
  confirmation, and on yes approve it and turn the server on, as the two commands do. **Choose…** picks another
  binary.

Read on this Mac on 2026-11-29:

| Source | Where | Found |
| --- | --- | --- |
| Hugging Face cache | `~/.cache/huggingface/hub/models--*/snapshots/*/` | No GGUF files |
| LM Studio | `~/.lmstudio/models/<publisher>/<repository>/` | The folder, with no GGUF files |
| Ollama | `~/.ollama/models/manifests/registry.ollama.ai/<namespace>/<name>/<tag>`, each a JSON manifest whose `application/vnd.ollama.image.model` layer names a blob, `blobs/sha256-<hex>` | Seven models. Some have more layers than the weights: `gemma4:12b` has a `projector` (vision) and a `draft` layer as well |

An Ollama blob is a GGUF file under a hashed name with no `.gguf`, which `wisp models add` refuses today.

## Decision (proposed)

1. **wisp finds GGUF models in three places, read-only.**
   - **The Hugging Face cache:** `$HF_HUB_CACHE`, else `$HF_HOME/hub`, else `~/.cache/huggingface/hub`, each
     snapshot's `*.gguf`.
   - **LM Studio:** `~/.lmstudio/models`, each `*.gguf` up to three folders down.
   - **Ollama:** `$OLLAMA_MODELS`, else `~/.ollama/models`, each manifest's model layer, offered under the name
     `<name>-<tag>` (`granite4.2-8b`), since a colon cannot name a router model. A model with a projector or draft
     layer is offered with a note that only its weights are used: vision and drafting are lost.
   - In every source, a file whose name starts `mmproj` (a vision projector) is skipped, as is every part of a split
     model but its first.
   - Each model found says its source, name, size, and whether it is already linked, or its name is taken by
     another.
   Nothing is copied, moved, or written by looking. Adding links a found file as `wisp models add` does.
2. **`wisp models add` takes a name.** `--name NAME` names the link; it is needed for a file whose name does not end
   in `.gguf` (an Ollama blob), and the file must still begin with GGUF's magic bytes. `wisp models add --list` lists
   what decision 1 finds, in a terminal, with the command that adds each.
3. **The window's Models tab lists them.** Under the table, **Found on This Mac** lists the models decision 1 finds
   that are not linked, each with its source, size, any note, and **Add**, which links it as `wisp models add` does.
   It is shown under `llamacpp.server wisp`, where linked files are what the server serves.
4. **The window turns the server on and off.** A **llama.cpp Server** section in the Models tab shows whose server
   wisp uses (`llamacpp.server`), the approved `llama-server`, and the Login Item's state.
   - **Turn On…** looks for `llama-server` in `/opt/homebrew/bin` and `/usr/local/bin`, or uses the one already
     approved. A confirmation shows its path, its SHA-256 digest, and that a Login Item will keep the server
     running, with **Choose…** for another binary. On yes, it approves the binary as
     `wisp config set llamacpp.serverPath` does, then sets `llamacpp.server wisp` as that command does, registering
     the Login Item. Each step is audited as the commands audit it, with `source` `finder`.
   - **Turn Off** sets `llamacpp.server off`, which unregisters the Login Item. The approval stays.
   - The approval stays the person's: the window approves only on their word, and the model's policy is unchanged.

## Consequences

- A person with Ollama's models sees them offered for wisp's llama.cpp server, without downloading them again.
- ADR 0082's decision that wisp looks nowhere else for GGUF files is narrowed to these three places. Nothing is read
  until a listing asks.
- An Ollama model linked this way loses what Ollama added around its weights: a vision projector, a draft model,
  and its own template. The router uses the GGUF's embedded chat template.
- The window can start a long-running process kept by a Login Item; it always asks first, naming the binary.
