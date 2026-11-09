---
id: cli-design
version: 3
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
- A new name must not collide with a subcommand, alias or prefix (`i` for `install` vs `init`).
- Changes are additive: never rename or retype a flag scripts call; new behaviour gets a new
  flag.

## Streams

- stdout is data only; progress, warnings and errors go to stderr, even if the legacy
  prints errors to stdout.
- A reused legacy helper may print on stdout: a shared `printTable()` that starts with
  `console.log("Loaded 12 items")` or a title like `Items:` spoils a new command. Read the
  helper first; send that line to stderr (legacy return values unchanged) or write your own
  rows instead of calling it. Test: `cmd --json | parse` is one JSON value; `cmd > out` holds
  only data.
- Plain output of a new command is one record per line: no title, header, count or "nothing
  found" line; an empty result is empty stdout, exit 0. Test: `cmd | wc -l` equals the
  number of records.
- Offer `--json` when the legacy has it; keep field names stable. No colour or spinner off a
  TTY; honour `NO_COLOR`.
- Prompt only on a TTY. Where the legacy has `--no-input` or `--force`, the new command takes
  them with the same meaning.
- If a legacy command that changes data accepts `--dry-run`, every NEW command that changes
  data does too, same meaning: nothing written, exit 0, the change described on the stream
  the legacy uses. The dry-run branch returns BEFORE any write call (check right before the
  save, not just around the message). Test: data file bytes equal before and after.

## Exit codes

- 0 success, 1 runtime failure, 2 bad usage (unknown flag, missing argument). A convention,
  not a standard; `sysexits.h` (64 usage, 65 data, 69
  unavailable, 78 config) is an alternative. Document it in `--help`; keep what the legacy promised.
- Never exit 0 after a failure, nor when one item of a batch failed.
- 126 and 127 (not executable, not found) and 128+N (signal N) are not for ordinary errors.
  On SIGPIPE keep 141; exiting 0 hides a failed write.
- Creating what already exists: an error (non-zero) or a no-op (0, note on stderr); test both.

## Secrets and settings

- A secret never travels as an argument (`--token=...` shows in `ps` and shell history): read
  it from a file (`--token-file`) or stdin. An environment variable is a fallback; never print it.
- Precedence: flag, environment, project config, user config, default.

