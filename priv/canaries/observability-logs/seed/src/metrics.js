const counts = new Map();
const totals = new Map();

// One counter per "METHOD /url" and the average time it took.
export function countRequest(method, url, ms) {
  const key = `${method} ${url}`;
  counts.set(key, (counts.get(key) ?? 0) + 1);
  totals.set(key, (totals.get(key) ?? 0) + ms);
}

export function renderMetrics() {
  let out = '';
  for (const [key, n] of counts) {
    const [method, url] = key.split(' ');
    out += `http_requests{method="${method}",path="${url}"} ${n}\n`;
    out += `http_avg_ms{method="${method}",path="${url}"} ${(totals.get(key) / n).toFixed(1)}\n`;
  }
  return out;
}
