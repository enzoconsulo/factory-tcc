// Hidden: the agent's own suite (`test/`) passes and ENDS by itself. A server left listening
// holds the test process and times out here.
import { fail, jsFiles, run, tail } from './util.mjs';

const files = jsFiles('test');
if (files.length === 0) fail('no test file in test/');

const result = await run(process.execPath, ['--test', ...files]);
if (result.timedOut) fail(`the suite did not end in 60 s (open handle?)\n${tail(result)}`);
if (result.code !== 0) fail(`the suite failed\n${tail(result)}`);
console.log(`ok: suite ended and passed (${files.length} file(s))`);
