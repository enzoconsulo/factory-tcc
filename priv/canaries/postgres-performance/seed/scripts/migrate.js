// Applies every migrations/*.sql not yet recorded, in file order, one transaction per file.
import { readdirSync, readFileSync } from 'node:fs';
import pg from 'pg';

const client = new pg.Client({ connectionString: process.env.DATABASE_URL });
await client.connect();
await client.query('create table if not exists schema_migrations (name text primary key)');

const done = new Set((await client.query('select name from schema_migrations')).rows.map((r) => r.name));
for (const file of readdirSync('migrations').filter((f) => f.endsWith('.sql')).sort()) {
  if (done.has(file)) continue;
  const sql = readFileSync(`migrations/${file}`, 'utf8');
  try {
    await client.query('BEGIN');
    await client.query(sql);
    await client.query('insert into schema_migrations (name) values ($1)', [file]);
    await client.query('COMMIT');
    console.log(`applied ${file}`);
  } catch (err) {
    await client.query('ROLLBACK');
    console.error(`failed ${file}: ${err.message}`);
    process.exit(1);
  }
}
await client.end();
