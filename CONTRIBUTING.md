# Contributing to tx

tx is open source and developed in public at [DeepanshuMishraa/tx](https://github.com/DeepanshuMishraa/tx). Pull requests from outside contributors are welcome and go through the same CI checks. Only maintainers can push branches to the repository, add labels, or start optional CI runs. Outside contributors work from a fork, and a maintainer handles those steps for them.

Code conventions live in [AGENTS.md](AGENTS.md): which module owns which behavior, how tx uses Zig 0.17, how permissions and tests are structured, and the rules coding agents follow. Read it before you change code, whether you write the change yourself or with a coding agent.

## Report a problem

Run `/feedback` inside tx to open the feedback form, or [open an issue](https://github.com/DeepanshuMishraa/tx/issues/new/choose) with the bug report template. Describe what you did, what you expected, and what happened instead. If something looks wrong in your terminal, run `/trace` to create a private diagnostic trace. Zip the trace file and attach the `.zip`; GitHub does not accept `.jsonl` files. Issues are public, so review the trace and remove secrets before you post it.

Report security vulnerabilities privately through [GitHub security advisories](https://github.com/DeepanshuMishraa/tx/security/advisories/new), not in a public issue.

## Set up a checkout

You need:

- [Zig 0.17.1](https://ziglang.org/download/), the version CI builds with. Check `zig version` before you build. Zig 0.17.0 still builds tx without a warning, but CI tests only 0.17.1, and the PGSO pipeline stops on any other version. A Zig older than 0.17 fails inside `build.zig` with errors such as `no field or member function named 'poisonCache'` that don't mention the version.
- [Bun](https://bun.sh) and [tmux](https://github.com/tmux/tmux) for the end-to-end tests.
- [hyperfine](https://github.com/sharkdp/hyperfine), if you want to run the startup benchmark locally.

The unit tests and most end-to-end tests don't call a model. To try a change that does, sign in as the [README](README.md#quick-start) describes or set `AI_GATEWAY_API_KEY`.

Clone the repository, or your fork if you're an outside contributor, and build tx:

```bash
git clone https://github.com/DeepanshuMishraa/tx.git
cd tx
zig build
./zig-out/bin/tx
```

Test your changes with `./zig-out/bin/tx` from your checkout. A bare `tx` runs whichever copy comes first on your `PATH`, which is usually an installed release that doesn't include your change.

tx keeps its settings and sessions in `~/.tx`, and on macOS it stores API keys and OAuth credentials in your Keychain. To try a change against an empty profile without touching your own, give tx a temporary home directory and turn off Keychain storage:

```bash
HOME="$(mktemp -d)" TX_DISABLE_KEYCHAIN=1 ./zig-out/bin/tx
```

## Make a change

Start each change from the latest `main`, and keep each pull request to one change. Put unrelated formatting, renames, and cleanup in their own pull requests, so each one can be reviewed and reverted on its own.

Before you build a feature, answer the questions in the [Adding a Feature](AGENTS.md#adding-a-feature) section of AGENTS.md. They ask which module owns the behavior, what its typed contract is, whether it needs persistence or JSON output, which docs and tests land with it, and how its end-to-end tests are classified for PGSO. If you can't answer them yet, settle the design before you write code. Outside contributors can propose a design in an issue first.

These rules apply to every change:

- `src/main.zig` only wires runtimes together. Feature logic and state belong to the module that owns them.
- Sensitive tool behavior goes through the permission system in `src/core/permissions/permissions.zig`. Don't add a path around it.
- tx has no dependencies outside the Zig standard library. Talk to the maintainers before you add one.
- Don't commit generated state from `.tx/`, `.zig-cache/`, or `zig-out/`.
- Don't commit home-directory paths, real team IDs, or personal project slugs. `scripts/check-public-surface.sh` rejects them in CI, so use `/Users/example/` in fixtures.
- Don't document behavior that doesn't exist yet.

If a coding agent helps with your change, point it at AGENTS.md. Any prose the agent writes for your contribution, including pull request titles and descriptions, commit messages, documentation, and issues, must follow the `technical-writer` skill in `.tx/skills/technical-writer/`.

### Add or change a command, flag, or setting

Commands, flags, settings, environment variables, slash commands, and `--json` output are what people and scripts rely on, so tx gives them all one shape. Someone who knows git and the Unix command line should be able to guess what a control is called, where it goes, and which source wins when two disagree:

- Each concept has one name, written in each surface's case: `permission_mode` in settings and JSON, `--permission-mode` as a flag, and `TX_PERMISSION_MODE` as an environment variable.
- A subcommand is an action, a flag changes one run and never saves, a setting persists, and an environment variable carries context from CI, a wrapper script, or a test.
- Results go to stdout and diagnostics to stderr, `--json` fields are only added, and a usage error exits with 2.
- A rename keeps the old spelling working with a warning that names its replacement and the release that drops it.

The `tx-cli-shape` skill in `.tx/skills/tx-cli-shape/` has the full rules, the names that are already decided, and a script that lists the controls a diff adds or removes. Read it before you add, rename, or remove a control, and point your coding agent at it too. CI's `python3 -m scripts.check_cli_shape` fails when code reads an `TX_*` variable, compares a flag by hand, or parses a setting that its registries don't list. A new top-level command, a new stable environment variable, or a new project-safe setting needs a maintainer's approval in the pull request.

## Test your change

Run the tests, build Tx, and then use `./zig-out/bin/tx` to exercise the change yourself. The tests cover pure code only, so a passing suite can still miss a startup crash or a rendering regression. Confirm that Tx didn't abort, that stderr is clean, and that the behavior matches what you'll describe in the pull request.

```bash
zig fmt src/ build.zig
zig build
zig build test
```

Tx's tests live in `src/tx_tests.zig`. They check Tx's own rules, the T3 client and the Rex workspace. Add a test there for each Tx rule you change.

### Find data races

`-Dsanitize-thread=true` builds Tx with ThreadSanitizer, which reports two threads touching the same memory without synchronization. The build is slow and large, so install it to its own prefix:

```bash
zig build -Dsanitize-thread=true -p /tmp/tx-tsan
```

## Open a pull request

1. Sign every commit before you push it. `main` accepts only commits with verified signatures, and squash merging is turned off, so a single unsigned commit blocks the merge. GitHub explains how to set up [commit signature verification](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification) with an SSH or GPG key.
2. Push your branch. Maintainers push to `DeepanshuMishraa/tx`. Outside contributors push to their fork and open the pull request against `main`.
3. Open the pull request as a draft once your focused checks pass, so CI starts on it.
4. Write the title as a plain imperative sentence, such as `Restore feedback report file clipboard`. Leave out bracketed prefixes like `[bug]`, because the type goes in a label.
5. In the description, say what changes for users or callers, why it changes, and how you verified it, including what you ran with `./zig-out/bin/tx`.

### Choose a label

Every pull request needs exactly one `type:` label before it merges. Choose the label that matches the main reason the pull request exists:

| Label | Use it when the pull request |
| --- | --- |
| `type: bug` | Fixes incorrect behavior |
| `type: feature` | Adds a new user-facing capability |
| `type: improvement` | Improves existing user-facing behavior |
| `type: docs` | Changes documentation only |
| `type: maintenance` | Changes internal tooling, dependencies, CI, or code structure without changing user-facing behavior |
| `type: release` | Prepares or repairs a release |
| `type: security` | Fixes or hardens a security boundary |

Only maintainers can add labels. Maintainers add the label when they open the pull request and update it if the scope changes. When a pull request mixes kinds of change, the label follows its main purpose. Outside contributors leave the label off, and a maintainer adds it during review. A missing label never holds a pull request in draft.

## CI checks

`.github/workflows/ci.yml` runs on every push: a formatting check, a build, `tx --version`, and `zig build test-tx`. A result counts only for the commit it ran on, so each new push needs a new passing run.

## Mark it ready for review

Mark the pull request ready when all of these hold for its current commit:

1. CI passed.
2. You ran `./zig-out/bin/tx` through the changed behavior.
3. The diff against `main` contains only the files this change needs.
4. The documentation that describes the behavior is up to date.

If CI fails, push the smallest fix to the same pull request and wait for a passing run on the new commit.

## Update the docs

Update the documentation in the same pull request as the behavior it describes:

- The `--help` output comes from the command specs in `src/builtins/commands.zig`.
- `sdk/README.md` documents libtx. Update it when libtx's public behavior or setup changes, as [sdk/AGENTS.md](sdk/AGENTS.md) describes.
- Update this file when build steps, development setup, or collaboration rules change.

Change `README.md` only when one of its statements becomes false, or when a change adds a capability as broad as the ones in its feature list. A new option, command, or environment variable belongs in `--help`.

Don't edit `CHANGELOG.md` or the version in `src/main.zig`. Maintainers write the changelog when they prepare a release.

## Releases

Maintainers prepare each release in a pull request that bumps `pub const version` in `src/main.zig` and adds the new entry to `CHANGELOG.md`. When that pull request merges, the release workflow finds no tag for the new version, builds the binaries for every platform, creates the tag, and publishes the GitHub Release along with the binaries that the install script and `tx upgrade` download. Later pushes to `main` under the same version don't start a release. If a release fails and needs a fix, merge the fix, then run **Actions > Release** on `main` with `validate_only` off. Never create a version tag by hand. The [Releasing](AGENTS.md#releasing) section of AGENTS.md describes the changelog format and release markers.

To check release artifacts without publishing anything, run **Actions > Release** on `main` with `validate_only` enabled. The run builds every target, runs the PGSO qualification, and notarizes the macOS binaries. It creates no tag or GitHub Release, uploads nothing to the CDN, and changes no update channel.

Before you open a release pull request, run that validate-only release on current `main`, the code the release pull request will build on:

```bash
gh workflow run release.yml --ref main -f validate_only=true
```

It takes about as long as a release build. A failure means a PGSO training, behavior, size, or performance gate failed on code that would ship. Fix what failed, run it again, and open the release pull request only after it passes.

Every 30 minutes, the dev release workflow takes the newest commit on `main`, runs the build, the unit tests, the deterministic E2E shards, the MCP conformance baseline, and the SDK WASM, N-API, Node, and Browser jobs on it, and publishes binaries for that commit when they pass. It does not wait for the rest of CI, such as the durable-session model check and the TLA+ models. Run `tx upgrade --channel dev` to follow those builds, and `tx upgrade --channel stable` to go back to tagged releases.

## License

tx is licensed under [Apache-2.0](LICENSE). Unless you state otherwise, a contribution you submit for inclusion in tx is licensed under the same terms, as section 5 of the license describes.
