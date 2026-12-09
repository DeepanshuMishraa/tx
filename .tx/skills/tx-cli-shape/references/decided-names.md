# Decided names

Names the maintainers already settled. Reuse them; don't add another spelling. "Planned" means not built yet: design toward it, but don't tell users to run it.

## Groups and verbs

| Concept | Name | Status |
|---|---|---|
| List verb | `list`, with `ls` in every group | Partly built |
| Remove verb | `remove`, with `rm` in every group | `remove` built, `rm` planned |
| Sessions | One `tx session` group with `list`, `last`, `resume`, `recover`, and `convert`, also reached as `tx sessions`. `tx session <last\|id>` reads one session | Planned as one group |
| Models | `tx model list`, also reached as `tx models` | Planned |

SKILL.md's table "Built today and planned" says what works today.

## Resume

| Spelling | Opens | Status |
|---|---|---|
| `tx -c`, `tx --continue` | The session you last worked in interactively | Keep |
| `tx -r [last\|<id>]`, `tx --resume [last\|<id>]` | One flag in short and long form. With no value, the session picker, the same list as `/resume`. `last` opens the newest saved session, and an ID opens that one | Keep |
| `tx session resume [last\|<id>]` | The newest saved session (also with no value), or an exact one | Keep |
| `tx ask --resume <last\|<id>>` | Same, for one-shot runs | Keep |
| `/resume` | Inside a session | Keep |
| `tx --resume-last`, `tx --resume-<id>`, hidden `tx resume`, the `--id <id>` forms, `tx ask --resume-id`, `--resume --last` | Duplicates of the above | Removed. Each fails with exit 2 and names its replacement. `tx resume <id> --upgrade-relaunch` stays as the internal restart after an upgrade |

"Newest" includes sessions `tx ask` created; "where I left off" doesn't, because `tx ask` never records the remembered session.

## Permission mode

| Surface | Name |
|---|---|
| Setting | `permission_mode`: `ask`, `auto`, or `full-access` (legacy `yolo` is read until tx 0.0.18, never written) |
| Flag | `--permission-mode <mode>`, with aliases `--ask`, `--auto`, `--full-access`, `--yolo` |
| Env var | `TX_PERMISSION_MODE` |
| Slash command | `/permissions [ask\|auto\|full-access\|reset]` |
| Read-only view | `tx permissions` |

## Scopes

| Word | Means |
|---|---|
| `--global` | The profile, `~/.tx/settings.json` |
| `--workspace` | This folder's entry in the profile |
| `--project` | A committed file in the repo, only for commands that write one (`tx mcp` and `.mcp.json`) |

Removed. `tx mcp --profile` fails with exit 2 and names `--global`. `/allowlist user` and `/allowlist local` are refused with the usage line, which names `global` and `workspace`.

## Settings and their surfaces

| Concept | Name |
|---|---|
| Settings command | `tx config list\|get\|set\|unset\|schema`; `--global`, `--workspace` (list and get), `--show-origin` |
| Generic per-run override | `tx ask --config key=value`, with the keys `tx config set` takes |
| Sound | `sound.turn_end`, `sound.attention_required`, `sound.max` (the older `notifications.*` is read until tx 0.0.18); `/sound on\|off\|max` and `TX_SOUND` are presets for the group |
| Status line | `status_line.*` (the older `statusLine` is read until tx 0.0.18) |
| Experiments | `experimental.<name>`; none today |
| Home | `TX_HOME` (default `~/.tx`) |
| Test hooks | `TX_TEST_*` |
| Release channel | `update_channel`; `tx upgrade --channel <name>` saves it, the way a setter command does |
| Save a default model | `/model` in a session saves it to the profile. `tx config set` refuses the model keys and points there |
| User aliases | `alias.<name>` (planned); there is no `/alias` command until then |

## Accounts

| Concept | Name |
|---|---|
| Sign in, including pasting an AI Gateway key | `tx login [vercel\|codex\|grok]` |
| Paste an AI Gateway API key | `tx login vercel --api-key`; in a session, `/login` offers sign-in or an API key. Removed. `tx setup` fails with exit 2 and names `tx login vercel --api-key`; `/setup` is refused and names `/provider` |
| Choose the active provider | `tx provider <name>`, `/provider` |

## Other

| Concept | Name |
|---|---|
| Shell completion | `tx completion bash\|zsh\|fish` |
| Settings JSON Schema | `tx config schema [--project]`, served at `https://fx.sh/schemas/settings.json` and `https://fx.sh/schemas/fx.json` |
| MCP servers | `tx mcp` (stays the command) |
| Usage and spend | `tx usage`, `/usage` |
| Terminal rendering counters | `/stats` |
| Exit codes | 0 success, 1 failure, 2 usage error |
| Start a session with a first prompt | `tx "<prompt>"`, one quoted argument; after a resume target, `tx -c "<prompt>"` or `tx -r <id\|last> "<prompt>"` |
| Run one request and exit | `tx ask "<prompt>"`; `-p` and `--print` only point to it |
| Versioned JSON | `--json=v2` when a shape must change |
