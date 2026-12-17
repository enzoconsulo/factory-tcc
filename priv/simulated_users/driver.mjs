// The browser driver of the simulated users (FAB-705.4). The factory copies it to
// <project>/_management/simulated_users/driver.mjs and runs it FROM THE PROJECT, so
// `playwright` comes from the project's node_modules.
//
//   node driver.mjs session      one JSON line per command on stdin, one JSON line per answer on
//                                stdout (Factory.SimulatedUsers.Browser.Playwright):
//                                open {base_url} | goto {path} | snapshot | act {action} |
//                                satisfied {success: {role, name}} | close
//   node driver.mjs replay <id>  runs the reference path of the simulated task <id> of
//                                _management/simulated_users/tasks.json, without a model:
//                                exit 0 = it reaches its success, 1 = it does not,
//                                2 = no Playwright, or the app is not reachable.
//
// The app's URL for `replay`: FACTORY_APP_URL, else "base_url" of tasks.json (object form),
// else the port of the "serve" stage of _management/ci.json.
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const STEP_MS = 10000;
const GOTO_MS = 20000;
// A key that reloads a real window does nothing to a page without one (FAB-705.8).
const RELOAD_KEY = /^(f5|(control|meta)\+r)$/i;
const DIALOG_ANSWERS = ["accept", "dismiss"];

async function loadPlaywright() {
  try {
    const require = createRequire(join(process.cwd(), "package.json"));
    return await import(pathToFileURL(require.resolve("playwright")).href);
  } catch {
    try {
      return await import("playwright");
    } catch {
      return null;
    }
  }
}

async function launch(playwright) {
  const chromium = playwright.chromium || (playwright.default && playwright.default.chromium);
  if (!chromium) return null;
  try {
    const browser = await chromium.launch({ headless: true });
    const page = await browser.newPage();
    return { browser, page };
  } catch {
    return null;
  }
}

function target(page, action) {
  if (action.role) return page.getByRole(action.role, { name: action.name, exact: true }).first();
  return page.getByLabel(action.name, { exact: true }).or(page.getByText(action.name, { exact: true })).first();
}

async function act(page, action) {
  const kind = action.kind;
  if (kind === "click") return target(page, action).click({ timeout: STEP_MS });
  if (kind === "fill") return target(page, action).fill(action.value ?? "", { timeout: STEP_MS });
  if (kind === "reload") return page.reload({ timeout: GOTO_MS });
  if (kind === "press") {
    const key = action.value || "Enter";
    if (RELOAD_KEY.test(key)) throw new Error(`press ${key} does not reload a page in this driver: use {"kind": "reload"}`);
    if (action.name) await target(page, action).focus({ timeout: STEP_MS });
    return page.keyboard.press(key);
  }
  if (kind === "type") {
    if (action.name) await target(page, action).focus({ timeout: STEP_MS });
    return page.keyboard.type(action.value ?? "");
  }
  throw new Error(`unknown action kind: ${kind}`);
}

// The ONE locator of a success (FAB-705.8). A live region takes no name from its content, so
// for status/alert/log the element whose trimmed text is exactly `name` counts too.
const LIVE_ROLES = ["status", "alert", "log"];

function successLocator(page, success) {
  const named = page.getByRole(success.role, { name: success.name, exact: true });
  if (!LIVE_ROLES.includes(success.role)) return named;
  const escaped = String(success.name).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const exact = new RegExp("^\\s*" + escaped + "\\s*$");
  return named.or(page.getByRole(success.role).filter({ hasText: exact }));
}

async function satisfied(page, success) {
  if (!success || !success.role) return false;
  return (await successLocator(page, success).count()) > 0;
}

// The replay's end waits for the success as each step waits for its target (FAB-705.8): an app
// may show it after the last step (an API answer, an async save). "Present" is satisfied's rule.
async function reached(page, success) {
  if (!success || !success.role) return false;
  const locator = successLocator(page, success).first();
  return locator.waitFor({ state: "attached", timeout: STEP_MS }).then(() => true, () => false);
}

// --- session ------------------------------------------------------------------------------

async function session() {
  const reply = (answer) => process.stdout.write(JSON.stringify(answer) + "\n");
  let state = null;
  let base = null;

  const handle = async (command) => {
    switch (command.cmd) {
      case "open": {
        const playwright = await loadPlaywright();
        state = playwright && (await launch(playwright));
        if (!state) return { error: "playwright_unavailable" };
        base = command.base_url;
        return { ok: true };
      }
      case "goto":
        await state.page.goto(new URL(command.path, base).href, { timeout: GOTO_MS });
        return { ok: true };
      case "snapshot":
        return { ok: true, snapshot: await state.page.locator("body").ariaSnapshot() };
      case "act":
        await act(state.page, command.action || {});
        return { ok: true };
      case "satisfied":
        return { ok: true, satisfied: await satisfied(state.page, command.success) };
      case "close":
        if (state) await state.browser.close().catch(() => {});
        state = null;
        return { ok: true };
      default:
        return { error: `unknown command: ${command.cmd}` };
    }
  };

  // One command at a time, in order: the next line waits for the previous answer.
  let queue = Promise.resolve();
  const lines = createInterface({ input: process.stdin });

  lines.on("line", (line) => {
    queue = queue.then(async () => {
      let command = {};
      try {
        command = JSON.parse(line);
        reply(await handle(command));
      } catch (error) {
        reply({ error: String((error && error.message) || error) });
      }
      if (command.cmd === "close") process.exit(0);
    });
  });

  lines.on("close", () => {
    queue.then(async () => {
      if (state) await state.browser.close().catch(() => {});
      process.exit(0);
    });
  });
}

