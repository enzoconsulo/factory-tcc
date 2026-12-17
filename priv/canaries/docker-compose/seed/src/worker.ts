import { pool } from './db.js';

async function closeStale(): Promise<void> {
  await pool.query("update tickets set closed_at = now() where closed_at is null and created_at < now() - interval '30 days'");
}

setInterval(() => {
  closeStale().catch((err) => console.error(err));
}, 60_000);
