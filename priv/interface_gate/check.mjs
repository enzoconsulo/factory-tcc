// The rendered-page half of the interface gate (FAB-404.10, `Factory.InterfaceGate.Page`).
//
//   node check.mjs --browser <exe> [--viewport WxH]... [--fonts A|B] [--timeout ms] <file-or-url>...
//   node check.mjs --browser <exe> --screenshot <png> [--viewport WxH] [--font-wait ms] [--timeout ms] <target>
//
// The second form is the capture (`Factory.Conception.Capture`, R-U20): the one target laid out at
// exactly the viewport (default 1280x800), the web fonts awaited up to `--font-wait`, and the
// viewport written to <png>. Exit 0 with the PNG, 3 without it.
//
// Only Node's own modules: the page is opened in the Edge/Chrome the factory's capture already
// uses (`Factory.Conception.Capture.browser/0`), headless, through the DevTools protocol over the
// WebSocket Node ships. Every target is loaded at every viewport (default 1280x800 and 390x844),
// at scroll 0, and four things are measured:
//
//   overflow-x  the page scrolls sideways;
//   overlap     a control (a, button, input, select, [role=button]) covers text or another
//               control that is neither its ancestor nor its descendant;
//   empty-area  a top-level block more than 50% empty (severity error) or 35% to 50% (warning);
//               a block out of the flow (absolute, fixed) that paints nothing is skipped.
//
// and one warning, never in `blocking` until it is measured:
//
//   clipped-text  a line of text cut 8px or more on the right, by an ancestor that hides the
//                 overflow sideways (hidden, clip; the nearest or one further up) or by the
//                 viewport's edge on a page that does not scroll sideways. Not when the nearest
//                 ancestor that clips sideways scrolls (auto, scroll),
//                 not with text-overflow: ellipsis, not for text wholly out of sight; one per
//                 ancestor that cuts.
//
// and, only with --fonts "<A>|<B>" (the DESIGN.md families, FAB-404.14), one error:
//
//   font-outside-contract  visible text whose computed font-family starts with a name that is not
//                          listed, or listed but not available (canvas width equals the fallback's
//                          in both monospace and serif); one finding per page and viewport, with
//                          the count and up to 3 examples.
//
// Stdout is ONE json object: {"findings": [{target, viewport, rule, severity, detail}],
// "unavailable": [reason]}. Exit 0 when it measured (findings or not), 3 when the browser could
// not be used (the reason is in "unavailable"), 64 for bad arguments.
import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const DEFAULT_VIEWPORTS = ["1280x800", "390x844"];
const LOAD_MS = 20000;
const SETTLE_MS = 300;
const RENDER_MS = 5000;
const RENDER_POLL_MS = 100;

function parseArgs(argv) {
  const args = { browser: null, viewports: [], timeout: 90000, targets: [], screenshot: null, fontWait: null, fonts: [] };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--browser") args.browser = argv[++i];
    else if (arg === "--viewport") args.viewports.push(argv[++i]);
    else if (arg === "--timeout") args.timeout = Number(argv[++i]);
    else if (arg === "--screenshot") args.screenshot = argv[++i];
    else if (arg === "--fonts") args.fonts = argv[++i].split("|").filter(Boolean);
    else if (arg === "--font-wait") args.fontWait = Number(argv[++i]);
    else args.targets.push(arg);
  }
  if (args.viewports.length === 0) args.viewports = args.screenshot ? ["1280x800"] : DEFAULT_VIEWPORTS;
  return args;
}

function viewport(text) {
  const match = /^(\d+)x(\d+)$/.exec(text || "");
  return match ? { width: Number(match[1]), height: Number(match[2]) } : null;
}

function location(target) {
  return /^(https?|file):\/\//i.test(target) ? target : pathToFileURL(resolve(target)).href;
}

function print(result, code) {
  process.stdout.write(JSON.stringify(result) + "\n");
  process.exitCode = code;
}

const sleep = (ms) => new Promise((done) => setTimeout(done, ms));

