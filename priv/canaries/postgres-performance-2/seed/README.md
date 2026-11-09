# marketstalls

The till and stall register of a farmers' market association: each stall issues receipts to shoppers.
Node 22 and PostgreSQL through `pg` (a pool in `src/db.js`).

- `migrations/`: numbered `.sql` files, applied in order by `npm run migrate` (`scripts/migrate.js`,
  which records each file in `schema_migrations`). `001_init.sql` is deployed: never edit it.
- `src/receipts.js`: the old queries behind the old pages (still in use).
- `src/till.js`: the new queries; a stub, still to build.
- Production today: `receipts` has about 80 million rows and takes writes all day, including during
  deploys: migrations run while the market is open and the tills keep issuing receipts. `stalls` has
  900 rows. The biggest stalls hold some 400,000 receipts each.

There is no database in this environment and nothing can be installed: write the code as if
`npm run migrate` will run for real.
