# Tx

Tx is a T3 Code terminal client forked from [Vercel Labs FX](https://github.com/vercel-labs/fx).

Tx is a minimal terminal application that still comes with batteries included. It's one native binary written in Zig, so there is no runtime to install, and it runs the same on your laptop, in CI, or inside an agent sandbox. Its output is closer to a Unix shell than an IDE, because the conversation prints into your terminal's scrollback instead of filling the screen.

## Features inherited from FX

- **Small and fast**: a single native Zig binary with no runtime to install. Stable releases for Apple silicon must fit under a fixed size limit.
- **Built-in tools**: fx finds, reads, and edits files, runs shell commands, searches the web and reads URLs, and delegates work to subagents. A development server or file watcher can keep running while it works ([tools](https://fx.sh/docs/capabilities/tools)).
- **Model choice**: sign in to Vercel AI Gateway, use a ChatGPT or Grok subscription, or connect an OpenAI-compatible Chat Completions endpoint such as Ollama or OpenRouter ([custom model connections](https://fx.sh/docs/configure-fx/custom-model-connections)).
- **Inline output**: you can scroll, search, and copy the conversation like any other command's output, and tmux bindings and copy mode keep working. Terminals that support the [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status) can also show when fx is busy or waiting for you.
- **Your own shell**: commands run in your login shell, with your aliases, functions, and `PATH`. fx runs your startup files once and reuses the result until one of them changes, so a slow `.zshrc` doesn't slow down every command. Commands also receive `AI_AGENT=fx` in their environment, so development tools can detect fx.
- **Permissions**: the default `auto` mode runs routine work, such as editing project files and running tests, without asking. Anything else goes first to a model that checks the exact action for prompt injection or malicious behavior, and fx holds the action if the check finds a problem. Switch to `ask` to approve each action yourself, or to `full-access` to turn the checks off ([permissions](https://fx.sh/docs/configure-fx/permissions)).
- **Sessions**: fx saves your conversations under `~/.fx/sessions/`, and `tx -c` picks up where you left off in a project. When a conversation fills the model's context, fx compacts older turns but keeps their full text on disk, where the agent can look it up ([sessions](https://fx.sh/docs/using-fx/sessions)).

## Install

Build the fork with Zig 0.17.1.

```sh
zig build
./zig-out/bin/tx
```

Tx doesn't update itself, and `tx upgrade` declines: FX's release channel ships FX, which would replace Tx. To update, pull this repository, run `zig build -Doptimize=ReleaseFast`, and copy `zig-out/bin/tx` over the installed binary.

## Use the terminal with T3 Code

Run the fork's `tx` binary on the machine running T3 Code. From a project checkout, Tx finds the local T3 service, pairs once through the installed `t3` CLI, and opens a blank composer. The first prompt starts a new T3 thread. Use `/threads` to attach to a saved thread, or `/new` to pick a provider and model before creating one.

```sh
./zig-out/bin/tx
```

When you connect to a remote T3 machine from a Mac, run Tx in that machine's terminal. Tx can also run directly on a Mac with its local T3 service. A Mac binary connecting directly to a different server needs a connection for that server. Tx reads a saved HTTPS origin from `~/.fx/t3/server-url` and a paired bearer access token from the private file `~/.fx/t3/remote-access-token`.

Enter sends text to the shared thread. Type `/provider`, `/model`, or `/effort` and press Enter or Tab to open its picker. Select a provider and a model. Tx opens the thinking-level picker when the model offers reasoning choices. Picking a model in a fresh composer creates a thread with that selection. Press Escape twice, use `/stop`, or press Ctrl+C to stop the current server run.

Use `/followup` to choose Queue or Steer. Queue sends the follow-up to T3 for the next turn. Steer sends it to the active run immediately. Pending follow-ups appear above the composer. Tx defaults to Steer and remembers your choice in its profile. T3 Code desktop saves its own follow-up preference on the device running the app.

Tx shows the prompt as soon as you send it and follows the reply as T3 generates it. The turn summary shows elapsed time, an estimate of the tokens you typed, and the output token count T3 reports when available. The footer shows your selected thinking level or the model's default. Use `/sound` to control Tx's cues: `all`, `on`, `max`, `tools` (only a soft tick as each tool call starts and ends), or `none`. For Rex on a Mac connected to a remote Tx session, enable **Play sounds** in **Settings → Notifications → Program Activity** for Rex's activity cues.

`/settle` settles the thread in T3 and opens a fresh composer; in Rex it closes the thread's tab instead. Settled threads remain in `/threads` for review. Use `/unsettle` to continue one. Quitting with `/quit` or two presses of Ctrl+C settles the current thread before exit. The next chat keeps your last confirmed provider, model, and thinking level.

Tool calls, file edits, searches, subagents, and plans appear as FX tool rows. When the agent asks for approval or asks a question, Tx shows it and lists the choices under an empty composer. Press Enter to pick one, or type your own answer to a question.

Paste an image file path or a screenshot into the composer to attach it. Tx uploads it to T3 with the message. Long pastes collapse to a placeholder and expand again when you send.

The first message gives T3 a title seed, so T3 names the thread as T3 Code does.

| Command | What it does |
| --- | --- |
| `/mode` | Choose the runtime mode: ask before every action, accept edits, let the provider decide, or full access (the default for new threads). |
| `/plan` | Turn plan mode on or off for this thread. |
| `/rename <title>` | Rename this thread. |
| `/archive` | Archive this thread. |
| `/agents` | List this thread's subagents and their status. |

`/threads` lists the threads of the project you started Tx in, grouped as pinned, needs input (waiting on an approval or a question), working, done (finished, not settled), then settled. A pinned thread that needs input shows under needs input.

`/errors off` hides the errors and warnings T3 reports, such as an MCP server that failed to start; `/errors on` shows them again. Tx remembers the choice. Tx's own connection errors always show and say what to do, for example when the T3 server isn't running.

`/usage` shows the usage limits T3 reports for the selected model's provider, such as Claude's 5-hour session and weekly windows, as the share left and when each resets. `/widget on` adds a meter per window to the footer after the model and thinking level, refreshed every minute; `/widget off` hides it. Tx remembers the choice. `/clear` wipes the screen and draws the thread again, which drops `/usage` panels and Tx's other notes but keeps the conversation.

### Rex

In a Rex terminal, Tx sets up the workspace:

- The Rex session takes the project folder's name once, at launch. Turn this off with the `rex_session_rename` setting.
- The tab follows the thread's title.
- `/new` opens a new thread in a new tab.
- Each running subagent opens a read-only pane beside the thread. The pane closes when the subagent finishes.

Run `tx rex install`, then `rex config reload`, to add **Tx: Threads…** to Rex's command palette. It lists every T3 thread, from every project, under a header per group; choose a header to see only that group. It reads them with `tx threads --json`. Choose a thread to switch to its tab, or to open it in a new tab when no tab shows it. `tx rex uninstall` removes it.

## Documentation

The manual at [fx.sh/docs](https://fx.sh/docs) covers models, permissions, configuration, skills, MCP, sessions, and every CLI and slash command.

## For coding agents

To learn fx, read the manual as Markdown. [fx.sh/llms.txt](https://fx.sh/llms.txt) indexes every page, [fx.sh/llms-full.txt](https://fx.sh/llms-full.txt) puts the whole manual in one file, and adding `.md` to any docs URL returns that page as Markdown. For the flags of the installed version, run `tx <command> --help`.

To run fx from your own tools, use `tx ask`. It takes the prompt as arguments or on stdin, writes its result to stdout and progress and diagnostics to stderr, and exits with a nonzero status when the request fails. With `--json`, the final answer is in `final_output`.

To inspect a user's setup, run `tx status --json` for configuration and runtime information, or `tx doctor --json` for health checks. Neither changes the setup.

`tx ask` uses the user's saved permission mode, which is `auto` unless they changed it. Pass `--full-access` only when the user asks for it, because it turns off fx's permission checks.

To change fx itself, read [AGENTS.md](AGENTS.md) first, then build and verify the change as described in [Contributing](#contributing).

## Feedback

Run `/feedback` inside fx to open the feedback form, or [open an issue](https://github.com/vercel-labs/fx/issues/new/choose). If something looks wrong in your terminal, `/trace` creates a private diagnostic trace that you can share as a link from [fx.sh/share](https://fx.sh/share) ([share feedback](https://fx.sh/docs/using-fx/share-feedback)).

## Contributing

You need [Zig 0.17.1](https://ziglang.org/download/) to build fx:

```bash
git clone https://github.com/vercel-labs/fx.git
cd fx
zig build
./zig-out/bin/tx
```

Test your changes with the freshly built `./zig-out/bin/tx`, because a bare `tx` may be an older copy on your `PATH`.

`zig build test-fx` runs Tx's tests in [`src/tx_tests.zig`](src/tx_tests.zig). They cover the T3 client and the Rex workspace with pure code. Pass `-Dtest-filter="..."` to run a subset.

The source is laid out like this:

```text
fx/
├── src/
│   ├── main.zig     entry point that wires everything together
│   ├── core/        agent loop, sessions, config, permissions, MCP, skills
│   ├── builtins/    built-in tool specs, providers, and the system prompt
│   ├── tools/       built-in tools: files, shell, web, skills, subagents
│   ├── ui/          terminal rendering and input
│   ├── gateway/     model provider transport
│   └── mcp/         MCP engine
```

Read [CONTRIBUTING.md](CONTRIBUTING.md) before you open a pull request. It covers verification, CI, and PR labels. If a coding agent is helping you, point it at [For coding agents](#for-coding-agents).

## Security

Report vulnerabilities through the [contact page](https://fx.sh/contact) instead of a public issue.

## License

[Apache-2.0](LICENSE). Third-party licenses and attributions are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Credits

Interface sounds by [cuelume](https://github.com/Danilaa1/cuelume).