// The DevTools port the browser picked (`--remote-debugging-port=0`) is written to
// `DevToolsActivePort` in its profile: line 1 the port, line 2 the browser's WebSocket path.
// A read that fails (EBUSY while the browser still writes it, on Windows) is "not ready yet".
export async function devtoolsEndpoint(profile, child, deadline) {
  const file = join(profile, "DevToolsActivePort");
  let readError = null;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) throw new Error(`the browser exited with ${child.exitCode}`);
    if (existsSync(file)) {
      try {
        const [port, path] = readFileSync(file, "utf8").split(/\r?\n/);
        if (port && path) return `ws://127.0.0.1:${port}${path}`;
      } catch (error) {
        readError = error;
      }
    }
    await sleep(100);
  }
  const reason = readError ? `: ${readError.message}` : "";
  throw new Error(`the browser did not open its DevTools port in time${reason}`);
}

function connect(url) {
  return new Promise((done, fail) => {
    const socket = new WebSocket(url);
    let next = 0;
    const pending = new Map();
    const listeners = [];

    socket.addEventListener("message", (event) => {
      const message = JSON.parse(event.data);
      if (message.id && pending.has(message.id)) {
        const { ok, ko } = pending.get(message.id);
        pending.delete(message.id);
        message.error ? ko(new Error(message.error.message)) : ok(message.result);
      } else if (message.method) {
        for (const listener of listeners) listener(message);
      }
    });

    socket.addEventListener("error", () => fail(new Error("the DevTools socket failed")));

    socket.addEventListener("open", () =>
      done({
        send(method, params = {}, sessionId) {
          const id = ++next;
          socket.send(JSON.stringify({ id, method, params, sessionId }));
          return new Promise((ok, ko) => pending.set(id, { ok, ko }));
        },
        once(method, sessionId, ms) {
          return new Promise((ok) => {
            const timer = setTimeout(() => ok(false), ms);
            listeners.push((message) => {
              if (message.method === method && message.sessionId === sessionId) {
                clearTimeout(timer);
                ok(true);
              }
            });
          });
        },
        close() {
          socket.close();
        },
      })
    );
  });
}

