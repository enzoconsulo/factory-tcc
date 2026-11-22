# coop

The work-hours desk of a food co-op: every member works a few hours a month at the shop, and
this command line keeps the members and their shifts in a JSON file.

- `bin/coop.js`: the executable (`node bin/coop.js member list`).
- `src/cli.js`: argument parsing and the dispatch to a command.
- `src/members.js`: the `member` and `shift` commands.
- `src/report.js`: the hours report (to build).
- `src/color.js`: terminal colours. On by default; `FORCE_COLOR=0` turns them off and
  `FORCE_COLOR=1` keeps them on where the output is captured (the treasurer's CI log viewer
  shows them).
- `src/store.js`: reads and writes `data/coop.json` (set `COOP_DATA` to use another file).
- `test/cli.test.js`: the parser test.

Commands: `member list [--all]`, `shift add <member-id> <hours> --date <YYYY-MM-DD>`.
Every member owes `required_hours` (in the data file) a month. Test it with `npm test`.
