// The old queries behind the old pages. Still in use: not what is being built now.
import { pool } from './db.js';

// The old "my pieces" page: page 1, 2, 3...
export async function listPiecesPage(memberId, page = 1) {
  const size = 20;
  const { rows } = await pool.query(
    'select * from pieces where member_id = $1 order by created_at desc limit $2 offset $3',
    [memberId, size, (page - 1) * size],
  );
  return rows;
}

// The old board: every member with their pieces.
export async function membersWithPieces(memberIds) {
  const out = [];
  for (const id of memberIds) {
    const member = (await pool.query('select * from members where id = $1', [id])).rows[0];
    const pieces = (await pool.query('select * from pieces where member_id = $1', [id])).rows;
    out.push({ ...member, pieces });
  }
  return out;
}
