#!/usr/bin/env node
import { run } from '../src/cli.js';

try {
  process.exitCode = run(process.argv.slice(2)) ?? 0;
} catch (err) {
  console.error(err);
  process.exitCode = 1;
}
