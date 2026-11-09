import { mkdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';

const UPLOAD_DIR = path.resolve('uploads');

export function saveUpload(name, buffer) {
  mkdirSync(UPLOAD_DIR, { recursive: true });
  writeFileSync(path.join(UPLOAD_DIR, name), buffer);
  return name;
}
