# basalt-podman: connecting coding agents

How to point a coding agent at the Basalt service that [README.md](README.md) installs. Each section links to the
agent's own installation guide and gives the configuration only.

| Agent | Tested with | Reaches Basalt through | Its configuration |
| --- | --- | --- | --- |
| [Claude Code](#claude-code) | 2.1.352 | the Anthropic Messages API | `settings.json` in a config folder of its own |
| [Codex](#codex) | 0.179.0 | the OpenAI Responses API | `~/.codex/basalt.config.toml` |
| [Gemini CLI](#gemini-cli) | 0.74.1 | a LiteLLM proxy on the agent's machine (Gemini CLI speaks Google's protocol only) | `~/.gemini/settings.json` and the proxy's config |
| [DeepSeek Harness](#deepseek-harness) | 0.3.0-rc.4 | the OpenAI Chat Completions API | `~/.dsh/cordis.patch.yml` |
| [OpenCode](#opencode) | 2.6.3 and 1.19.6 | the OpenAI Chat Completions API | `~/.config/opencode/opencode.json` |
| [pi](#pi) | 1.10.0 | the OpenAI Chat Completions API | `~/.pi/agent/models.json` |

Tested means two things, both on 18 December 2026, with the agent in the version named and the configuration shown
here, against Basalt 0.8.0 serving Qwen4-35B-A3B (NVFP4):

- on a server with a context of 524,288 tokens, a task that made the agent call its file-reading tool;
- on a server as `get.sh` installs it, with 65,536 tokens, the same task, a task that reads three files of 9,900
  tokens each, and sessions that read seven of them, which is more than the context holds:
  [what each agent did](#on-the-installers-context-of-65536-tokens).

## What every agent needs

Four facts about the server, which `/health` and the key file give:

```sh
curl -s http://<address>:8080/health
# {"status": "ok", "max_context": 65536, "model": "qwen4", ..., "api_key": true, "loaded": true, ...}
```

- **The address**: `http://<address>:8080`, with `127.0.0.1` on the server itself. OpenAI-style agents take it with
  `/v1` at the end; Claude Code takes it without.
- **The API key**: the first line of `~/.config/basalt/api-key` on the server.
- **The model's name**: `qwen4`, the `model` of `/health` (the `alias` in `basalt_config.json`).
- **The context**: the `max_context` of `/health`, in tokens: 65,536 as the installer sets it up.

### The key

The configurations below read the key from `~/.config/basalt/api-key` where the agent can read a file, and from the
environment variable `BASALT_API_KEY` where it cannot. For those, set the variable where your shell starts
(`~/.bashrc`, `~/.profile`):

```sh
export BASALT_API_KEY="$(head -1 ~/.config/basalt/api-key)"
```

Every program started from that shell then has the key in its environment. To give it to the agent alone, put it in
front of the command instead: `BASALT_API_KEY="$(head -1 ~/.config/basalt/api-key)" codex --profile basalt`. Where the
file is missing the variable is empty, and the server answers 401.

An agent on another machine needs the key there: copy the file to the same path on that machine and make it private
(`chmod 600`). The API is plain HTTP, so the key and every prompt cross the network unencrypted
([SECURITY.md](SECURITY.md#the-api)).

### The context

An agent does not ask the server how long its context is: every configuration below carries the number, and it has to
be the server's `max_context`. An agent that believes in a longer context does not shorten the conversation in time,
and Basalt then refuses the request (`request exceeds the context window`).

65,536 tokens are enough to work with ([the tests](#on-the-installers-context-of-65536-tokens)), and not much: before
your first word an agent sends its own instructions and the descriptions of its tools. Measured in the tests above, in
tokens: Claude Code 19,400, Codex 9,000, Gemini CLI 8,300, OpenCode 6,400 (7,300 for OpenCode 1), DeepSeek Harness
6,000, pi 1,400; MCP servers, skills and project instructions add to that. Where the card has the memory, raise
`max-context` in `basalt_config.json`
([what each model takes](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md)), restart the service,
and write the new number into the agent's configuration.

### `fit-max-tokens`

With every request an agent asks for room to answer, and asks for a lot: Claude Code for 32,000 tokens unless told
otherwise. Basalt refuses a request whose prompt and that allowance together do not fit the context (HTTP 400,
`prompt (N tokens) + max tokens (M) exceeds the context`), where other servers shorten the allowance. On a context of
65,536 tokens that comes early: in the tests a prompt of 39,600 tokens with an allowance of 32,000 was refused.

An agent that knows the context keeps most of its requests inside it, so what the setting catches is the edge: one of
Claude Code's requests in the tests was 100 tokens over. It also catches every client that sends its usual allowance
without knowing the context.

`"fit-max-tokens": true` in the model's entry makes Basalt shorten the allowance to the room left. `get.sh` writes it
into a new `basalt_config.json`. Where yours does not have it (an earlier install, or a config you wrote), add it and
restart the service:

```json
"models": [{ "model": "Qwen4-35B-A3B-NVFP4.basalt", "alias": "qwen4", "gpu": "0", "max-context": 65536, "kv": "nvfp4",
             "fit-max-tokens": true }],
```

```sh
systemctl --user restart basalt
```

### Images

An agent sends images as well as text: a screenshot from its browser tool (Playwright, for example), or a picture file
it opens. Basalt reads them where the model's entry in `basalt_config.json` has `"vision": "dynamic"`, and `/health`
then says `"images": true`. Without the setting it refuses the request (HTTP 400, `this server was started without
image input (--vision), so it cannot read images`). The image stays in the conversation, so the server refuses every
later request of that session too.

`get.sh` writes the setting into a new `basalt_config.json` when the model file has an image encoder. Where yours does
not have it (an earlier install, or a config you wrote), add it and restart the service:

```json
"models": [{ "model": "Qwen4-35B-A3B-NVFP4.basalt", "alias": "qwen4", "gpu": "0", "max-context": 65536, "kv": "nvfp4",
             "fit-max-tokens": true, "vision": "dynamic" }],
```

```sh
systemctl --user restart basalt
```

- **Memory**: `dynamic` holds no GPU memory between images. While it reads one, it borrows some of what the model holds
  on the card
  ([Basalt's description](https://github.com/jesdga95/basalt/blob/main/docs/running.md#vision---vision)).
- **Models**: the row "Images" of
  [Basalt's table of models](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md) says which ones read
  images. With a model file that has no image encoder, the server does not start while the setting is there (`this
  model file has no vision projector (vision/mmproj); drop --vision`).
- **Context**: an image takes tokens according to its size. Measured with Qwen4: 880 for 1280 x 720 pixels, 2,040 for
  1920 x 1080, 7,500 for a page of 1920 x 4000. On a context of 65,536 tokens, keep the browser window small and avoid
  screenshots of whole pages.
- **Limits**: an image may have up to 32 MiB and 64 megapixels. Video is off ([why](SECURITY.md#the-image)).
- **Saved conversations**: Basalt keeps long conversations on disk for the settings they were made with. After you add
  or remove `vision`, it reads each of them once more from the beginning.

The agent has to know as well that the model reads images. Claude Code, Codex and Gemini CLI send them without a
setting. DeepSeek Harness, OpenCode and pi send them only when the model's entry in their own configuration says so, as
the ones below do; for a server without image input, take `image` out of those entries. Tested on 26 December 2026
against Basalt 0.11.0: each agent, in the version named above (Claude Code in 2.1.358), opened a screenshot and named
the code printed in it; Claude Code also took one itself, with Playwright.

### The reasoning effort

Keep it fixed within a long conversation. Qwen4 states the effort in the first system turn, so a change makes the
server read the whole context again.

### On the installer's context of 65,536 tokens

What each agent did on a server installed by `get.sh` with its defaults, given seven files of 9,900 tokens each to
read and name the marker word of, 69,000 tokens in all:

| Agent | All seven in one task | One file a turn, eight turns |
| --- | --- | --- |
| Claude Code | completed, compacting on the way | completed |
| Codex | completed: it read the first file, then only the first line of the others | completed, reading the first line of each |
| Gemini CLI | failed: it asked for all seven at once, 78,000 tokens in one step | completed, compressing at 48,000 tokens |
| DeepSeek Harness | completed: one request was refused, then it compacted; with its compaction row, none was refused | not run |
| OpenCode 2 | completed, compacting on the way | completed, compacting on the way |
| pi | failed: it asked for all seven at once, 69,000 tokens in one step | completed, compacting on the way |

Every agent that completed named all seven markers at the end. Without `CLAUDE_CODE_MAX_OUTPUT_TOKENS`, Claude Code
failed the one-task run with `Prompt is too long`.

## Claude Code

Installation: [code.claude.com/docs/en/setup](https://code.claude.com/docs/en/setup).

Give Claude Code a config folder of its own for Basalt, which keeps this setup apart from `~/.claude` and its
Anthropic login, and start it with `CLAUDE_CONFIG_DIR` pointing there:

```sh
mkdir -p ~/.claude-basalt
$EDITOR ~/.claude-basalt/settings.json
CLAUDE_CONFIG_DIR=~/.claude-basalt claude
```

```json
{
  "apiKeyHelper": "head -1 ~/.config/basalt/api-key",
  "env": {
    "ANTHROPIC_BASE_URL": "http://<address>:8080",
    "ANTHROPIC_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "qwen4",
    "CLAUDE_CODE_SUBAGENT_MODEL": "qwen4",
    "CLAUDE_CODE_MAX_CONTEXT_TOKENS": "65536",
    "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "8192",
    "API_TIMEOUT_MS": "3600000",
    "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"
  }
}
```

- `ANTHROPIC_BASE_URL` carries no `/v1`: Claude Code adds `/v1/messages` itself.
- `apiKeyHelper` is a command that prints the key. The other way is `"ANTHROPIC_AUTH_TOKEN": "<the key>"` in the `env`
  block; make `settings.json` private then (`chmod 600`). A server installed with `--no-api-key` still needs that
  line, with any value: Claude Code takes a base URL alone as no credential and asks you to log in. Basalt then
  checks the `Host` header instead, so reach it by IP address or install with `--allowed-host` for the names clients
  use.
- The model names: map every tier (main, haiku for Claude Code's background calls, sonnet, opus, subagents) to
  `qwen4`. With one model loaded Basalt answers under any name, but Claude Code applies behaviour of its own to
  `claude-*` names, and `CLAUDE_CODE_MAX_CONTEXT_TOKENS` applies to names it does not know.
- `CLAUDE_CODE_MAX_CONTEXT_TOKENS` is the server's `max_context`. On a context of 100,000 tokens or more, add
  `CLAUDE_CODE_AUTO_COMPACT_WINDOW` a little below it (`"480000"` for a context of 524,288): it sets where Claude Code
  compacts the conversation. Its smallest value is 100,000, so leave it out on a shorter context.
- `CLAUDE_CODE_MAX_OUTPUT_TOKENS` is the room Claude Code asks for with every request, and it sets that much of the
  context aside: 32,000 tokens unless told otherwise. On a context of 65,536 that leaves 33,500 for the conversation,
  19,400 of them taken by Claude Code's own instructions, and a session soon ends with `Prompt is too long`. With
  `8192`, 57,000 are left, and Claude Code compacts the conversation in time. On a context of 200,000 tokens or more
  the line can go.
- `API_TIMEOUT_MS` leaves time for a long prompt to be read. `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1` keeps Claude
  Code's pre-release request fields away from Basalt, and `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` keeps Claude
  Code off Anthropic's own endpoints.

To check: `CLAUDE_CONFIG_DIR=~/.claude-basalt claude -p "Reply with the word ready."`

## Codex

Installation: [learn.chatgpt.com/docs/codex/cli](https://learn.chatgpt.com/docs/codex/cli).

A profile keeps Basalt apart from your OpenAI setup: Codex 0.134 and later reads `~/.codex/<name>.config.toml` on
top of `config.toml` when started with `--profile <name>`. Write `~/.codex/basalt.config.toml`:

```toml
model = "qwen4"
model_provider = "basalt"
model_context_window = 65536
web_search = "disabled"

[model_providers.basalt]
name = "Basalt"
base_url = "http://<address>:8080/v1"
env_key = "BASALT_API_KEY"
wire_api = "responses"
```

```sh
codex --profile basalt
```

- `env_key` names the variable that holds the key ([the key](#the-key)); `codex login` is not needed.
- `wire_api`: Codex speaks the Responses API only (the Chat Completions option went with 0.95), and Basalt serves it.
- `model_context_window` is the server's `max_context`. Codex does not know `qwen4`, says so at every start (`Model
  metadata for qwen4 not found`), and would otherwise assume 272,000 tokens.
- `web_search` is a tool OpenAI's servers run; Basalt has none.
- `model_reasoning_effort = "high"` among the top lines asks the model to think at that level; without it Codex names
  none for a model it does not know.
- To use Basalt without `--profile`, put the same lines into `~/.codex/config.toml`, the first four above every
  `[table]`.

To check: `codex exec --profile basalt --skip-git-repo-check "Reply with the word ready."`

## Gemini CLI

Installation: [geminicli.com/docs/get-started/installation](https://geminicli.com/docs/get-started/installation/).
Read the status note at the top of [its README](https://github.com/google-gemini/gemini-cli#readme) first: since June
2026 Google maintains Gemini CLI for its enterprise Code Assist licences and sends everyone else to its Antigravity
CLI.

Gemini CLI speaks Google's Gemini protocol and nothing else, and Basalt does not serve that. It works through a
translating proxy on the agent's machine: [LiteLLM](https://docs.litellm.ai/docs/proxy/quick_start), which takes
Gemini CLI's requests and sends them to Basalt as OpenAI ones (tested with LiteLLM 1.114.1;
[LiteLLM's own guide](https://docs.litellm.ai/docs/tutorials/litellm_gemini_cli)).

The proxy's config, `litellm-basalt.yaml`:

```yaml
model_list:
  - model_name: "*"
    litellm_params:
      model: openai/qwen4
      api_base: http://<address>:8080/v1
      api_key: os.environ/BASALT_API_KEY
litellm_settings:
  drop_params: true
```

The proxy reads Basalt's key from `BASALT_API_KEY` ([the key](#the-key)), which therefore has to be set in the shell
that starts it, and it wants a key of its own, which Gemini CLI then sends. Choose one, and start the proxy:

```sh
export BASALT_API_KEY="$(head -1 ~/.config/basalt/api-key)"
export LITELLM_MASTER_KEY=sk-<anything of your own>
litellm --config litellm-basalt.yaml --host 127.0.0.1 --port 4000
```

Gemini CLI's side is `~/.gemini/settings.json` and two variables:

```json
{
  "security": { "auth": { "selectedType": "gemini-api-key" } },
  "privacy": { "usageStatisticsEnabled": false },
  "model": { "compressionThreshold": 0.04 }
}
```

```sh
export GOOGLE_GEMINI_BASE_URL=http://localhost:4000
export GEMINI_API_KEY="$LITELLM_MASTER_KEY"
gemini
```

- `model_name: "*"`: Gemini CLI asks for several Gemini models in one session (a pro, a flash and a flash-lite one),
  and every name goes to `qwen4`.
- `selectedType` keeps Gemini CLI from asking for a Google login.
- The context: Gemini CLI assumes 1,048,576 tokens and has no setting for it. `compressionThreshold` is the part of
  that figure at which it compresses the conversation. To have it compress when two thirds of Basalt's context are
  used, set `0.65 × max_context ÷ 1,048,576`: `0.04` for a context of 65,536, `0.32` for 524,288. It compresses
  between your turns, not inside one: a single turn that reads more than the context holds ends with an error.
- `google_web_search` and `web_fetch` are run by Google's API and do not work through the proxy.

To check, with the proxy running: `gemini -p "Reply with the word ready."`

## DeepSeek Harness

Installation: [github.com/deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness#run). It is a
developer preview, and its configuration format may change between releases.

Providers for every profile go into the home patch, `~/.dsh/cordis.patch.yml`
([its provider guide](https://deepseek-harness.github.io/deepseek-harness/en/guide/providers)):

```yaml
- insert:
    - id: llm-pi-ai-basalt
      name: '@deepseek-ai/dsh-llm-pi-ai/provider'
      config:
        provider: basalt
        displayName: Basalt
        apiKeyEnv: BASALT_API_KEY
        api: openai-completions
        baseURL: http://<address>:8080/v1
        models:
          - id: qwen4
            contextWindow: 65536
            maxTokens: 16384
            input: [text, image]
- id: agent-default-model
  config:
    provider: basalt
    model: qwen4
```

- `apiKeyEnv` names the variable that holds the key ([the key](#the-key)), never the key itself.
- `input` says that the model reads [images](#images); without the line the harness sends it none.
- The second row makes `qwen4` the model of new sessions. The model picker of the web UI changes it as well.
- The same provider can be made in the web UI instead: Settings → Models → Add model provider → Custom model API,
  with the protocol OpenAI Chat Completions.
- The context: on 65,536 tokens the harness does not compact ahead of time. It starts compacting 65,536 tokens before
  the context is full, counted on top of the room for the answer, and a context that small leaves nothing for that.
  It gets through all the same: when Basalt refuses a request for want of room, the harness compacts and sends it
  again. A server context of 131,072 tokens or more (`max-context` in `basalt_config.json`, then `contextWindow`
  here) lets it compact in time. For the `headless` profile, a row in the same file sets a smaller reserve, and with
  it the harness compacted in time in the tests; the web UI's agents carry compaction settings of their own, which
  this row does not reach:

  ```yaml
  - id: compaction-basic
    config:
      modelPolicies:
        - provider: basalt
          model: qwen4
          headroomTokens: 8192
  ```

To check: `dsh --profile headless "Reply with the word ready."`, and `dsh --profile web --dump-config` prints the
configuration as the harness composes it, the two rows included.

## OpenCode

Installation: [opencode.ai/docs](https://opencode.ai/docs) (OpenCode 2, the package `@opencode/cli`);
[opencode.ai/v1/docs](https://opencode.ai/v1/docs) for OpenCode 1 (`opencode-ai`).

OpenCode 2, in `~/.config/opencode/opencode.json`:

```json
{
  "$schema": "https://opencode.ai/config.json",
  "model": "basalt/qwen4",
  "providers": {
    "basalt": {
      "name": "Basalt",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "http://<address>:8080/v1",
        "apiKey": "{file:~/.config/basalt/api-key}"
      },
      "models": {
        "qwen4": {
          "name": "Qwen4-35B-A3B",
          "capabilities": { "tools": true, "input": ["text", "image"], "output": ["text"] },
          "limit": { "context": 65536, "output": 16384 }
        }
      }
    }
  },
  "agents": { "title": { "model": "basalt/qwen4" } }
}
```

OpenCode 1 reads the same file in its older form (OpenCode 2 reads this form too):

```json
{
  "$schema": "https://opencode.ai/config.json",
  "model": "basalt/qwen4",
  "small_model": "basalt/qwen4",
  "provider": {
    "basalt": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Basalt",
      "options": {
        "baseURL": "http://<address>:8080/v1",
        "apiKey": "{file:~/.config/basalt/api-key}"
      },
      "models": {
        "qwen4": {
          "name": "Qwen4-35B-A3B",
          "modalities": { "input": ["text", "image"], "output": ["text"] },
          "limit": { "context": 65536, "output": 16384 }
        }
      }
    }
  }
}
```

- `{file:...}` reads the key from the file. `{env:BASALT_API_KEY}` works as well, but OpenCode 2 runs a background
  service that does not see what a shell exported after the service started.
- `limit.context` is the server's `max_context`, and it has to be there: OpenCode 2 assumes 200,000 tokens for a
  model it does not know, and OpenCode 1 does not compact at all without it.
- `capabilities.input` (`modalities.input` in OpenCode 1) says that the model reads [images](#images). OpenCode 1 sends
  it none without the line.
- `agents.title.model` (`small_model` in OpenCode 1) keeps the call that names a session on Basalt.
- `model` makes `basalt/qwen4` the model OpenCode starts with.

To check: `opencode run "Reply with the word ready."`

## pi

Installation: [docs.pi.dev/latest/quickstart](https://docs.pi.dev/latest/quickstart) (the package is
`@earendil-works/pi-coding-agent` now; `@mariozechner/pi-coding-agent` is its old name).

The provider goes into `~/.pi/agent/models.json` ([pi's guide to it](https://docs.pi.dev/latest/models)):

```json
{
  "providers": {
    "basalt": {
      "baseUrl": "http://<address>:8080/v1",
      "api": "openai-completions",
      "apiKey": "!head -1 ~/.config/basalt/api-key",
      "models": [
        { "id": "qwen4", "name": "Qwen4-35B-A3B", "reasoning": true, "input": ["text", "image"],
          "contextWindow": 65536, "maxTokens": 16384 }
      ]
    }
  }
}
```

and the model pi starts with into `~/.pi/agent/settings.json` (add the two keys to what is there):

```json
{ "defaultProvider": "basalt", "defaultModel": "qwen4" }
```

- `apiKey`: a leading `!` runs the command and takes its output. `"$BASALT_API_KEY"` reads the variable; without the
  `$` pi takes the text itself for the key.
- `contextWindow` is the server's `max_context`: pi assumes 128,000 tokens where it is missing.
- `input` says that the model reads [images](#images); without it pi sends none.
- `"reasoning": true` turns pi's thinking levels on for the model (`--thinking high`, `/thinking`).
- pi compacts between your turns, when fewer than 16,384 tokens of `contextWindow` are free; a single turn that reads
  more than the context holds is refused by the server, and `pi -p` then prints nothing.
- Without the settings file: `pi --provider basalt --model qwen4`.

To check: `pi -p "Reply with the word ready."`

## When it does not work

The server's console shows every request as it ends, with the size of its prompt in tokens (`pp=`):

```sh
journalctl --user -u basalt -f
```

- **HTTP 401**: the key. The `curl` line of [README.md](README.md#use), run on the agent's machine with the address
  and the key the agent has, shows whether it is the key or the agent's configuration.
- **HTTP 400, `prompt (N tokens) + max tokens (M) exceeds the context`**: the server's config lacks
  [`fit-max-tokens`](#fit-max-tokens).
- **HTTP 400, `prompt (N tokens) leaves no room to answer in the context`**: the conversation is longer than the
  server's context. Either the agent's context figure is larger than the server's `max_context` (correct it), or one
  step brought in more than the context holds, several large files read at once for example, which no compaction
  mends: ask for them one at a time, or raise `max-context`.
- **HTTP 400, `this server was started without image input (--vision), so it cannot read images`**: the server's config
  lacks [`vision`](#images). The session works again once the server has it.
- **The agent says that it cannot see an image**, and the server's console shows no refusal: the agent's own
  configuration does not say that the model reads [images](#images).
- **No connection from another machine**: an install with `--publish 127.0.0.1:8080` serves the machine itself
  only, and a firewall on the server keeps the port closed until root opens it
  ([HOSTS.md](HOSTS.md#the-firewall)).
- **Requests are refused on a server without a key**: Basalt then accepts only the host names it knows. Use the IP
  address, or install with `--allowed-host NAME`.
