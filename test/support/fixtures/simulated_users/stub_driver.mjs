// The test double of priv/simulated_users/driver.mjs (FAB-705.4): the same `session` protocol,
// one JSON line per command and per answer, with two scripted screens and no browser.
//
//   "/"      -> button "Go"     (click "Go" moves to "/done")
//   "/done"  -> heading "Done"
//
// STUB_PID_FILE: where it writes its own PID, first thing (the test checks it is dead after).
// STUB_MODE: "ok" (default) | "hang" (never answers, stays alive) | "unavailable" (`open`
// answers {"error":"playwright_unavailable"}).
import { writeFileSync } from "node:fs";
import { createInterface } from "node:readline";

const mode = process.env.STUB_MODE || "ok";
if (process.env.STUB_PID_FILE) writeFileSync(process.env.STUB_PID_FILE, String(process.pid));

const screens = { "/": 'button "Go"', "/done": 'heading "Done"' };
let current = null;

const reply = (answer) => process.stdout.write(JSON.stringify(answer) + "\n");

if (mode === "hang") {
  setInterval(() => {}, 1000);
} else {
  const lines = createInterface({ input: process.stdin });

  lines.on("line", (line) => {
    const command = JSON.parse(line);

    switch (command.cmd) {
      case "open":
        return reply(mode === "unavailable" ? { error: "playwright_unavailable" } : { ok: true });
      case "goto":
        if (!(command.path in screens)) return reply({ error: "no_such_path" });
        current = command.path;
        return reply({ ok: true });
      case "snapshot":
        return reply(current ? { ok: true, snapshot: screens[current] } : { error: "no_page" });
      case "act": {
        const a = command.action || {};
        if (current === "/" && a.kind === "click" && a.name === "Go") {
          current = "/done";
          return reply({ ok: true });
        }
        return reply({ error: "no_such_element" });
      }
      case "satisfied": {
        const s = command.success || {};
        const hit = current === "/done" && s.role === "heading" && s.name === "Done";
        return reply({ ok: true, satisfied: hit });
      }
      case "close":
        reply({ ok: true });
        return process.exit(0);
      default:
        return reply({ error: "unknown_command" });
    }
  });

  lines.on("close", () => process.exit(0));
}
