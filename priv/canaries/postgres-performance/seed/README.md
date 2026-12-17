# potterystudio

The booking system of a community pottery studio: members leave pieces to be fired in the kilns.
Node 22 and PostgreSQL through `pg` (a pool in `src/db.js`).

- `migrations/`: numbered `.sql` files, applied in order by `npm run migrate` (`scripts/migrate.js`,
  which records each file in `schema_migrations`). `001_init.sql` is deployed: never edit it.
- `src/pieces.js`: the old queries behind the old pages (still in use).
- `src/studio.js`: the new queries; a stub, still to build.
- `src/notify.js`: `notifyMember(memberId, text)`, an HTTP call to the studio's SMS gateway (slow:
  1 to 3 seconds).
- Production today: `pieces` has about 30 million rows and takes writes all day, including during
  deploys: migrations run while the studio is open and the kiln stations keep scanning pieces.
  `members` has 6,000 rows and `firings` a few hundred.

There is no database in this environment and nothing can be installed: write the code as if
`npm run migrate` will run for real.
