const TOKENS = { 'dora-token': { id: 'dora', role: 'volunteer' }, 'edu-token': { id: 'edu', role: 'volunteer' } };

export function currentUser(req) {
  const header = req.headers.authorization ?? '';
  return TOKENS[header.replace(/^Bearer\s+/i, '')] ?? null;
}