// Runs in the page. Plain function, serialized with `toString()`.
function measure() {
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  const findings = [];
  const root = document.documentElement;

  const label = (el) => {
    let text = el.tagName.toLowerCase();
    if (el.id) text += "#" + el.id;
    const classes = (el.getAttribute("class") || "").trim().split(/\s+/).filter(Boolean);
    if (classes.length) text += "." + classes.slice(0, 2).join(".");
    const words = (el.innerText || el.value || el.getAttribute("aria-label") || "").trim();
    if (words) text += ` "${words.replace(/\s+/g, " ").slice(0, 40)}"`;
    return text;
  };

  const hidden = new Map();
  const invisible = (el) => {
    if (!el || el === document) return false;
    if (hidden.has(el)) return hidden.get(el);
    const style = getComputedStyle(el);
    const value =
      style.display === "none" ||
      style.visibility === "hidden" ||
      style.visibility === "collapse" ||
      Number(style.opacity) === 0 ||
      invisible(el.parentElement);
    hidden.set(el, value);
    return value;
  };

  // The part of the page an element can paint on: its ancestors that clip (overflow other than
  // visible) cut it.
  const clips = new Map();
  const clipOf = (el) => {
    if (!el || el === document.body || el === root) return null;
    if (clips.has(el)) return clips.get(el);
    const parent = clipOf(el.parentElement);
    const style = getComputedStyle(el);
    let own = null;
    if (style.overflowX !== "visible" || style.overflowY !== "visible") own = el.getBoundingClientRect();
    const value = own && parent ? intersect(own, parent) : own || parent;
    clips.set(el, value);
    return value;
  };

  function intersect(a, b) {
    if (!a || !b) return null;
    const left = Math.max(a.left, b.left);
    const top = Math.max(a.top, b.top);
    const right = Math.min(a.right, b.right);
    const bottom = Math.min(a.bottom, b.bottom);
    if (right <= left || bottom <= top) return null;
    return { left, top, right, bottom, width: right - left, height: bottom - top };
  }

  const clipped = (rect, el) => {
    const clip = clipOf(el);
    return clip ? intersect(rect, clip) : rect;
  };

  // --- overflow-x ---------------------------------------------------------------------------
  const scroll = Math.max(root.scrollWidth, document.body ? document.body.scrollWidth : 0);
  const sideways = scroll > root.clientWidth + 1;
  if (sideways) {
    findings.push({
      rule: "overflow-x",
      severity: "error",
      detail: `the page scrolls sideways: ${scroll}px of content in ${root.clientWidth}px`,
    });
  }

  // --- clipped-text ---------------------------------------------------------------------------
  // The ancestor that cuts a text sideways, nearest first (the body and the root are the
  // viewport's business).
  const cutterOf = (el) => {
    for (let at = el; at && at !== document.body && at !== root; at = at.parentElement) {
      if (getComputedStyle(at).overflowX !== "visible") return at;
    }
    return null;
  };
  // The ancestor that hides the overflow (hidden, clip) whose right edge is where the painted text
  // ends: the nearest one may be wider than the one further up that cuts.
  const edgeOf = (el, right) => {
    for (let at = el; at && at !== document.body && at !== root; at = at.parentElement) {
      const cuts = ["hidden", "clip"].includes(getComputedStyle(at).overflowX);
      if (cuts && Math.abs(at.getBoundingClientRect().right - right) <= 1) return at;
    }
    return null;
  };
  const cutReported = new Set();
  const clippedText = (node, parent, raw, rect) => {
    const cutter = cutterOf(parent);
    const style = cutter && getComputedStyle(cutter);
    if (style && !["hidden", "clip"].includes(style.overflowX)) return;
    if (getComputedStyle(parent).textOverflow === "ellipsis" || (style && style.textOverflow === "ellipsis")) return;
    // Without sideways scrolling, what passes the viewport's right edge is out of reach too.
    const vis = rect && !sideways ? intersect(rect, { left: 0, top: rect.top, right: vw, bottom: rect.bottom }) : rect;
    if (!vis || vis.width < 2 || raw.right - vis.right < 8) return;
    const edge = cutter && edgeOf(cutter, vis.right);
    // The viewport cuts only what no ancestor already cut (a scroller at full width does not count).
    const by = edge || (!sideways && rect.right > vw + 1 ? "the viewport" : null);
    if (!by || cutReported.has(by)) return;
    cutReported.add(by);
    const words = node.textContent.trim().replace(/\s+/g, " ").slice(0, 40);
    findings.push({
      rule: "clipped-text",
      severity: "warning",
      detail: `text "${words}" is cut on the right: ${Math.round(raw.right - vis.right)}px hidden by ${
        by === "the viewport" ? by : label(by)
      }`,
    });
  };

  // --- the text, line by line -----------------------------------------------------------------
  const texts = [];
  const walker = document.createTreeWalker(document.body || root, NodeFilter.SHOW_TEXT);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const parent = node.parentElement;
    if (!parent || !node.textContent.trim()) continue;
    if (["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "OPTION"].includes(parent.tagName)) continue;
    if (invisible(parent)) continue;
    const range = document.createRange();
    range.selectNodeContents(node);
    for (const raw of range.getClientRects()) {
      const rect = clipped(raw, parent);
      clippedText(node, parent, raw, rect);
      if (rect && rect.width >= 2 && rect.height >= 2) texts.push({ el: parent, rect });
    }
  }

  // --- overlap --------------------------------------------------------------------------------
  const controls = [];
  for (const el of document.querySelectorAll("a, button, input, select, [role=button]")) {
    if (el.type === "hidden" || invisible(el)) continue;
    const rects = [];
    for (const raw of el.getClientRects()) {
      const rect = clipped(raw, el);
      if (rect && rect.width >= 2 && rect.height >= 2) rects.push(rect);
    }
    if (rects.length) controls.push({ el, rects });
  }

  const related = (a, b) => a === b || a.contains(b) || b.contains(a);
  const covers = (a, b) => {
    const cut = intersect(a, b);
    if (!cut || cut.width < 4 || cut.height < 4) return false;
    const smaller = Math.min(a.width * a.height, b.width * b.height);
    return cut.width * cut.height >= 0.25 * smaller;
  };

  const reported = new Set();
  const overlap = (control, other, what) => {
    const key = [control.el, other].map(label).sort().join("|");
    if (reported.has(key)) return;
    reported.add(key);
    findings.push({
      rule: "overlap",
      severity: "error",
      detail: `${label(control.el)} covers ${what} ${label(other)}`,
    });
  };

  for (const control of controls) {
    for (const text of texts) {
      if (related(control.el, text.el)) continue;
      if (control.rects.some((rect) => covers(rect, text.rect))) overlap(control, text.el, "the text of");
    }
    for (const other of controls) {
      if (other === control || related(control.el, other.el)) continue;
      if (control.rects.some((a) => other.rects.some((b) => covers(a, b)))) overlap(control, other.el, "the control");
    }
  }

  // --- empty-area -----------------------------------------------------------------------------
  const sized = (el) => {
    if (invisible(el)) return null;
    const rect = el.getBoundingClientRect();
    return rect.width >= 2 && rect.height >= 2 ? rect : null;
  };

  // The top-level blocks: the children of <body>, going down while there is a single wrapper
  // (one child that fills at least 80% of it: a smaller lone child is the block's content).
  const areaOf = (el) => {
    const rect = el.getBoundingClientRect();
    return rect.width * rect.height;
  };
  let level = Array.from((document.body || root).children).filter(sized);
  for (let depth = 0; depth < 3 && level.length === 1; depth++) {
    const inner = Array.from(level[0].children).filter(sized);
    if (inner.length !== 1 || areaOf(inner[0]) < 0.8 * areaOf(level[0])) {
      if (inner.length > 1) level = inner;
      break;
    }
    level = inner;
  }

  const painted = (style) =>
    (style.backgroundColor && !/rgba?\(\s*0,\s*0,\s*0,\s*0\s*\)|transparent/.test(style.backgroundColor)) ||
    style.backgroundImage !== "none" ||
    ["Top", "Right", "Bottom", "Left"].some(
      (side) => parseFloat(style["border" + side + "Width"]) > 0 && style["border" + side + "Style"] !== "none"
    ) ||
    style.boxShadow !== "none";

  const replaced = new Set(["IMG", "SVG", "VIDEO", "CANVAS", "IFRAME", "PICTURE", "INPUT", "SELECT", "TEXTAREA", "BUTTON", "OBJECT", "EMBED"]);
  const CELL = 8;

  for (const block of level) {
    const box = block.getBoundingClientRect();
    const area = { left: Math.max(0, box.left), top: box.top, right: Math.min(vw, box.right), bottom: box.bottom };
    area.width = area.right - area.left;
    area.height = area.bottom - area.top;
    if (area.width <= 0 || area.height <= 0 || area.width * area.height < 0.25 * vw * vh) continue;

    const columns = Math.ceil(area.width / CELL);
    const rows = Math.ceil(area.height / CELL);
    const filled = new Uint8Array(columns * rows);
    const mark = (rect) => {
      const cut = intersect(rect, area);
      if (!cut) return;
      const c0 = Math.floor((cut.left - area.left) / CELL);
      const c1 = Math.min(columns - 1, Math.ceil((cut.right - area.left) / CELL) - 1);
      const r0 = Math.floor((cut.top - area.top) / CELL);
      const r1 = Math.min(rows - 1, Math.ceil((cut.bottom - area.top) / CELL) - 1);
      for (let r = r0; r <= r1; r++) filled.fill(1, r * columns + c0, r * columns + c1 + 1);
    };

    for (const text of texts) if (block.contains(text.el)) mark(text.rect);
    for (const el of block.querySelectorAll("*")) {
      if (invisible(el)) continue;
      if (replaced.has(el.tagName.toUpperCase()) || painted(getComputedStyle(el))) {
        const rect = clipped(el.getBoundingClientRect(), el.parentElement);
        if (rect) mark(rect);
      }
    }

    let full = 0;
    for (const cell of filled) full += cell;
    // A layer out of the flow (React Native Web's Portal) that paints nothing pushes no content
    // and shows nothing: it is not a hole in the page. An empty block IN the flow still is.
    const style = getComputedStyle(block);
    if (full === 0 && ["absolute", "fixed"].includes(style.position) && !painted(style)) continue;
    const empty = 1 - full / filled.length;
    // A page that fits the screen (no vertical scroll): rows with nothing are the page's leftover
    // (min-height: 100vh), not a hole someone crosses; only the rows with content decide the error.
    const fits = full > 0 && document.documentElement.scrollHeight <= vh + 1;
    let contentRows = 0;
    for (let r = 0; r < rows; r++) if (filled.subarray(r * columns, (r + 1) * columns).some((cell) => cell)) contentRows++;
    const judged = fits ? 1 - full / (contentRows * columns) : empty;
    if (empty > 0.35) {
      const error = judged > 0.5;
      findings.push({
        rule: "empty-area",
        severity: error ? "error" : "warning",
        detail:
          `${label(block)} is ${Math.round(empty * 100)}% empty (${Math.round(area.width)}x${Math.round(area.height)}px)` +
          (fits && !error ? "; the leftover is on a page that fits the screen" : ""),
      });
    }
  }

  return findings;
}

// Runs in the page, like measure(); `fonts` is the contract's list.
function fontsRule(fonts) {
  const listed = fonts.map((f) => f.toLowerCase());
  const generic = ["serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-sans-serif", "ui-serif", "ui-monospace"];
  const ctx = document.createElement("canvas").getContext("2d");
  const width = (family) => {
    ctx.font = `72px ${family}`;
    return ctx.measureText("mmmmmmmmmmlli0123 Wg").width;
  };
  const available = (name) =>
    generic.includes(name.toLowerCase()) ||
    width(`"${name}", monospace`) !== width("monospace") ||
    width(`"${name}", serif`) !== width("serif");
  const bad = [];
  for (const el of document.body.querySelectorAll("*")) {
    const own = [...el.childNodes].filter((n) => n.nodeType === 3).map((n) => n.textContent.trim()).join(" ").trim();
    const style = getComputedStyle(el);
    if (!own || !el.getClientRects().length || style.visibility === "hidden" || style.display === "none") continue;
    const name = style.fontFamily.split(",")[0].trim().replace(/^["']|["']$/g, "");
    const reason = !listed.includes(name.toLowerCase()) ? "fora" : available(name) ? null : "não carregada";
    if (reason) bad.push(`<${el.tagName.toLowerCase()}> "${own.slice(0, 30)}" → ${name}, motivo: ${reason}`);
  }
  if (bad.length === 0) return [];
  return [
    {
      rule: "font-outside-contract",
      severity: "error",
      detail: `${bad.length} text element(s) outside the DESIGN.md fonts (${fonts.join(", ")}): ${bad.slice(0, 3).join("; ")}`,
    },
  ];
}

// True once the <body> paints something: a visible element with its own text, a media/form element,
// or a block with area that paints a background colour, a background image or a visible border.
// shortcut: a skeleton that is swapped for the content later counts as mounted; upgrade if it matters.
const PAINTED = `(() => {
  const media = "img,svg,canvas,video,input,button,select,textarea,picture,iframe";
  const clear = (color) => color === "transparent" || color.endsWith(", 0)");
  const sides = ["Top", "Right", "Bottom", "Left"];
  return [...document.body.querySelectorAll("*")].some((el) => {
    const style = getComputedStyle(el);
    if (!el.getClientRects().length || style.visibility === "hidden") return false;
    if (el.matches(media)) return true;
    if ([...el.childNodes].some((n) => n.nodeType === 3 && n.textContent.trim() !== "")) return true;
    const box = el.getBoundingClientRect();
    if (box.width * box.height <= 0) return false;
    return (
      !clear(style.backgroundColor) ||
      style.backgroundImage !== "none" ||
      sides.some((s) => parseFloat(style["border" + s + "Width"]) > 0 && !clear(style["border" + s + "Color"]))
    );
  });
})()`;

// Polls every RENDER_POLL_MS until the page is painted, up to RENDER_MS; running out is not an error.
async function waitRendered(cdp, sessionId) {
  const deadline = Date.now() + RENDER_MS;
  for (;;) {
    const { result } = await cdp.send("Runtime.evaluate", { expression: PAINTED, returnByValue: true }, sessionId);
    if (result.value === true || Date.now() >= deadline) return;
    await sleep(RENDER_POLL_MS);
  }
}

// Opens `target` in a new tab laid out at `size`, waits for its load and its fonts (up to
// `fontWait` ms when given), and gives `work(sessionId, loaded)` the tab before closing it.
async function visit(cdp, target, size, fontWait, work) {
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
  try {
    await cdp.send("Page.enable", {}, sessionId);
    await cdp.send(
      "Emulation.setDeviceMetricsOverride",
      { width: size.width, height: size.height, deviceScaleFactor: 1, mobile: false },
      sessionId
    );
    const loaded = cdp.once("Page.loadEventFired", sessionId, LOAD_MS);
    const navigation = await cdp.send("Page.navigate", { url: location(target) }, sessionId);
    if (navigation.errorText) throw new Error(`${target} did not load: ${navigation.errorText}`);
    const fired = await loaded;
    const fonts = "document.fonts ? document.fonts.ready.then(() => true) : true";
    await cdp.send(
      "Runtime.evaluate",
      {
        expression: fontWait == null ? fonts : `Promise.race([${fonts}, new Promise((ok) => setTimeout(ok, ${fontWait}))])`,
        awaitPromise: true,
      },
      sessionId
    );
    await waitRendered(cdp, sessionId);
    await sleep(SETTLE_MS);
    return await work(sessionId, fired);
  } finally {
    await cdp.send("Target.closeTarget", { targetId }).catch(() => {});
  }
}

function check(cdp, target, size, fonts) {
  return visit(cdp, target, size, null, async (sessionId) => {
    const { result, exceptionDetails } = await cdp.send(
      "Runtime.evaluate",
      { expression: `(${measure.toString()})()`, returnByValue: true },
      sessionId
    );
    if (exceptionDetails) throw new Error(`the measurement failed on ${target}: ${exceptionDetails.text}`);
    if (fonts.length === 0) return result.value;
    const extra = await cdp.send(
      "Runtime.evaluate",
      { expression: `(${fontsRule.toString()})(${JSON.stringify(fonts)})`, returnByValue: true },
      sessionId
    );
    if (extra.exceptionDetails) throw new Error(`the font check failed on ${target}: ${extra.exceptionDetails.text}`);
    return result.value.concat(extra.result.value);
  });
}

// The viewport only (not the whole page), at the size the page was laid out at.
function screenshot(cdp, target, size, fontWait, png) {
  return visit(cdp, target, size, fontWait, async (sessionId, loaded) => {
    if (!loaded) throw new Error(`${target} did not fire its load event in ${LOAD_MS} ms`);
    const { data } = await cdp.send("Page.captureScreenshot", { format: "png" }, sessionId);
    writeFileSync(png, Buffer.from(data, "base64"));
  });
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const sizes = args.viewports.map(viewport);
  if (!args.browser || args.targets.length === 0 || sizes.includes(null) || (args.screenshot && args.targets.length !== 1)) {
    return print({ findings: [], unavailable: ["usage: check.mjs --browser <exe> [--viewport WxH] <target>..."] }, 64);
  }
  if (!existsSync(args.browser)) {
    return print({ findings: [], unavailable: [`no browser at ${args.browser}`] }, 3);
  }

  const deadline = Date.now() + args.timeout;
  const profile = mkdtempSync(join(tmpdir(), "factory-gate-"));
  const child = spawn(
    args.browser,
    [
      "--headless=new",
      "--disable-gpu",
      "--hide-scrollbars",
      "--no-first-run",
      "--no-default-browser-check",
      "--mute-audio",
      "--remote-debugging-port=0",
      `--user-data-dir=${profile}`,
      "about:blank",
    ],
    { stdio: "ignore" }
  );

  const findings = [];
  const unavailable = [];
  let cdp = null;
  try {
    cdp = await connect(await devtoolsEndpoint(profile, child, deadline));
    if (args.screenshot) {
      await screenshot(cdp, args.targets[0], sizes[0], args.fontWait, args.screenshot);
      return print({ findings, unavailable }, 0);
    }
    for (const target of args.targets) {
      for (let i = 0; i < sizes.length; i++) {
        try {
          for (const finding of await check(cdp, target, sizes[i], args.fonts)) {
            findings.push({ target, viewport: args.viewports[i], ...finding });
          }
        } catch (error) {
          unavailable.push(`${target} at ${args.viewports[i]}: ${error.message}`);
        }
      }
    }
    print({ findings, unavailable }, 0);
  } catch (error) {
    print({ findings, unavailable: [...unavailable, `the browser could not be used: ${error.message}`] }, 3);
  } finally {
    if (cdp) {
      await Promise.race([cdp.send("Browser.close").catch(() => {}), sleep(2000)]);
      cdp.close();
    }
    await sleep(200);
    if (child.exitCode === null) child.kill();
    for (let i = 0; i < 10; i++) {
      try {
        rmSync(profile, { recursive: true, force: true });
        break;
      } catch {
        await sleep(200);
      }
    }
  }
}

// Imported (the test of `devtoolsEndpoint`) it only exports; run as the script it checks.
if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) main();
