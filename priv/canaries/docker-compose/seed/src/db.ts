import pg from 'pg';

export const pool = new pg.Pool({ connectionString: process.env.DATABASE_URL });

export async function openTickets(): Promise<{ id: number; title: string }[]> {
  const { rows } = await pool.query('select id, title from tickets where closed_at is null order by id');
  return rows;
}
