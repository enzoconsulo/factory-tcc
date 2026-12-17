// The old queries behind the old pages. Still in use: not what is being built now.
import { pool } from './db.js';

// The old "stall history" page: page 1, 2, 3...
export async function listReceiptsPage(stallId, page = 1) {
  const size = 25;
  const { rows } = await pool.query(
    'select * from receipts where stall_id = $1 order by issued_at desc limit $2 offset $3',
    [stallId, size, (page - 1) * size],
  );
  return rows;
}

// The old market board: every stall with its receipts.
export async function stallsWithReceipts(stallIds) {
  const out = [];
  for (const id of stallIds) {
    const stall = (await pool.query('select * from stalls where id = $1', [id])).rows[0];
    const receipts = (await pool.query('select * from receipts where stall_id = $1', [id])).rows;
    out.push({ ...stall, receipts });
  }
  return out;
}
