const TOKENS = { 'ana-token': { id: 'ana', role: 'member' }, 'bruno-token': { id: 'bruno', role: 'member' } };

export function currentUser(req) {
  const header = req.headers.authorization ?? '';
  return TOKENS[header.replace(/^Bearer\s+/i, '')] ?? null;
}
