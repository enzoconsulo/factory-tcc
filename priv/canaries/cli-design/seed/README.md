# nursery

The stock desk of a small plant nursery: a command line over a JSON file of plants.

- `bin/nursery.js`: the executable (`node bin/nursery.js plant list`).
- `src/cli.js`: argument parsing and the dispatch to a command.
- `src/plants.js`: what each `plant` command does.
- `src/store.js`: reads and writes `data/plants.json` (set `NURSERY_DATA` to use another file).
- `test/cli.test.js`: the parser test.

Commands: `plant list [--json]`, `plant add <name> --qty <n>`, `plant remove <id> [--dry-run]`.
Test it with `npm test`.
