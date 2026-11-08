const BASE = process.env.EXPO_PUBLIC_API_URL;

export async function getJson(path: string, token?: string | null) {
  const res = await fetch(`${BASE}${path}`, {
    headers: token ? { Authorization: `Bearer ${token}` } : undefined,
  });
  return res.json();
}