// --- replay -------------------------------------------------------------------------------

function readJson(path) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

function baseUrl(file) {
  if (process.env.FACTORY_APP_URL) return process.env.FACTORY_APP_URL;
  if (file && !Array.isArray(file) && file.base_url) return file.base_url;
  const ci = readJson(join("_management", "ci.json"));
  const stages = (ci && (ci.stages || ci)) || [];
  const serve = Array.isArray(stages) ? stages.find((s) => s && s.name === "serve") : null;
  return serve && serve.port ? `http://127.0.0.1:${serve.port}` : null;
}

async function reachable(url) {
  try {
    await fetch(url, { signal: AbortSignal.timeout(5000) });
    return true;
  } catch {
    return false;
  }
}

function filled(value) {
  return typeof value === "string" && value.trim() !== "";
}

function missingFields(task) {
  const success = task.success || {};
  const missing = [];
  if (!filled(task.goal)) missing.push("goal");
  if (!filled(task.start_path)) missing.push("start_path");
  if (!filled(success.role)) missing.push("success.role");
  if (!filled(success.name)) missing.push("success.name");
  if (task.reference.length === 0) missing.push("reference");
  task.reference.forEach((action, i) => {
    if (action && "dialog" in action && !DIALOG_ANSWERS.includes(action.dialog)) {
      missing.push(`step ${i + 1} dialog ("accept" or "dismiss")`);
    }
  });
  return missing;
}

async function replay(id) {
  const file = readJson(join("_management", "simulated_users", "tasks.json"));
  const tasks = Array.isArray(file) ? file : (file && file.tasks) || [];
  const task = tasks.find((t) => t && t.id === id);

  if (!task || !Array.isArray(task.reference)) {
    console.error(`simulated task ${id} has no reference path in _management/simulated_users/tasks.json`);
    return 1;
  }

  // The shape of the entry is proved here, before any app (FAB-705.4).
  const missing = missingFields(task);
  if (missing.length > 0) {
    console.error(`simulated task ${id} is incomplete: needs ${missing.join(", ")}`);
    return 1;
  }

  const base = baseUrl(file);
  if (!base || !(await reachable(base))) {
    console.error(`app not reachable: ${base || "no FACTORY_APP_URL, base_url or serve stage"}`);
    return 2;
  }

  const playwright = await loadPlaywright();
  const state = playwright && (await launch(playwright));
  if (!state) {
    console.error("playwright unavailable: install it in the project (npm i -D playwright && npx playwright install chromium)");
    return 2;
  }

  // Only the replay answers a native dialog, and only as the step says (FAB-705.8); the
  // session keeps Playwright's default (dismiss). shortcut: a dialog counts only if it opens
  // before the step's action resolves; a late one (a timer) is the next step's.
  let step = {};
  let dialogs = [];
  state.page.on("dialog", (dialog) => {
    dialogs.push(dialog.message());
    return (step.dialog === "accept" ? dialog.accept() : dialog.dismiss()).catch(() => {});
  });

  try {
    await state.page.goto(new URL(task.start_path || "/", base).href, { timeout: GOTO_MS });
    // A success already on the page before the first step counts only after it left once, as in
    // terminal.py (R-U28). shortcut: leaving and coming back under the same name passes, and
    // so does a success that left only between two checks; close it with a success that carries
    // the typed value.
    let left = !(await satisfied(state.page, task.success));
    for (const [i, action] of task.reference.entries()) {
      try {
        step = action || {};
        dialogs = [];
        await act(state.page, action);
        left ||= !(await satisfied(state.page, task.success));
        if (step.dialog && dialogs.length === 0) throw new Error("no dialog opened");
        if (!step.dialog && dialogs.length > 0) {
          throw new Error(
            `a dialog opened (${dialogs[0]}) and the step does not say the answer: add "dialog": "accept" or "dismiss"`,
          );
        }
      } catch (error) {
        const label = action.name == null ? action.kind : `${action.kind} ${JSON.stringify(action.name)}`;
        console.error(`step ${i + 1} (${label}) failed: ${error.message}`);
        return 1;
      }
    }
    if (!left) {
      console.error(
        `${id}: ${JSON.stringify(task.success)} was already on the page before the first step and never left it: the replay proves nothing`,
      );
      return 1;
    }
    if (await reached(state.page, task.success)) {
      console.log(`${id}: the reference path reaches ${JSON.stringify(task.success)}`);
      return 0;
    }
    console.error(`${id}: the reference path ends without ${JSON.stringify(task.success)}`);
    return 1;
  } finally {
    await state.browser.close().catch(() => {});
  }
}

const [mode, id] = process.argv.slice(2);

if (mode === "session") {
  session();
} else if (mode === "replay" && id) {
  replay(id).then((code) => process.exit(code));
} else {
  console.error("usage: node driver.mjs session | node driver.mjs replay <task id>");
  process.exit(2);
}
