# agent: AI agent sessions inside Neovim

Runs Claude Code (or any other agent that speaks ACP) from Neovim, without a terminal UI:

- The session is a markdown or org file (see "Formats"). It is read-only in Neovim; the plugin appends to it.
- You type in a small prompt window under the transcript.
- The chat opens in a tab, or in one big float over the editor (`layout = 'float'`), with `:Agent sessions` to switch the session it shows.
- Tool calls are hidden from the transcript. They go to a log buffer and the statusline.
- Questions (permissions, plan approval, the agent's own questions) open as floating pickers.
- `:Agent native` hands the session over to the real CLI (`claude --resume <id>`).

Set up from `nvim/after/plugin/agent.lua`, which also plugs in a Snacks picker for `:Agent resume` and `:Agent sessions` (see "Resuming" below). Chat windows get their own statusline in `nvim/lua/partials/statusline.lua` (`statusline_agent`), built from `require('partials.custom_plugins.agent').statusline_parts()` and `.session_cwd()`.

## Transport: ACP

ACP is the [Agent Client Protocol](https://agentclientprotocol.com): JSON-RPC 2.0 over the agent's stdin/stdout, one JSON message per line. The configured profiles:

| Profile | Command | Notes |
|---|---|---|
| `claude` | `claude-agent-acp` | Global npm package `@agentclientprotocol/claude-agent-acp`. Uses `CLAUDE_CONFIG_DIR=~/.claude` (personal account). |
| `claude-work` | `claude-agent-acp` | Same, with `CLAUDE_CONFIG_DIR=~/.claude-work` (work account). |

Other ACP agents (gemini with `gemini --acp`, opencode with `opencode acp`) can be added as profiles in `config.lua`; there is a commented example. They aren't configured now. Gemini once passed a handshake test; neither was tested with prompts.

Facts about the Claude adapter, checked in the source of `claude-agent-acp` **0.113.0** (`dist/v1/acp-agent.js` and the modules next to it). It bundles Claude Code 2.1.331, about the same version as the native `claude` CLI. The model list and plan features come from that bundled CLI, so an outdated adapter means outdated models: 0.36.1 bundled 2.1.143, which still treated Sonnet 4.6 as the default.

- **Protocol:** we send `protocolVersion = 1`, which gets the adapter's v1 code path. It also has a v2 path (`dist/v2/`) with different update names, such as `user_message`; we don't use it.
- **Config options:** `configOptions` with ids `mode`, `model`, `effort` (category `thought_level`) and `fast` (category `speed`). They are set with `session/set_config_option`.
- **Default model:** the `default` model option ("Default (recommended)") gives the actual model only in its `description`, for example `Opus 5.5`. The model comes from `settings.json` `model` in the profile's `CLAUDE_CONFIG_DIR`. The personal account has none set, so it gets the account default (Opus 5.5). The work account has `"model": "opus"`.
- **Modes:** `default` (named "Manual"), `acceptEdits`, `plan`, `auto` and `bypassPermissions`. The personal account starts in `auto`.
- **Plan approval:** leaving plan mode arrives as `session/request_permission`, usually with `toolCall.rawInput.plan`, sometimes with an empty input (see "Plans").
- **AskUserQuestion:** it is turned off unless the client advertises `clientCapabilities.elicitation.form`. We don't advertise it; our MCP tool `ask_user` replaces it, and a `systemPrompt.append` in `config.lua` tells Claude to use it. Possible future step: implement ACP form elicitation and drop `ask_user` for Claude. Keep `ask_user` for other agents.
- **Notices:** warnings such as hook messages or a mode the plan doesn't allow are sent as `notice` updates, but only to clients that advertise `clientCapabilities.session.notices`. We don't advertise it, so they arrive as `agent_message_chunk` blockquotes (`> **Title:** description`) and end up in the transcript. That is intended.
- **stderr** carries debug lines (`[session/create] ... phase=...`) and an expected warning that `allowedTools` shadows `canUseTool` for the allowed `mcp__nvim__*` tools. They only go to the log.
- **`_meta`:**
  - `_meta.claudeCode.options.*` is passed through to the Claude Agent SDK. We use it to set `allowedTools` to `config.safe_nvim_tools`: `ask_user`, `request_env` (it asks the user itself, in every mode) and the read-only editor tools (`get_open_buffers`, `get_editor_context`, `get_selection`, `get_diagnostics`) run without asking. `open_file`, `show_diff` and `set_quickfix` are not in the list, so they ask like any MCP tool in the CLI: the adapter sends `session/request_permission` with "Yes", "Yes, and don't ask again for … commands" (saved by Claude as an allow rule) and "No". The modes and the settings' allow/deny rules apply to them as usual. The request's `toolCall._meta.claudeCode.toolName` names the tool (`mcp__nvim__open_file`).
  - `_meta.systemPrompt = { append = ... }` is supported.
- **Reconnecting:** `session/load` replays the whole history as `user_message_chunk` and `agent_message_chunk` updates. `session/resume` reconnects without replaying.
- **Session id:** the ACP session id is the Claude session id, so `claude --resume <id>` opens the same conversation.
- **No trust dialog:** over ACP, Claude never shows its "Do you trust this folder?" dialog, but it still loads the project's settings, hooks and MCP servers, which run outside the sandbox. That is why `trust.lua` exists, and why it is stricter than Claude's own check (see "Trust").

## Files

| File | What it does |
|---|---|
| `init.lua` | `setup()`, the `:Agent {action} [arg]` command and its completion, global keymaps, `statusline_parts()` / `statusline()` / `winbar()` / `session_cwd()`. Every action is a function in the `actions` table. |
| `config.lua` | Defaults and agent profiles. A profile has `label`, `title`, `cmd`, `env`, `session_meta`, `native(session)` and optionally `dir`. `config.session_dir(name)` gives a profile's folder for session files (see "Session files"). `config.agent_env(profile)` builds an agent's environment (see "Agent environment"). |
| `acp.lua` | `Client`: spawns the agent with `vim.system` (with `clear_env`: `opts.env` is the whole environment) and handles JSON-RPC requests, responses and notifications. Requests from the agent get a `respond(result, err)` callback, which may be called later. Stdout is split into lines (one message each) without copying: the unfinished line is a list of chunks, joined once its newline arrives, and each chunk is searched only from where the last line ended. A message can be megabytes (a whole file in a diff, a long session replayed by `session/load`); joining the buffer on every chunk took 13 s for 3,000 messages plus one 5 MB line in small chunks, now 5 ms. |
| `session.lua` | The core. `Session` holds the client, its state, its `Chat` and its `Log`. It connects to the agent, handles `session/update`, runs turns, cancels, switches config options and builds the statusline text. It also keeps the registry: `sessions[key]`, the session shown in each tab (`vim.t.agent_session`, set by `Chat:open`), and the last used session. `M.current()` returns the session of the current buffer (`b:agent_session`, the transcript or prompt), then the tab's session, then the last used one, so `:Agent` from a file tab jumps back to the chat. The buffer comes first because a statusline is evaluated with its own window's buffer as current, which is how the float's statusline finds its session. `M.list()` returns every session, the last used first (for `:Agent sessions`). Updates come per streamed chunk, so the spinner and statusline are refreshed through `Session:request_redraw()`, at most every 50 ms. `tool_calls` keeps a call's full state (input, content) only until it finishes; after that only `{ logged, title, kind }` stays, since an edit holds the whole old and new file. |
| `chat.lua` | UI. The transcript window shows the session file's buffer (`.md` or `.org`), kept `nomodifiable`. The prompt is a scratch buffer in a float pinned to the bottom of the transcript window (see "Window layout"), with `buftype=acwrite`: `:w` (and so any save mapping) sends the prompt through `BufWriteCmd`, the same as `<C-s>`. `TextChanged`/`TextChangedI`/`BufLeave` keep it unmodified so a draft never blocks `:q`/`:qa`; `:wa` skips it for the same reason. Also: the spinner extmark, prompt history cycling, buffer-local keymaps (see "Keymaps"), and creating and saving the file. With `layout = 'float'` the transcript is in one big float shared by all sessions. See "Window layout" below. |
| `permission.lua` | Turns `session/request_permission` into a question. A shell command retried outside the sandbox (`rawInput.dangerouslyDisableSandbox`) gets ` (unsandboxed)` in its title and a warning comment above the command, like the CLI's "Bash command (unsandboxed)" (see "Sandbox"). The context shown is the plan, a diff (`diff.lua`), the command, or the raw input. A plan is written to the transcript as soon as it arrives, and the decision when it is made (see "Plans"). |
| `question.lua` | Floating picker with a queue. The float is at least `float.min_size` (0.5) of the editor (`columns`/`lines`) in each direction, so short questions get a readable float too, and grows with its content: width is the longest line + 2 (at least 60 columns), height counts wrapped lines (each line's display width is measured once, and counting stops at the largest height). Both are capped at `float.max_size` (0.5, so general questions are always half the editor) or `float.plan_max_size` (0.8) for plan approvals (`spec.max_size`); a plan float is between half and 80% of the editor. Longer content scrolls. The size and position come from `float_config(item)`, which runs again on `VimResized`, so an open question follows the editor when the terminal is maximized or restored (the line widths are measured once, when it opens). With context (plan, diff, command) the cursor starts at line 1; otherwise on the `cancel_index` option (the reject option), else the first one, so `<CR>` never allows by accident. The float takes focus right away, also while the user is typing elsewhere, so it ignores every key until it is *armed*: at least 300 ms after it opened (`input_delay_ms`) and once no key was pressed for 400 ms (`quiet_ms`, from a global `vim.on_key` timestamp; a dropped key restarts the wait). A digit or `<CR>` typed mid-sentence can't answer a question nobody has seen, and a typed `:` can't start a command line that the rest of the typing runs. Padding can't hide part of a request: runs of blank lines show as one `⋮ (N blank lines)` line (not in diffs, whose blank context lines are a space), and in shell commands a run of 16+ spaces inside a line shows as `⟨N spaces⟩`. With `spec.must_read` (permissions other than plans, `request_env`, files outside the project) the answer keys (digits, confirm, toggle, other) work only once the last line was in view (`line('w$')`, checked on `CursorMoved`/`WinScrolled` and at the key press); until then the footer says "Read to the end first (G)". Reject/cancel always works. Shared by permissions, `ask_user` and the trust prompt. Callback results are `{index}`, `{indices}`, `{other}` or `nil`. `question.cancel(owner)` cancels every question of a session. |
| `queue.lua` | `:Agent queue` (`<leader>aq`): a float that lists the prompts queued while the agent is busy. `d` removes the one under the cursor. `<CR>` takes it out of the queue and puts it in the prompt window to edit, above any draft already there. `Session:queue_changed()` must be called after every change to `session.queue`; it re-renders the float and the statusline. On `VimResized` the open float is rendered again, so it stays centered and sized to the editor. |
| `diff.lua` | `diff.of(item)`: unified diff of a `diff` content item. One edit is diffed for the permission float and twice in the log (input, result), each time from a separately decoded copy, so the last 4 results are kept (Lua strings are interned, so comparing even whole files with `==` is free). |
| `log.lua` | `:Agent log`: the full read-only view of a session, like the agent's CLI. It's a markdown buffer with prompts (`## You`), replies (`## Claude`, streamed), thinking (quoted), every tool call (`**● title**` with its input) and its output (`⎿ status` plus a fenced block), plan updates, permission decisions and errors. See "Log". |
| `trust.lua` | Workspace trust check run before a session starts, and by `:Agent trust`. See "Trust". `start()` in `init.lua` normalizes the session folder, resolves symlinks (`trust.key`), refuses one that doesn't exist, and starts the session in the resolved folder. |
| `notify.lua` | Desktop notifications with `notify-send`. Tracks `FocusLost`/`FocusGained` and, by default, only notifies while Neovim is unfocused. Called from `question.ask` (every question, urgency `critical`) and at the end of `Session:run_turn` (urgency `normal`). Title and body come after `--`, since the body is the agent's text and could start with `-`. Configured with `config.options.notify`. |
| `usage.lua` | Last known usage in `stdpath('data')/agent/usage.json`: context `{ used, size }` per session id (the newest 300 are kept), and rate limit windows per profile. Updated in memory on every `usage_update`, written at the end of each turn and on exit. |
| `format/` | Session file formats. `format/init.lua` picks one (`for_file`, `for_profile`) and documents the interface. `format/markdown.lua` and `format/org.lua` hold everything format-specific: headers, file header, plan block, decision and answer blocks, converter of streamed agent text. `format/markdown.lua` also has `highlight(buf)` (see "Markdown highlighting"); `format/md_to_org.lua` converts the agent's markdown to org; `format/table.lua` aligns tables for both. See "Formats" and "Tables". |
| `lsp.lua` | `agent_lsp`, the in-process language server of the prompt buffers: `@files` and `/commands` completion. See "Prompt completion". |
| `history.lua` | Prompt history in `stdpath('data')/agent/history.json`, newest first, shared by all sessions. |
| `envgrant.lua` | Environment variables granted with `request_env`: per session, `turn` or `session` scope, written as `export NAME='value'` lines to `stdpath('run')/nvim-agent-env/<pid>-<session key>.sh` (folder 0700, file 0600). `end_turn` drops turn grants (called when a `session/prompt` response arrives), `clear` drops all (on `fail`, `disconnect` and Neovim exit); the file is removed when nothing is granted. |
| `native.lua` | `:Agent native`: stops the ACP process, runs the profile's `native` command in a terminal tab (through `env -u NVIM`, see "Agent environment"), and reconnects when it exits. |
| `mcp/server.lua` | Small HTTP MCP server built on `vim.uv` TCP. It listens on `127.0.0.1:<random port>/mcp/<session key>` and checks the bearer token of the session in the path (`server.token(key)`: 32 random bytes from `vim.uv.random` per session, compared in constant time; `server.revoke(key)` when the session closes), so one session can't call the tools as another (its folder, its mode, its transcript). Each POST is one JSON-RPC message, answered when the tool finishes, so tools can wait for the user. GET and DELETE return 405. Any local process can connect, so the server is strict before it trusts a client (see "MCP server limits"). |
| `mcp/tools.lua` | MCP tools: `ask_user`, `request_env` (see "Agent environment"), `get_open_buffers`, `get_editor_context`, `get_selection`, `get_diagnostics`, `open_file`, `set_quickfix`, `show_diff`. To add one, call `tool(name, description, schema, handler(args, session, done))`. "The editor" means the last normal window the user was in, tracked with `WinEnter`. `open_file` and `set_quickfix` hide the chat float first when it covers that window (`Chat.hide_float_over`). File access (see "MCP tool permissions"): `open_file`, `show_diff` and `set_quickfix` refuse `scheme://` names. `open_file`/`show_diff` resolve the path (relative to the session folder, symlinks followed) and ask before touching a file outside the session folder. The read-only tools (`get_editor_context`, `get_selection`, `get_diagnostics`) only read named files (`is_file_buffer`: no `buftype`, not a transcript): never a terminal's scrollback, help, the log or another session's transcript. `reading_win()` has no fallback to the current window and checks the window's buffer at the time of the call. `ask_user` checks its `questions` before showing anything (an error after an answer would leave the agent waiting). |

## Main flows

**Starting a session:**
1. `actions.new` opens the profile picker.
2. `trust.check` runs.
3. `session.start` creates the `Chat` and opens it.
4. `Session:connect()` sends `initialize`, then `session/new` with `mcpServers` (our HTTP server, only if the agent supports HTTP MCP) and `_meta`.
5. The session becomes `idle`, and any prompts typed while it was starting are sent from the queue.

**A turn (`Session:run_turn`):**
1. On the first turn, `chat:create_file()` names the buffer, writes the file header (frontmatter or `#+keyword:` lines) and saves. The file name comes from the session's title (see "Renaming").
2. The `You` and `<Title>` turn headers (`format.heading`: `## You · HH:MM` / `* You [YYYY-MM-DD Day HH:MM]`) are appended and `session/prompt` is sent.
3. While the turn runs, `session/update` notifications are dispatched in `handle_update`:
   - `agent_message_chunk` is appended to the transcript.
   - `tool_call` and `tool_call_update` go to the log and the statusline. Agent text after a tool call starts a new paragraph.
4. When the prompt response comes back, the stop reason is written if it isn't `end_turn`, the file is saved, and the next queued prompt is sent.

**Cancel:** the queue is cleared, `question.cancel(key)` answers every open permission with `cancelled`, and the `session/cancel` notification is sent.

**Native handoff and resume:** these reconnect with `session/load`.
1. The replayed messages are collected in `self.replay`.
2. `apply_replay` appends the turns that come after `self.turns`. `self.turns` is the count of `You` headers in the transcript (`format.turn_pattern`).

So work done in the native CLI shows up in the file, and nothing is duplicated.

## Keymaps

All keymaps are in `config.lua`.

- **`keymaps`:** global `<leader>a…` maps, one per `:Agent` action. `false` disables one. `add` is also mapped in visual mode.
- **`buffer_keymaps`:** maps local to a buffer, in groups:
  - `prompt`: `send`, `cancel`, `history_prev`, `history_next`, `focus_transcript` (`<C-k>`)
  - `transcript`: `cancel`, `close`, `focus_prompt` (`i`, into insert mode), `goto_prompt` (`<C-j>`, stays in normal mode; the counterpart of `focus_transcript`). `<C-j>`/`<C-k>` match this setup's global window moves (`<C-w>j`/`<C-w>k`), which can't reach the prompt float
  - `question`: `confirm`, `cancel`, `toggle`, `other`. Options can always be picked with `1`–`9`.
  - `queue`: `remove`, `edit`, `close`

Each action takes `'x'` (a normal-mode key), `{ 'x', 'y' }` (several normal-mode keys), `{ n = ..., i = ... }` (keys per mode) or `false`. `config.each_key()` expands a spec. `config.hint()` / `config.hint_key()` build the float footers from it, so the hints always match the keys and unmapped actions are left out. In `setup()`, a user value replaces that action's default keys instead of being deep-merged.

History defaults to `<Up>`/`<Down>` in normal mode only. They always cycle; move between lines with `k`/`j`. Going past the newest entry brings the draft back. A history key mapped in insert mode passes through to the completion menu when it is open. Saving the prompt with `:w` always sends it too (see `chat.lua` in "Files").

## Prompt completion

The plugin's own language server, `agent_lsp` (`lsp.lua`), completes `@path` (anywhere) and `/command` (at the start of a line, from the agent's available commands). It runs in-process: its `cmd` is a Lua function, as with the user's `buffer_lsp`. `Chat:start_prompt_lsp()` starts it in every prompt buffer before the `prompt_lsp` servers; `vim.lsp.start()` reuses one client per session folder. `@` and `/` are trigger characters, and the result is always incomplete, so every typed character asks again.

- **`@path`:** first what exists right under the typed path (the folder is listed with `fs_scandir` and filtered by the typed prefix, so `@nvim/` lists that folder, and `@../x`, `@~/x`, `@/abs` and gitignored files still work; matches keep the folder part as typed; like `glob()`, hidden entries only show once a `.` is typed, and `'wildignore'` applies). Never `glob()`: it hands a pattern with a backtick or quote to the shell, so completing a file named ``a`cmd`b`` (made by the agent, or in a cloned repo) ran `cmd` inside Neovim. Then fuzzy matches (`matchfuzzy`) over the session folder's file index, so `@custom_plugins` finds `nvim/lua/partials/custom_plugins/` at any depth. Folders end in `/`. At most 50 items (`max_items`). The fuzzy part is skipped for an empty query and for `/`, `~` or `..` paths.
- **File index:** per session folder, `rg --files --hidden --glob '!.git'` (else `fd`, else a `vim.fs.dir` walk to depth 8), so `.gitignore` is honored, plus every folder above the files. At most 50,000 files. The first listing blocks for at most 1.5 s (a huge folder like `~` gets what was found by then); after 10 s the index is refreshed in the background on the next completion, which still gets the old one.
- **`/command`:** names starting with the query first, then fuzzy matches (`/rev` finds `/code-review`). Descriptions go to `labelDetails.description` (the menu column) and `documentation`.
- **Items:** each has a `textEdit` over the whole token (`@custom_pl` becomes `@nvim/lua/partials/custom_plugins/`) and a `sortText` with the server's rank. Positions are UTF-8 bytes (`positionEncoding`). Neovim's client filters the items again: with `fuzzy` in `completeopt` each item's `filterText` is the typed token, so every item gets the same client score and `sortText` keeps the order. Without `fuzzy` the client only keeps items that start with the typed text (and would insert `filterText` for the others), so `filterText` is left out and only the prefix matches show.

It used to be an `omnifunc` that `buffer_lsp` called. That broke in org prompts: `buffer_lsp` only asks the omnifunc when no other completion server is attached, and `org_lsp` is one. As a server of its own it works next to any others. `<C-x><C-o>` still works, through `vim.lsp.omnifunc`.

**Auto-completion:** `vim.lsp.enable()` never attaches servers to buffers with a `buftype`, and the prompt is `acwrite`. The `prompt_lsp` option lists LSP configs (names from `vim.lsp.config`) that `Chat:start_prompt_lsp()` starts in each prompt buffer with `vim.lsp.start()`, when the config's `filetypes` include the prompt's filetype (a config without `filetypes` serves all). A `root_dir` function is replaced by the session folder. `nvim/after/plugin/agent.lua` sets `{ 'buffer_lsp' }` when `g:builtin_autocompletion` is on (not `filepaths_ls` any more: it stops a path at `@`, so after `@~/…` or `@/…` it only repeated `agent_lsp`'s items without the `@`), and adds `org_lsp` when `g:enable_org_lsp` is: in org sessions it highlights and conceals the prompt's markup as in the transcript (without it the prompt had no org highlighting at all, since nothing else attaches to a buffer with a `buftype`). It works on the prompt's `agent://prompt/<key>` name; its `filetypes` (`org`) keep it out of markdown prompts. The user's `LspAttach` handler then installs the auto-trigger. The result: buffer words (the transcript included), `@files` and `/commands`, in markdown and org prompts.

## Log

`Session:handle_update` sends every update through `Session:log_update` first, including replayed ones. The log therefore has the whole history after a resume: `session/load` replays tool calls, their output and thinking too, through the same conversion as live updates. Before a load, `Log:reset()` clears it, so nothing is duplicated after a native handoff.

- **Tool calls:** a tool call is logged once its input is known, or at the latest when it finishes (`call.logged`). The first `tool_call` event often has only a generic title (`Terminal`) and no input; the real title and `rawInput` come in a `tool_call_update`.
- **Input:** `$ command` for shell commands, a diff for edits, and a plan as a quote. Inputs with only plain values become `key: value` lines, with multi-line values as YAML `|` blocks; anything else is shown as a Lua table.
- **Newlines:** tool titles can be whole multi-line commands, so the `● title` header shows only the first line plus `…`. `Log:push()` splits any line that still has a newline, because `nvim_buf_set_lines` rejects them.
- **Output:** fences are longer than any backtick run in the content. Output that is already one fenced block (the adapter wraps terminal output in ` ```console `) is unwrapped and keeps its language. Output is cut at `log.max_output_lines` (200).
- **stderr:** the adapter's debug output is left out unless `log.stderr = true`. The last 30 lines are kept anyway, and `Log:error()` adds them when the session fails.
- **Highlighting:** treesitter, through `format/markdown.lua` (see "Markdown highlighting"). The log is markdown in both formats.
- **Buffer:** `self.lines` is the source of truth and is never capped. `Log:flush()` copies the changed tail to the buffer (`dirty_from`) and keeps windows that were at the end following it. Changes call `Log:schedule_flush()`, which flushes at most every 50 ms while the log is open (every buffer change is a treesitter reparse) and does nothing while it isn't: `Log:open()` fills a new buffer from `self.lines`, and flushes anything pending first. 500 streamed chunks with the log open: ~25 ms of work before, ~1.6 ms now (headless, so without drawing).
- `Log:push()` marks the change before adding the blank separator line. It used to mark after, so the separator never reached the buffer and the buffer drifted from `self.lines` (a stray or missing line after every block).

## Markdown highlighting

Markdown transcripts, their prompt and the log use treesitter through `format/markdown.lua`'s `highlight(buf)`, called after `filetype=markdown` is set. It replaces the running highlighter with one whose markdown highlight query has the code fence concealing removed: `(#set! conceal "")` + `(#set! conceal_lines "")` on fence delimiters and info strings, and any other `conceal_lines`. Fence lines (```` ```lang ````) stay visible; all other concealing (`**`, links) still follows `conceallevel`.

Why: with `conceallevel` > 0 and any `conceal_lines` in a highlight query, Neovim 0.13 nightly parses row by row while drawing (`TSHighlighter._on_conceal`). A 17k-line log took ~21 s to draw (9 s even with `nvim --clean` + `conceallevel=2`); with this query it takes ~0.1 s. A `@noconceal` capture is no substitute: it only undoes `conceal`, and the `conceal_lines` directives still in the query keep the slow path on.

`after/ftplugin/markdown.lua` (outside the plugin) does the same for regular markdown files, but skips buffers with a `buftype` (LSP hover floats keep hidden fences), so the prompt and log need this. The question and queue floats keep the default query.

Streaming into a long buffer still costs a reparse per redraw. Most of it is the HTML injections marked `injection.combined` in the markdown and markdown_inline injection queries: combined injections make every parse scan the whole document. Measured on the 17k-line log, an append plus a visible-range parse took ~75 ms with them and ~8 ms with `combined` removed. That is a global query change, not done here.

## Window layout

`config.options.layout` picks one of two layouts: `'tab'` (default) or `'float'`. `nvim/after/plugin/agent.lua` uses `'float'`.

### Tab layout

`Chat:take_window()` decides where the transcript goes:

- **Current window shows another chat:** that chat gives up its window (`release_window`) and its prompt is closed.
- **Current window shows a real file or a terminal:** the chat opens in a new tab (`created_tab = true`).
- **Anything else** (empty buffer, help, quickfix, ...): the chat takes over the current window and remembers the buffer it replaced (`previous_buf`).

The prompt is a float over the bottom rows of the transcript window, so the chat looks like one window (`Chat:open_prompt`):

- `relative = 'win'`, full width, `prompt_height` rows, and only a top border line as separator. There is no winbar or key help. `zindex` is 40, so question floats (50) open above it.
- **Padding:** blank virtual lines after the last transcript line (`Chat:update_padding`, namespace `agent_chat_padding`), as many as the float's rows. That way the transcript can scroll its last line above the float.
- **Scrolling:** `Chat:reveal_line(line)` scrolls the transcript so `line` sits above the float. It searches for the top line with `nvim_win_text_height`, which includes wrapped lines, only among the last window-height lines before `line` (no line takes less than a row). Asking for the height of far rows is costly: with `conceallevel` and `wrap`, treesitter parses every row it's asked about, and searching from the top of the buffer made each streamed chunk take ~45 ms on a 1.8k-line session. Note that `text_height` counts the virtual lines under a line as part of the *next* line, so the padding is never in it. `scroll_to_end` uses it, and a `CursorMoved` autocmd uses it for any motion (`G`, `j`, searches) that would put the cursor under the float.
- **Lifecycle:** `WinResized`/`VimResized` move and resize the float. It closes (`Chat:close_prompt`, which also removes the padding) when the transcript window closes, shows another buffer (`BufWinLeave`), on `QuitPre`, or when the float itself is closed. The draft stays in the prompt buffer.
- **scrolloff:** `Chat:fit_scrolloff()` caps the transcript window's `scrolloff` (window-local, this buffer only) to the smallest of the global value, the rows above the float minus one, and the float's rows. It runs on open, on resize and when the prompt closes. A larger value made Neovim scroll the current window back so the cursor kept `scrolloff` rows above it, which hid the last lines under the float in small windows. With `scrolloff=8` that happened at 18 lines.
- **Following (like `tail -f`):** `Session:send()` ends with `Chat:show_end()`, which scrolls the chat window to the end (`scroll_to_end`), for a queued prompt too, and sets `chat.follow`. Opening the chat (`Chat:open`) does the same. While `follow` is set, every transcript change (`Chat:modify` → `keep_following`) scrolls to the end again: streamed text, tool output, the plan, the turn's end. Visual mode in the transcript window is the exception, so a selection doesn't move. Moving or scrolling away from the end stops following: `CursorMoved` (motions in the transcript) and `WinScrolled` (pattern = the transcript window, so `<C-y>` and the mouse wheel count too, also with focus in the prompt) set `follow = Chat:at_end()`. That checks that the cursor is on the last line and the top line is at least where `reveal_line` would put it. Getting back to the end (`G`) follows again, and so does the next prompt sent. Resizing keeps following: `place_prompt` scrolls to the end before `WinScrolled` sees the new size. Same for both layouts and both formats.
- **Cursor under the float:** Neovim counts the rows under the prompt float as visible. Scrolling up a few rows (mouse wheel, `<C-y>`) therefore left the cursor on the old last line, hidden under the float, and the next change made the `CursorMoved` reveal pull the view back down. After a `WinScrolled` that stops following, `Chat:cursor_above_prompt()` moves the cursor to the last line fully above the float (`nvim_win_text_height` with `max_height`), the way Neovim moves a cursor that left the window.
- **Focus:** `i` in the transcript goes to the prompt; `<C-w>k` in the prompt goes back.
- `Chat:is_open()` is true only while the window still shows the transcript buffer.

- `Chat:close()` closes the tab when the chat created it. Otherwise it puts `previous_buf` back in the window.
- `Chat:toggle()` hides the chat when it is in the current tab. Otherwise it opens the chat, or jumps to the tab it is in.

### Float layout

One float over the editor (`float_win` in `chat.lua`), shared by all sessions: it shows one transcript at a time. `Chat:take_window()` hands off to `Chat:take_float()`, which reuses the float and makes the chat it showed give it up (`release_window`), or opens it. Switching sessions only swaps the float's buffer. Everything about the prompt float above applies unchanged, since `relative = 'win'` works with a float as the parent.

- **Size:** `float.chat` (`{ width = 0.95, height = 0.95 }`), a fraction of the editor with the border and statusline included, centered. `float_config()` takes 2 columns and 3 rows off for them. `VimResized` resizes the float and moves the prompt (`Chat:place_prompt()`).
- **Stacking:** `zindex` 30, below the prompt float (40), question and queue floats (50) and pickers (Snacks uses 50+).
- **Title:** the file name (`new session` before the first prompt) is the border title instead of a winbar. A `BufFilePost` autocmd updates it when the file is created or renamed. `Chat:open` clears the winbar for the buffer in the float, and sets it again (and clears a leftover local statusline) when the buffer is shown in a normal window.
- **Statusline:** floats have one since Neovim 0.12, but only with a local `'statusline'` value; the global one isn't enough. `Chat:open` sets the local value (`vim.wo[win][0]`) to the global `'statusline'`, so the user's statusline draws it (`statusline_agent`, see "Statusline"). Without a global value it uses the plugin's `M.statusline()`, the three agent parts joined with ` · `.
- **One tab:** a float belongs to a tabpage. `Chat:open` from another tab closes the float and opens it in the current one.
- **Focus and hiding:** moving focus out of the float (`<C-w>w`, a click) leaves it open. `Chat:close()` closes it (`q` in the transcript, `:Agent` toggle). `Chat:toggle()` hides it only when the focus is in the float or its prompt; from another window it focuses the prompt instead. It also hides when the agent's `open_file`/`set_quickfix` target a window under it. Opening a new tab (`:Agent log`, `:Agent native`, `show_diff`) leaves it in its own tab.
- **Files opened in the float:** `:edit`, `gf` and the like put a file in the float. A `BufWinEnter` autocmd moves that buffer, with the cursor, to a normal window and closes the float.

## Plans

In plan mode Claude writes its plan to `<CLAUDE_CONFIG_DIR>/plans/<slug>.md` and then calls `ExitPlanMode`. That file belongs to the Claude CLI; we can't stop it from being written. Claude Code adds the file's content to the tool input, and the adapter passes the input on as `toolCall.rawInput`, so the plan arrives as `rawInput.plan` (we don't advertise AIR's `planFile` capability, which would send only `planFilePath`).

That isn't always so. The model sometimes skips the plan file and writes the plan as its reply instead. The file then doesn't exist, and `ExitPlanMode` comes with an empty input (`{}`, shown as `vim.empty_dict()` before this was handled). Seen with adapter 0.113.0: three approvals in one session, all with empty input; the first came before any plan text. So `permission.lua` recognizes a plan request by `rawInput.plan`, the tool `name` (`ExitPlanMode`, sent to non-AIR clients) or the title (`Approve Plan`, `Ready to code?`), and picks the plan to show (`plan_for`):

1. `rawInput.plan`, when it isn't empty.
2. The agent's text since the prompt or the previous plan approval, `session.reply_text`. `run_turn` resets it, and `agent_message_chunk` text is added to it (not during a replay). Every plan approval resets it too, so the next one shows only text written after it.
3. The latest plan, `session.last_plan` (markdown), when the request brings no new text, e.g. a repeat right after "keep planning". A resumed session doesn't have it in memory, so the plan block at the top of the transcript is read back (`transcript_plan`: without its header, and without the `>` quote marks in markdown; org stays org, with filetype `org`).
4. Otherwise the float says the agent sent no plan.

Only a new plan (1 or 2) is written to the top of the transcript; showing the latest plan again doesn't add a revision. For any other request with an empty input, the float shows no context at all instead of `vim.empty_dict()`.

The plan is shown in two places:

- **The approval float.** It shows the plan, with the options (approve, keep planning, …) under it. This is where you read the plan and decide.
- **The top of the session file**, right after the frontmatter, as the session's one plan (like the Claude CLI has one plan file per session).

When the approval request arrives, `permission.ask`:

1. If the plan is new, writes it at the top of the transcript (`Chat:set_top_plan`, block from `format.plan_block`). The first plan is inserted there. A revised plan (after "keep planning", or a later plan in the same session) replaces that block. The header keeps the first time and adds the revision number and time: `> **Plan** · 15:31 · revision 2 · 15:40` (org: `* Plan [2026-11-27 Fri 15:31] · revision 2 [2026-11-27 Fri 15:40]`). `Chat:top_plan_line()` finds it by checking only the line after the file header plus one blank line (`Chat:frontmatter_end()`, `format.plan_header`). The transcript window only scrolls if it follows the end.
2. Saves the file and opens the question float with the whole plan as context (filetype `markdown`), up to `float.plan_max_size` (80%) of the editor. Every approval shows the full plan.
3. After the answer, writes the decision as its own block in the conversation.

```md
---
agent: claude
...
---

> **Plan** · 15:31 · revision 2 · 15:40
>
> # Plan title
>
> 1. step

## You · 15:30
...
> **No, keep planning** · Ready to code? (plan at the top)
```

In markdown the plan is quoted so its own `#` headings don't mix with the `## You` / `## Claude` structure; the block ends at the first line that doesn't start with `>`. In org the plan is a `* Plan` heading with the plan converted below it (its headings become level 2 and deeper); the block ends at the next top-level heading (`format.plan_length`). Decision lines stay in the conversation, with `(plan at the top)` added when the transcript has a plan.

`:Agent plan` (`<leader>as`) calls `Chat:jump_to_plan()`. It opens the chat if needed, focuses the transcript and puts the plan (`Chat:top_plan_line()`) at the top of the window. Only that fixed spot is checked, so plan-like text elsewhere in the transcript (e.g. quoted in a reply) is never mistaken for it. Plans approved in the native CLI aren't in the transcript: the transcript takes only message chunks from the `session/load` replay, and the plan is written by `permission.ask`.

## Session files

Each profile has its own folder for session files (`config.session_dir(name)`):

- By default: `<dir>/<profile name>`, where `dir` defaults to `stdpath('data')/agent-sessions`. This setup sets `dir = '~/code/agents'` in `nvim/after/plugin/agent.lua`, so sessions are in `~/code/agents/claude/` and `~/code/agents/claude-work/`. Those folders also hold plan files (moved there by hand, no frontmatter); resume skips files without session frontmatter.
- A profile can set its own `dir` (e.g. `agents = { ['claude-work'] = { dir = '~/work/agent-sessions' } }`), and `dir` itself is configurable.
- `chat:create_file()` creates new files in the profile's folder, with the extension of the session's format.

## Resuming

`:Agent resume`:

1. If the current buffer is a session file, that session is resumed right away.

A session file is only text, so its header is checked before it is used. `session_id` must match `^%w[%w_.:-]*$`: it is passed to `claude --resume <id>` by `:Agent native`, where a value like `--dangerously-skip-permissions` would be read as a flag (`native.lua` checks it again, since an id can also come from the agent). `cwd` must be an absolute path; it is normalized and still goes through the trust check.

2. Otherwise a picker lists the session files from the profile folders, newest first by file name, since names start with the date. Files without session frontmatter (plans, a `README.md`) are skipped. The list always has every profile's files, also from a chat (an earlier version showed only the chat's profile there). Each entry is `<profile label>  <title>  <file name>` (`align()` pads every column but the last). The title is the header's `title`; older files without one show the name part of the file name with spaces (`title_from_file`). Titles longer than 50 characters are cut with `…` (`picker_title`). The file name stays in the text, so the picker matches it too.

The picker is `config.options.pickers.resume`, a `function(items, opts, on_choice)` with the same shape as `vim.ui.select`. When it is nil, `vim.ui.select` is used with `item.text`. Each item is an `agent.ResumeItem` (`file`, `name`, `agent`, `label`, `workdir`, `created`, `text`), and `opts` is `{ prompt }`. The `file` and `text` fields are what Snacks expects, so `nvim/after/plugin/agent.lua` passes the items straight to `Snacks.picker.pick` with `format = 'text'` and `preview = 'file'` (the same `pick` function serves `pickers.sessions`). If Snacks isn't loaded it falls back to `vim.ui.select`. The session's project folder is `workdir`, not `cwd`, on purpose: Snacks resolves a path as `item.cwd .. '/' .. item.file`, so a `cwd` field broke the preview. `pickers` has `resume` and `sessions` so far.

## Switching sessions

`:Agent sessions` (`<leader>af`) picks one of the running sessions and shows it with `session.focus()`, which also makes it the last used one. In the float layout it swaps the transcript in the float. The list comes from `session.list()`, last used first. Each entry is `<profile label>  <title>  <status>  <file name>`, with the columns padded (`align()`), `●` before the current session's title, the title from `Chat:title()` (`new session` before the first prompt without a name, nothing in the file column then), and `Working`, `Starting`, `Waiting for you`, `Idle` or `Stopped` as status.

The picker is `config.options.pickers.sessions`, with the same shape as `pickers.resume`; nil means `vim.ui.select`. Each item is an `agent.SessionItem`: `key` (the session key), `buf` (the transcript buffer), `file` (nil before the first prompt) and `text`. Snacks' file preview shows a loaded `buf` directly, so a session without a file previews too. Items hold the key, not the session: Snacks deep-copies items, and a session holds userdata (the process handle), which made the copy fail.

## Desktop notifications

`notify.lua` sends a `notify-send` notification when the agent needs you:

- **Question:** sent from `question.ask`, so it covers permissions, plan approval, `ask_user` and the trust prompt. The title is `<Profile>: <question title>`, e.g. `Claude Work: Ready to code?`, and the body is the first line of the context. The profile comes from the question's session (`spec.owner`), or from `spec.profile` for the trust prompt, which runs before a session exists.
- **Turn end:** sent when a `session/prompt` response arrives, unless the turn was cancelled or more prompts are queued. The title is `<Profile> finished`, e.g. `Claude Work finished`. On errors the body is the error message.
- Profile names are shown in Title Case by `notify.profile_title()`: `claude-work` → `Claude Work`. `config.profile(name)` sets `profile.name`, so code that only has the profile table can still name it.

The options are in `config.lua` under `notify` (`cmd`, `only_unfocused`, `question`, `turn_end`); `notify = false` turns them all off. Focus tracking depends on the terminal sending focus events. kitty does; inside tmux it also needs `set -g focus-events on`. If focus events never arrive, Neovim counts as focused and nothing is sent.

## Statusline

Chat windows (any buffer with `b:agent_session`) use a separate statusline, `statusline_agent()` in `nvim/lua/partials/statusline.lua`. It is used when the window is focused, or when the prompt float attached to it is. Its sections:

mode │ git branch of the session's folder │ **info** │ **usage** │ **progress** … workspace name │ line:col

The session file name is in the transcript window's **winbar** instead (in the float layout it is the float's border title, and the statusline is set locally on the float; see "Float layout") (`M.winbar()`, `new session` before the first prompt). The winbar is set window-local for the transcript buffer (`vim.wo[win][0]`, like `:setlocal`) in `Chat:open`, so no other window or buffer gets it, including the same window after it switches buffers. Because of the winbar, the window's text area is one row shorter. `nvim_win_get_height()` still counts the winbar row, so all prompt-float math uses `getwininfo().height` (`text_height()` in `chat.lua`). The API height put the float one row too low, over the statusline. `relative = 'win'` rows count from the top of the text area, below the winbar.

- There's no filetype, no modified/read-only markers, and no full path.
- Like the normal statusline, the leftmost section (mode, `section_a`) has `no_before` and the rightmost (line:col) has `no_after`, so there is no slant at the edges. Sections go through a local `section()` wrapper that replaces the `%*` `sep()` appends with `%#StatusLine#`. While the prompt float has the focus, the transcript window isn't current, and `%*` would fall back to `StatusLineNC` in the gaps.
- The branch is read with `git -C <session cwd> branch --show-current`, asynchronously and cached for 5 seconds (`folder_branch`). Gitsigns can't be used: it follows the buffer, and the transcript file is outside the repo.
- The workspace name is the same `statusline.cwd_folder` (`get_workspace_name()`) as in the normal statusline. The session's `cwd` (`M.session_cwd()`) is only used for the branch.
- Other windows use the normal statusline, which has no agent sections.

The three agent parts come from `Session:statusline_parts()`, through `M.statusline_parts()`, which escapes `%`:

1. **info:** profile · model · effort · mode · `󰒲 N queued`. The mode is always shown, by its display name from the option (`Session:option_label()`): `Manual` for `default`, `Auto`, `Accept edits`, `Plan`, `Bypass permissions`. The queue count appears only while prompts are waiting.
2. **usage:** context and rate limits (see below).
3. **progress:** spinner + activity, then todo plan progress `done/total`. Empty when idle.

The prompt float has no statusline of its own. `statusline.lua` therefore treats a window as focused while the focused window is a float attached to it (`relative = 'win'`), so the transcript window keeps its statusline while you type. A window switch only redraws the statuslines of the window left and the window entered, so jumping between the prompt and any window other than the transcript (easy in the float layout, where focus can leave the float) left the transcript's statusline stale until the next redraw. A `WinEnter`/`WinLeave` autocmd on the prompt buffer (in `Chat:open_prompt`) redraws it with `nvim__redraw({ win, statusline = true })`, scheduled so it runs after the switch. Empty parts are not drawn.

The usage part comes from `Session:usage_text()`, which uses the same figures as the CLI statusline script (`~/.claude/statusline.sh`): `ctx 20k (2%) · 5h 57% (2h13m) · wk 12%`. The time in parentheses is how long until the 5h window resets (`resetsAt` minus now). It is computed on every statusline redraw, so it stays current without new data. Parts without data are left out.

- **Context:** `usage_update.used` / `size`.
- **5h and weekly:** the adapter adds `_meta["_claude/rateLimit"]` (the SDK's `SDKRateLimitInfo`) to a `usage_update` whenever the CLI gets a `rate_limit_event`. It has `unifiedWindows.five_hour` and `unifiedWindows.seven_day`, each with `utilization` (a 0–1 fraction) and `resetsAt` (unix seconds). Older payloads without `unifiedWindows` give one window, in `rateLimitType` and `utilization`. Other `usage_update`s leave the field out, so the windows are kept per profile in `usage.lua`. Limits belong to the account, so every session of the profile shares them.
- The adapter sends `usage_update` only during a turn, never on `session/load` or resume. So `usage.lua` stores the last values: a resumed session gets its context from there in `M.start`, and every session shows its profile's last known limits. Without that, nothing would show until the first prompt. A window past its `resetsAt` is hidden until fresh data arrives. Context restored this way can be stale if the session was continued in the native CLI.
- Seen with adapter 0.113.0: once per turn, near the start.

The model name comes from `Session:model_name()`. For Claude's `default` model the option's value is just `default`, so the name is taken from its description: `Opus 5.5`. Older adapters wrote descriptions like `Sonnet 4.6 · Best for everyday tasks`; only the part before ` · ` is used. Any other model shows its option name.

## Renaming

Every session has a human-readable name, the `title` field of the file header, and the file name follows it: `YYYY-MM-DD-HHMM-<slug of the title>.<ext>`.

- **Starting:** when `:Agent new` (or `:Agent` without a session) asks for the profile, it then asks for the name (`vim.ui.input`). An empty answer makes the name from the first prompt; `<Esc>` doesn't start the session. `:Agent new <profile>` and `default_agent` don't ask. `session.start({ title })` passes the name to `Chat:rename()`, which keeps it in `chat.pending_title` until the file exists.
- **No name given:** `create_file()` takes the first non-empty line of the first prompt, whitespace collapsed, cut at 60 characters (with `…`).
- **The file:** `create_file()` writes `title` as the first header field and names the file from its slug (`slugify`: lowercase, runs of other characters → `-`, at most 40 characters).

`:Agent rename [name]` (`<leader>aR`) calls `Chat:rename()`. Without a name it asks, with the current title as the default (for older files without a `title`, the name part of the file name with spaces). The title is set in the header (`Chat:set_metadata` → `format.metadata_set`, which replaces the field or adds it: first in org, right after `---` in markdown; the plan block below the header is still found, since `frontmatter_end()` is read fresh). The file name follows: the `YYYY-MM-DD-HHMM-` prefix and the extension stay, because resume sorts by file name, and only the slug changes. A title with the same slug only changes the header. LSP clients don't follow a buffer rename, so `reattach_lsp()` detaches them and runs the `nvim.lsp.enable` `FileType` autocommands again (also after `create_file()` names the buffer); that's what attaches org-lsp to a new org transcript. The file is saved, moved with `fs_rename`, and the buffer is renamed; the leftover buffer with the old name is deleted. It refuses to overwrite an existing file. All words after an action form one argument (`:Agent rename two words`).

## Transcript format

The transcript is loaded with `'modeline'` off (globally for the `bufload`, then buffer-local): it is mostly the agent's text, which could end in a `vim: set …:` line.


The rest of the code relies on this layout:

```md
---
title: Fix resize of floats   # the session's name; the file name follows it
agent: claude            # profile name; resume uses it to pick the account
session_id: <uuid>
cwd: /path
created: 2026-11-26T14:58:07
---

> **Plan** · 14:58          # only when a plan was proposed; see "Plans"
>
> plan text

## You · 14:58

prompt text

## Claude · 14:58

reply text

> **Yes, and manually approve edits** · Ready to code?

_(cancelled)_
```

- `chat:append_block(text)` removes trailing empty lines, then adds a blank line, the text, a blank line, and an empty line. Streamed text goes into that final empty line.
- `chat:append_text(text)` adds text at the end. It is collected and written by `Chat:flush_text()` at most every 50 ms; `Chat:modify()` and `Chat:save()` flush it first, so the order of writes is kept. Every buffer change costs a treesitter reparse, and chunks come in bursts: per-chunk writes lagged input by ~45 ms on average (worst ~0.8 s) at 100 chunks/s; now it's ~1.5 ms (worst ~26 ms).
- All transcript changes go through `chat:modify(fn)`. It turns `modifiable` on for the change, refreshes the spinner, and keeps the chat window at the end while it follows (`keep_following`).
- Streaming goes through `chat.stream`: the format's converter (`format.converter()`), the raw text of the line not finished yet, and how many buffer lines its conversion takes at the end. Finished lines are converted once (`:line`), the unfinished one is redone on every flush (`:preview`, which leaves the converter's state alone). `Chat:finish_stream()` converts the last line for good and closes open blocks (`:finish`); `append_block` calls it first, and so does the end of a turn. For markdown the converter returns lines as they are, except tables (see "Tables").
- Turns copied from the native CLI use `## You (native)` / `## Claude (native)` (org: `* You (native)`).

## Tables

The agent writes markdown tables with cells as wide as their text. Both formats write them aligned, as Org and markdown formatters do: every cell of a column padded to the widest, so the `|` line up (`format/table.lua`, `M.format(rows, { prefix, style, cell })`).

- **While streaming:** the converters (`format/markdown.lua`, `format/md_to_org.lua`) collect the rows of a table (lines from a `|`, after the indent and `>` markers) and write them once the table ends: at the first other line, or at `:finish()`. Until then `:preview()` shows the finished rows aligned, and the row still arriving laid out like them (`tables.format_row(row, layout)`, with the `layout` that `tables.format` returns): each cell that has its closing `|` is padded to its column, the cell still being written is shown as it is so far (`took_row` tells that `:line()` took the arriving line into the table, so `preview` takes it back out). A finished row then only moves when it is wider than its column, which can't be known earlier. Before, the arriving row was aligned with the rest, and the table shifted with every chunk as its cells grew and as half-written markup (`**b` before its closing `**`) counted as text: 21 shifts in 95 updates for a 6-row table. Then it was shown raw until its line ended, which made every row reformat once when it was finished. Measured on two tables: rows reformatting as they finish 4 → 1 and 2–5 → 1–2.
- **Only real tables:** rows without a delimiter row (`|---|`) under the first one are written as they came. Lines in code blocks are never touched (the markdown converter tracks fences for that).
- **Widths are what the window shows.** With `'conceallevel'` set, markup is hidden, so it isn't counted: in markdown, emphasis and code markers, link brackets and URLs, the `\` of escapes and the common entities (as in Neovim's `markdown_inline` highlights query); in org, link brackets and targets, `\vert{}` (shown as `|` by org-lsp), and emphasis markers when Org hides them. That is `org_hide_emphasis_markers` in the config (nil: nvim-orgmode's setting when it is loaded, else false); this setup sets `true`, as `~/.config/org-lsp/config.toml` does. Display widths come from `strdisplaywidth`, so wide characters count double.
- **Cells:** split at unescaped `|`. In org each cell is converted on its own (so emphasis can't run across a `|`), and an escaped `\|` becomes `\vert{}`, as org has no escape for it.
- **Alignment:** markdown keeps the delimiter row's (`:--`, `:-:`, `--:`), and the delimiter row is rewritten to the column widths. Org aligns as Org does: right when most cells of a column are numbers (`org-table-number-regexp`'s common forms), left otherwise, with a `|---+---|` rule, so aligning the table again in org-lsp changes nothing.
- Checked on screen (pynvim with an attached UI, the real config with org-lsp): bold, links, code, an escaped pipe, underline/strike, wide characters and emoji line up in both formats.

## Formats

`format = 'markdown'` (default) or `'org'` in `setup()` sets the format of new session files; a profile can set its own `format` (`agents = { claude = { format = 'org' } }`). An existing file keeps its format: `format.for_file()` goes by the extension (`.md`, `.org`), so resume lists both and they can be mixed. `session.format` is the format module of the session, used by `chat`, `permission`, `mcp/tools` (ask_user answers) and `session` (headers, asides, native turns).

The same session in org:

```org
#+title: Fix resize of floats
#+agent: claude
#+session_id: <uuid>
#+cwd: /path
#+created: 2026-11-27T15:30:07
#+startup: showeverything

* Plan [2026-11-27 Fri 15:31] · revision 2 [2026-11-27 Fri 15:40]
** Plan title
1. step

* You [2026-11-27 Fri 15:30]

prompt text (written in org: the prompt buffer is org too)

* Claude [2026-11-27 Fri 15:30]

reply text, converted from markdown

#+begin_quote
*Yes, and manually approve edits* · Ready to code?
#+end_quote

/(cancelled)/
```

- Timestamps are inactive (`[...]`), with English day names (`os.date('%a')` follows the locale).
- `#+startup: showeverything` keeps org-lsp from opening the transcript folded. `metadata_read` reads every `#+key:` line at the top (keys lowercased), so `startup` is a field too.
- Claude always writes markdown. `format/md_to_org.lua` converts it line by line while it streams: headings one level deeper (`#` → `**`, under the turn heading), fences → `#+begin_src lang` / `#+begin_example`, `>` quotes → `#+begin_quote`, `*`/`+` bullets → `-`, tables → aligned org tables (see "Tables"), `---` → `-----`, `**b**` → `*b*`, `*i*`/`_i_` → `/i/` (only between non-word characters, so `snake_case` and `2*3*4` stay), `~~s~~` → `+s+`, `` `c` `` → `~c~` (`=c=` when it has a `~`), links → `[[url][text]]`. Code, links and URLs are protected from the emphasis rules. Lines in a source block that start with `*` or `#+` get a `,` in front (org's escape). Plans and native replies are converted with `md_to_org.convert(text)`.
- Highlighting comes from org-lsp (semantic tokens) in the transcript. org-lsp only attaches to buffers without a `buftype`, so the prompt has its regex syntax (`syntax/org.vim`).
- `:Agent log` and the question floats stay markdown in both formats: they show the agent's own text.
- Measured before building it (2k-line session, 17k-line log): opening and streaming cost about the same as markdown (after the markdown fixes); org streams with about half the input lag at 17k lines, but its highlighting arrives a little later (asynchronously from the LSP).

## Gotchas

- `vim.json.encode({})` produces `[]`. Use `vim.empty_dict()` wherever JSON needs an empty object (MCP capabilities, schemas with no `properties`).
- JSON is decoded with `luanil`, so `null` becomes `nil`. An empty object decodes to `vim.empty_dict()`, which is why the log shows it.
- The `env` option of `vim.system` and `jobstart` adds to the current environment rather than replacing it, unless `clear_env = true`. `jobstart` sets `NVIM` in the child even with `clear_env`.
- In zsh, `claude` is an interactive function that asks which account to use. Running the argv `{ 'claude', ... }` with `jobstart` or `vim.system` runs the binary in `~/.local/bin` instead, which is what we want. The account comes from `CLAUDE_CONFIG_DIR` in the profile's env.
- Agent stderr goes to the log only, because the Claude adapter writes debug output there. Anything the user should see arrives as a notice in the transcript (see the ACP section above).
- **Auto mode:** the "Auto mode is unavailable for your plan" error was seen with adapter 0.36.1 and its old bundled CLI. If it happens again, the CLI's message should arrive as a notice in the transcript. `set_config_option` itself returns success, so the statusline may say `auto` even when the CLI refused it.
- `MCP_TOOL_TIMEOUT` is set to 24h in the Claude profiles because `ask_user` waits for a person.
- Every callback from the agent or the TCP server is wrapped in `vim.schedule`, so handlers can use any API.
- Style: stylua with the repo-root `stylua.toml`. Run `stylua --config-path stylua.toml <files>` from the repo root, because inside `nvim/` stylua doesn't find the config.

## Testing headless

Every end-to-end check was done with headless Neovim and the real agent. The template:

```lua
-- test.lua, run from nvim/:
--   SCRATCH=/some/tmp nvim --headless -u init.lua -c 'luafile test.lua' -c 'qa!'
require('partials.custom_plugins.agent.config').options.dir = vim.env.SCRATCH .. '/sessions'
-- Optional: answer every question automatically
require('partials.custom_plugins.agent.question').ask = function(spec, cb)
  print('QUESTION', spec.title)
  vim.schedule(function() cb({ index = 1 }) end)
end
local session = require('partials.custom_plugins.agent.session')
-- session.start skips the trust check, so point cwd at a scratch dir
local s = session.start({ profile = 'claude', cwd = vim.env.SCRATCH })
vim.wait(30000, function() return s.status == 'idle' or s.status == 'error' end, 200)
s:send('Reply with just: ok')
vim.wait(60000, function() return s.status == 'idle' end, 500)
print(table.concat(vim.api.nvim_buf_get_lines(s.chat.buf, 0, -1, false), '\n'))
print(table.concat(s.log.lines, '\n'))
s:close()
```

- Headless runs still write prompt history to `~/.local/share/nvim/agent/history.json`. Delete it afterwards.
- Every real run adds a session to the account's Claude history in `~/.claude/projects`.
- To test the MCP server without an agent, take the port and token from `server.url(1)` / `server.token(1)`, then `curl -X POST <url> -H 'Authorization: Bearer <token>' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'`.

Already checked this way:
- streaming into the file
- hidden tool calls
- the `ask_user` round trip
- plan approval with the plan as context
- the write permission with a diff
- cancel
- the native handoff round trip
- resume without duplicates
- `/` completion
- the `<C-s>` and `<C-p>` keymaps
- configured `buffer_keymaps` overrides (replacing, disabling) with matching winbar/footer hints
- normal mode `<Up>`/`<Down>` history cycling from any line, with the draft restored
- the 5h reset countdown in the statusline
- usage persisted across restarts: a resumed session shows its context before any prompt, and a new session shows the profile's limits
- the log with the real agent: live (prompt, Read and Bash calls with input and output, reply) and rebuilt after a resume, with the buffer matching its lines
- prompt completion: `agent_lsp` giving `@path` and `/command` in markdown and org prompts (with `org_lsp` attached), next to `buffer_lsp` buffer words; fuzzy `@path` (`@custom_plugins` at any depth) and `/command` (`/rev` → `/code-review`), `../`, `~/` and absolute paths, and the client keeping every item with `fuzzy` in `completeopt` (only the prefix matches without it)
- the transcript winbar (only that window, gone after `:enew`)
- the screen itself (`screenstring`) at 105×18 and 160×45 with the user's config (ui2, `scrolloff=8`): last line right above the float, statusline visible below it
- the prompt float: position and size, last line above the float after streaming, reopen and `G` (`CursorMoved` fired by hand headless), resize (`WinResized` fired by hand), closing with the transcript, and padding removed on close
- the three statusline parts, `Manual` shown as mode, and the chat statusline (`statusline_agent`) with the transcript or prompt focused, while normal files keep the usual statusline
- the float keys
- the trust prompt; trust per exact folder with symlinks resolved, the project's Claude config shown (a git root's settings and hook scripts for a subfolder), a changed hook asking again, "No" not starting the session (headless, `question.ask` stubbed, `XDG_DATA_HOME` pointed at a scratch folder)
- the Snacks preview path, `usage_text` with a real `_claude/rateLimit` payload, `:w` in the prompt sending it, and `:qa` with a draft in the prompt
- per-profile folders: a profile with its own `dir`, new files in the profile folder, and the resume listing across folders sorted by date, skipping non-session files
- rename (before and after the first prompt, no leftover buffer); the `title` header in both formats: a given name, one made from the prompt (cut at 60), a rename updating header and file, the same title again (header only), an older org file without `title` that has a plan (title added first, plan still found); `:Agent new` with stubbed pickers: a name, empty (from the prompt), `<Esc>` (no start), `:Agent new claude` (no question); picker lines with stubbed pickers: resume (titled org and markdown files across profiles, a title over 50 cut, an older file titled from its file name) and sessions (current titled session, unnamed new session without trailing spaces), the queue count in the statusline, and `d`/`<CR>` in the queue float
- plan in the centered float and at the top of the file, a revision replacing it in place, and `jump_to_plan` (with a fake session)
- float sizing: small question, 200-line plan (capped at 50% height), a long wrapped line (capped at 50% width), an 80-column editor (40 wide); resizing with an open question (160×45 → 100×30 → 220×60, attached UI): a question and a 200-line plan follow, and so does the queue float
- resume listing: every profile with the label column, also from inside a chat
- the Snacks resume picker opening without errors
- plan approvals in both formats with a stubbed `question.ask`: empty input with no text yet (the "no plan" note), the plan only in the reply, a repeat without new text (same plan, no new revision), a revised reply (revision 2), the plan in `rawInput` (revision 3), a resumed session (plan read back from the transcript), and a non-plan request with empty input (no context)
- following the end, in both layouts and both formats (pynvim with an attached UI, a fake session `{ key, format, cwd, profile_name, activity }` passed to `Chat.new`, streamed text through `append_text`/`flush_text`): the end kept visible while streaming with focus in the prompt or the transcript; `10k`, `normal! <C-y>` (the user's config maps `<C-y>`) and the mouse wheel (`nvim_input_mouse`, with focus in the prompt and in the transcript) stopping it, with `topline` and the cursor unchanged by later chunks; `G` and `show_end` following again; a smaller transcript window still at the end. Earlier, with a stubbed `client.request`: the end visible after each send, including a queued one. Sending adds to the real prompt history, so the test prompts had to be removed from it afterwards
- the float's statusline turning active again when focus goes straight from a normal window to the prompt (pynvim with an attached 160×45 UI, recording what `statusline.setup()` returned for the transcript window; `screenstring()` can't read float grids)
- the float layout with a fake profile (`cmd = { 'false' }`) at 160×45: float size, zindex and statusline row, prompt float attached at the bottom of its text area, swapping sessions in one float, toggle, `:edit` in the float moving the file to a normal window, reopening from another tab, `:Agent sessions` (stubbed picker, and the real Snacks one opening above the float), resize to 100×30, the user's `statusline_agent` drawn in the float, and `hide_float_over`
- notification sending and focus filtering (with `vim.system` stubbed out)

Not checked:
- the floats and layout in a real UI (the prompt float in particular, and the float layout)
- the interactive `:Agent native` terminal
- real desktop notifications with a running agent

## Agent environment

The agent and every command it runs would otherwise inherit Neovim's whole environment. That includes API keys, `SSH_AUTH_SOCK` (your ssh key: push to any repo, log in to any server), and `NVIM`: the address of this Neovim's socket (Neovim sets it in every child process). With it, `nvim --server $NVIM --remote-send …` drives the editor, so the agent could answer its own permission prompts, switch itself to `bypassPermissions` or run Lua, without any permission check.

So the agent starts with only what it can't work without, and asks for anything else:

- **`env_keep`:** `config.agent_env(profile)` keeps only these names from Neovim's environment (`vim.fn.environ()`), an allow-list of whole-name Lua patterns: `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `TZ`, `LANG`, `LANGUAGE`, `LC_*`, `TERM`, `TERMINFO`, `COLORTERM` and the `XDG_*` folders. Then the profile's `env` is added. A list given in `setup()` replaces the default.
- **`request_env(names, reason)`:** the MCP tool for anything else (`SSH_AUTH_SOCK` for git over ssh, `WAYLAND_DISPLAY`, `DBUS_SESSION_BUS_ADDRESS`, an API key). It always asks the user ("Environment request": yes for this turn / yes until the session stops / no), in every mode, auto and bypass included: the prompt is in the tool, not in Claude's permission check, which is why the tool is in `allowedTools` (no second prompt). Names not set in Neovim are reported without asking; `NVIM` is never handed out. The decision is written to the transcript and the log.
- **Values never reach the AI:** a grant writes the values to a file only the user can read (`envgrant.lua`), and the tool returns only its path. The agent runs `. <file> && <command>`. The values aren't in its context, Claude's session logs or the transcript (as long as it doesn't print the file; the tool description and the system prompt tell it not to). Turn grants end with the turn, session grants when the session stops or fails, and the file goes with them.
- **System prompt:** `config.lua` appends a hint that the environment is minimal and that `request_env` is the way to get more.
- `acp.lua` spawns with `clear_env = true`, so `agent_env` is the whole environment. `native.lua` does the same, but `jobstart` puts `NVIM` back even with `clear_env`, so the command runs through `env -u NVIM`.
- **`~/.zshrc`:** Claude's Bash tool runs commands with a snapshot of the user's shell, so whatever `.zshrc` exports comes back in them (seen: `EDITOR`, `BAT_THEME`, `KEYTIMEOUT`, the `fnm env` setup, so node works without `FNM_*` in `env_keep`). `zsh/zshrc` therefore skips `~/.zsh_secret` and `keychain` when `$CLAUDECODE` is set (Claude sets it in its shells). Don't export secrets from `.zshrc` outside that guard.
- **Limits:** this keeps honest use behind a question; it doesn't stop a determined agent. Sockets are at guessable paths (Neovim's in `$XDG_RUNTIME_DIR`, `/run/user/<uid>/bus`, `/run/user/<uid>/wayland-1`, keychain's ssh agent under `~/.keychain/`), and secret files can be read. Only a sandbox that blocks Unix sockets and those reads closes that.

## Trust

Before a session starts, `trust.check` asks whether the folder is trusted ("Trust this folder?"). A trusted project's Claude config runs outside the sandbox: hooks, MCP servers, and settings that can loosen permissions or the sandbox. So:

- **The question shows that config:** `.claude/settings.json`, `.claude/settings.local.json`, `.mcp.json` and every file under `.claude/hooks/`, of the session folder and of its git repository's root when that is another folder (`trust.project_config`). Each file in full (cut at 200 lines), in a fence longer than any backtick run in it. With `must_read`, so "Yes" only works once the end was in view. Without any config it says so.
- **Exactly this folder:** `trust.key` normalizes and resolves symlinks, and there is no inheritance: a trusted folder doesn't trust its subfolders, and the folders Claude itself trusts (`.claude.json`, which covers subfolders) don't count. A link named like a trusted folder is checked as the folder it points to. There is no "trust the parent folder" option any more.
- **Trust is for the config you saw:** `trusted.json` (`stdpath('data')/agent/`) stores `[folder] = { config = <sha256 of the config files' paths and contents>, trusted_at }`, the fingerprint of what the question showed. When the config changes (a `git pull` adds a hook, a file is edited or removed), the next session asks again: "Claude config changed: trust it?". Entries of the older format (`true`) don't count.
- **`:Agent trust`** asks the same question for the current folder; **`:Agent untrust`** removes it.
- The agent can't make itself trusted: `trusted.json` is outside the sandbox's writable folders and denied to Claude's file tools (see "Sandbox").

The cost is one question the first time an agent starts in a folder, and one when its Claude config changes.

## Sandbox

Claude Code's own sandbox (bubblewrap on Linux) runs every shell command of the agent in an OS-level jail. It is configured in each account's `settings.json` (`~/.claude/`, `~/.claude-work/`), not in the plugin. They are kept outside this repo, in a private setup folder with an installer. The adapter loads user, project and local settings like the CLI, so `:Agent` sessions, `:Agent native` and `claude` in a terminal behave the same. What is set:

- `enabled`, `failIfUnavailable` (no bubblewrap: refuse instead of running unsandboxed), `autoAllowBashIfSandboxed` (sandboxed commands don't ask).
- Writes: the project and `/tmp`, plus `~/.npm`, `~/.cache/yarn`, `~/.cache/go-build`, `~/go/pkg`. Not all of `~/.cache`: Neovim's compiled Lua (`~/.cache/nvim/luac`) is code it runs.
- Network through the sandbox proxy: GitHub and npm registries allowed; other domains ask in Manual mode and go to the classifier in auto mode. The adapter forwards those questions as `SandboxNetworkAccess` permission requests.
- Unix sockets blocked (seccomp): Neovim's socket, D-Bus, Wayland, the ssh agent. This is what keeps the agent away from `nvim --server`.
- `credentials.files` deny: `~/.ssh`, `~/.gnupg`, `~/.zsh_secret`, both `.credentials.json`, `~/.config/gh/hosts.yml`, `~/.docker/config.json`, the Firefox and Chrome profiles.
- Account isolation (`filesystem.denyRead` plus matching `Read(…/**)` deny rules for the file tools): each account can't read the other account's config folder, session files and code folders (the paths are local, in the private setup), and neither reads the plugin's `~/.local/share/nvim/agent` (prompt history shared by both). Reads are otherwise open, and GitHub is an allowed domain, so without this a prompt-injected agent could push one account's code to an attacker's repo. A denied folder is an empty tmpfs inside the sandbox: `test -r` still succeeds, check with `ls -A` instead.
- Project Claude config: `Edit`/`Write` are denied for `**/.claude/settings.json`, `**/.claude/settings.local.json`, `**/.claude/hooks/**` and `**/.mcp.json`. Those make Claude run code outside the sandbox (hooks, MCP servers); the sandbox already keeps shell commands from writing them, and `.git/config` and `.git/hooks`.
- `excludedCommands`: `docker` (it needs its socket); it runs outside the sandbox through the normal permission flow. Only a command that is docker alone: `docker --version && other` stays sandboxed as a whole.
- `permissions.ask` has `Bash(dangerouslyDisableSandbox:true)`: leaving the sandbox asks in every mode, auto and bypass included. `permission.lua` marks those requests ` (unsandboxed)`.
- Not covered by the sandbox: Claude's Read/Edit/Write tools, MCP servers, hooks and the statusline. The `permissions.deny` rules in the same files cover the file tools.
- Inside the sandbox, protected paths that don't exist show up as placeholders (character devices) in the project: `git status` lists `.bashrc`, `.zshrc`, `.gitconfig`, `.mcp.json`, `.claude/…` as untracked. They exist only inside the sandbox; an agent must not `git add -A` them.
- Expect approvals for: git over ssh (`request_env` for `SSH_AUTH_SOCK`, then the unsandboxed run), `gh` (its token is hidden), installs from other registries.

## MCP server limits

`mcp/server.lua` listens on localhost, where any process can connect. Before the token is checked, a client must not be able to hang Neovim or make it hold much data. An earlier version parsed the whole request first; a negative `Content-Length` made `buffer:sub()` count from the end, and the parse loop never ended.

- The token is checked as soon as the headers are in, before any body is read. It must be the token of the session in the path (`/mcp/<key>`). A wrong or missing token, another session's token or an unknown session gets `401` and the connection is closed.
- Headers: at most 16 KB (`431`). The request line must be `<METHOD> /<path> HTTP/1.x` (`400`).
- Body: `Content-Length` must be plain digits (`400`, also for negative or hex values), at most 16 MB (`413`), since `show_diff` carries a whole file. `Transfer-Encoding` is refused (`501`).
- A refused request is answered and the connection closed.
- Idle timeout: 60 s without data closes a connection, but only when no request on it is waiting for its answer. `ask_user` can wait for the user for hours.
- At most 64 open connections.
- Received chunks are kept in a list and joined only when the whole request may be in, so a large body isn't copied once per chunk.

## MCP tool permissions

The goal is the CLI's behaviour for our own MCP tools:

- **Which tools ask:** `config.safe_nvim_tools` is passed as `allowedTools`. Everything else (`open_file`, `show_diff`, `set_quickfix`) goes through Claude's normal permission check, so it asks in the permission float unless a rule or the mode allows it.
- **No URLs:** Neovim treats `scheme://` names as special buffers, and `:edit term://cmd` runs `cmd`. The tools refuse anything matching `^%a[%w+.-]*://` (`tools.resolve`), also in bypass mode and after "don't ask again", so an allowed tool can't become a way to run commands. `set_quickfix` checks every item, because jumping to a `term://` entry would run it too.
- **Files outside the project:** like the CLI's `Read` tool, `open_file` and `show_diff` ask ("File outside the project", Yes/No) for a file outside the session folder, even when the tool itself is allowed. Not in `bypassPermissions` mode. `show_diff` needs it too: its tab becomes the editor window, which `get_editor_context` reads. Paths are normalized and symlinks followed, so `a/../../x` or a link in the project can't slip out. A file that doesn't exist yet is resolved through its deepest existing folder (`project/link/new` with `link -> /etc` is `/etc/new`); a dangling symlink is refused.
- **No double prompt:** when the user allows an `mcp__nvim__*` call in the permission float, `permission.lua` passes its `rawInput.path` to `tools.approve()`. The tool's own outside-the-project question is then skipped for that path, once.
- `open_file` also needs a readable regular file; `show_diff` a regular file or a new one. Opening a named pipe (FIFO) would hang Neovim.

## Known gaps and ideas

- Not implemented:
  - Sending images in prompts.
  - A stdio bridge for agents without HTTP MCP. It was planned as `nvim --headless -l mcp/bridge.lua`, relaying stdio to the HTTP server.
- Agents that only send the older `modes`/`models` fields get them converted to config options in `Session:set_config_options`. Those options are switched with `session/set_mode` / `session/set_model`, which was only exercised by a gemini handshake test, back when there was a gemini profile.
- In `question.lua` a long context (plan, big diff) and the options share one scrolling float. The cursor starts at the top; `1`–`9` pick without scrolling down.
- `show_diff` is review-only: it never changes the file.
