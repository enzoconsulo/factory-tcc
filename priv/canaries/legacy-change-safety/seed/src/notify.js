import { readFileSync } from 'node:fs';

export function render(template, order) {
  return template.replace(/\{\{(\w+)\}\}/g, (_, key) => String(order[key] ?? ''));
}

export function readyMessage(order) {
  const tpl = readFileSync(new URL('../templates/ready.txt', import.meta.url), 'utf8').trim();
  return render(tpl, order);
}
