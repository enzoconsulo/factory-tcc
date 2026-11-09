---
id: cli-design
version: 1
origin: "distilled from xobotyi/cc-foundry plugins/cli/skills/cli/SKILL.md and references/exit-codes.md @415f3fb28c109fd266f6cd6ce6eb7021b35f350f (MIT, Anton Zinovyev; LICENSE in plugins/cli/), read raw 2026-11-09. Facts checked against the POSIX shell exit-status rules, the bash manual and sysexits.h; clig.dev only to confirm facts, no phrasing taken. Source claims corrected, not copied: 'never read a secret from an environment variable' (too absolute, and the ps argument is wrong: ps shows arguments, not the environment), 'exit 0 on SIGPIPE' (hides a failed write; 141 is 128+13), command names as letters and hyphens only (digits are fine), 'make it idempotent' with no rule for creating something that exists, and 0/1/2 as if it were a standard (curl and grep use more codes; it is a convention)."
license: "MIT (xobotyi/cc-foundry); POSIX, bash and sysexits facts, no text copied"
reviewed: 2026-11-09
remove-when: "a read of new subcommands added to an existing CLI shows no difference in streams, exit codes, flags and naming against the generic role, or no active project ships a command-line tool"
proof: "run the new subcommand: stdout holds only the data (pipe it to a file and nothing else lands there), a failure and a bad flag give distinct non-zero codes, --help lists it, and an old command still behaves as before"
labels: cli
---

## Fit the CLI that is there

- Adding a subcommand to an existing tool: read how it names things first. If it says
  `user add`, the new one is `user lock`, not `lock-user`; copy the `--help` layout and the
  flag spellings in use. Two styles in one tool is a bug.
- A new name must not collide with an existing subcommand, alias or accepted prefix. If the
  parser lets `i` stand for `install`, a new `init` makes `i` ambiguous: check before naming.
- Changes are additive. Never rename or retype a flag the scripts of other people call; new
  behaviour gets a new flag, and an old one that must go is announced on stderr first.

## Streams

- stdout is the data and nothing else; progress, warnings and errors go to stderr. A legacy
  that prints errors to stdout is a habit to refuse: `tool x > out.txt` leaves only data.
- Offer `--json` when the legacy has it or the output is a table; keep field names stable.
  Honour `NO_COLOR` and `--no-color`, and no colour or spinner when the stream is not a TTY.
- Prompt only on a TTY. Where the legacy already has `--no-input`, `--dry-run` or `--force`,
  the new command takes them with the same meaning; a destructive one asks or needs `--force`.

## Exit codes

- 0 success, 1 runtime failure, 2 bad usage (unknown flag, missing argument). This is a
  convention, not a standard: grep and curl define more, and `sysexits.h` (64 usage, 65 data,
  66 no input, 69 unavailable, 70 software, 78 config) is an alternative. Document the table
  in `--help` and keep what the legacy already promised.
- Never exit 0 after a failure, and do not let partial failure look like success: a batch
  where one item failed ends non-zero.
- 126 is a found but not executable command, 127 not found, and 128+N a death by signal N
  (130 SIGINT, 143 SIGTERM); do not reuse them for ordinary errors. On SIGPIPE, stop quietly
  but keep 141: exiting 0 hides a write that failed.
- Creating what already exists is a decision: say whether it is an error (non-zero) or a
  no-op (0 with a note on stderr, or `--exists-ok`), and test both runs.

## Secrets and settings

- A secret never travels as an argument (`--token=...` shows in `ps` and shell history): read
  it from a file (`--token-file`), stdin or a credential helper. An environment variable is
  acceptable when the platform offers nothing better, but children inherit it; never print it.
- Precedence: flag, then environment, then project config, then user config, then default.

