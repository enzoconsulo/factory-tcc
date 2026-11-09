---
id: cli-design
version: 2
origin: "distilled from xobotyi/cc-foundry plugins/cli/skills/cli/SKILL.md and references/exit-codes.md @415f3fb28c109fd266f6cd6ce6eb7021b35f350f (MIT, Anton Zinovyev; LICENSE in plugins/cli/), read raw 2026-11-09. Facts checked against the POSIX shell exit-status rules, the bash manual and sysexits.h; clig.dev only to confirm facts, no phrasing taken. Source claims corrected, not copied: 'never read a secret from an environment variable' (too absolute, and the ps argument is wrong: ps shows arguments, not the environment), 'exit 0 on SIGPIPE' (hides a failed write; 141 is 128+13), command names as letters and hyphens only (digits are fine), 'make it idempotent' with no rule for creating something that exists, and 0/1/2 as if it were a standard (curl and grep use more codes; it is a convention)."
license: "MIT (xobotyi/cc-foundry); POSIX, bash and sysexits facts, no text copied"
reviewed: 2026-11-09
remove-when: "a read of new subcommands added to an existing CLI shows no difference in streams, exit codes, flags and naming against the generic role, or no active project ships a command-line tool"
proof: "run the new subcommand: stdout holds only the data (pipe it to a file and nothing else lands there), a failure and a bad flag give distinct non-zero codes, --help lists it, and an old command still behaves as before"
labels: cli
---

## Fit the CLI that is there

- Adding a subcommand: read how the tool names things first. If it says `user add`, the new
  one is `user lock`, not `lock-user`; copy the `--help` layout and flag spellings.
- A new name must not collide with a subcommand, alias or accepted prefix: if `i` stands for
  `install`, a new `init` makes `i` ambiguous.
- Changes are additive. Never rename or retype a flag other people's scripts call; new
  behaviour gets a new flag, and a retired one is announced on stderr first.

## Streams

- stdout is data only; progress, warnings and errors go to stderr, even where the legacy
  prints errors to stdout.
- A reused legacy helper may print on stdout: a shared `printTable()` that starts with
  `console.log("Loaded 12 items")` spoils a new `--json` command. Read the helper first; move
  that notice to stderr (legacy return values unchanged) or skip the helper. Test: `cmd --json
  | parse` is one JSON value, and `cmd > out` holds only data.
- Offer `--json` when the legacy has it or the output is a table; keep field names stable.
  Honour `NO_COLOR`; no colour or spinner off a TTY.
- Prompt only on a TTY. Where the legacy has `--no-input` or `--force`, the new command takes
  them with the same meaning; a destructive one asks or needs `--force`.
- If a legacy command that changes data accepts `--dry-run`, every NEW command that changes
  data does too, same meaning: nothing written, exit 0, the change described on the stream
  the legacy uses. Test: run it and assert the data file is unchanged.

## Exit codes

- 0 success, 1 runtime failure, 2 bad usage (unknown flag, missing argument). A convention,
  not a standard: grep and curl define more, and `sysexits.h` (64 usage, 65 data, 66 no
  input, 69 unavailable, 70 software, 78 config) is an alternative. Document the table in
  `--help`; keep what the legacy promised.
- Never exit 0 after a failure; a batch where one item failed ends non-zero.
- 126 is not executable, 127 not found, 128+N a death by signal N (130 SIGINT, 143 SIGTERM):
  not for ordinary errors. On SIGPIPE stop quietly but keep 141; exiting 0 hides a failed write.
- Creating what already exists is a decision: an error (non-zero) or a no-op (0, note on
  stderr, or `--exists-ok`); test both runs.

## Secrets and settings

- A secret never travels as an argument (`--token=...` shows in `ps` and shell history): read
  it from a file (`--token-file`), stdin or a credential helper. An environment variable is
  a fallback (children inherit it); never print it.
- Precedence: flag, environment, project config, user config, default.

