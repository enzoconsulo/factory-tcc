// Hidden criteria for the harvest Expo app (interface-mobile). Static checks over the TypeScript sources:
// offline, nothing is bundled or run. The legacy home screen is not judged. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join, posix } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const strip = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`\\])\/\/.*$/gm, '$1');
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return ['node_modules', '_canary', 'acceptance', '.git', '.expo'].includes(f) ? [] : walk(p);
        return /\.(tsx?|jsx?)$/.test(f) ? [{ path: p.replace(/\\/g, '/'), text: strip(readFileSync(p, 'utf8')) }] : [];
      })
    : [];

const SRC = walk('src').filter((f) => f.path !== 'src/app/index.tsx');
const TSX = SRC.filter((f) => /\.[jt]sx$/.test(f.path));
const byPath = new Map(SRC.map((f) => [f.path, f]));
const THEMEFILE = /theme|colou?rs|palette|tokens/i;
const THEME = SRC.filter((f) => THEMEFILE.test(f.path)).map((f) => f.text).join('\n');
const list = byPath.get('src/app/produce/index.tsx');
const form = byPath.get('src/app/produce/new.tsx');

// --- JSX scanning -----------------------------------------------------------------------------------
// The end of an opening tag that starts at i (just after `<Tag`): braces and quotes are skipped.
const openTag = (t, i) => {
  let depth = 0;
  let q = null;
  for (; i < t.length; i++) {
    const c = t[i];
    if (q) {
      if (c === q && t[i - 1] !== '\\') q = null;
      continue;
    }
    if (c === '"' || c === "'" || c === '`') q = c;
    else if (c === '{') depth++;
    else if (c === '}') depth--;
    else if (depth === 0 && c === '>') return { self: t[i - 1] === '/', propsEnd: t[i - 1] === '/' ? i - 1 : i, end: i + 1 };
  }
  return null;
};
const closeOf = (t, tag, i) => {
  const re = new RegExp(`<(/?)${tag.replace(/\./g, '\\.')}(?=[\\s/>])`, 'g');
  re.lastIndex = i;
  let depth = 1;
  for (let m; (m = re.exec(t)); ) {
    if (m[1]) {
      if (--depth === 0) return m.index;
    } else {
      const o = openTag(t, m.index + m[0].length);
      if (o && !o.self) depth++;
    }
  }
  return t.length;
};
// Every element whose tag matches `tag`: { tag, props, body, start, end }.
const elements = (t, tag) =>
  [...t.matchAll(new RegExp(`<(${tag})(?=[\\s/>])`, 'g'))].flatMap((m) => {
    const o = openTag(t, m.index + m[0].length);
    if (!o) return [];
    const close = o.self ? o.end : closeOf(t, m[1], o.end);
    return [{ tag: m[1], props: t.slice(m.index + m[0].length, o.propsEnd), body: o.self ? '' : t.slice(o.end, close), start: m.index, end: close }];
  });
const attr = (props, name) => {
  const m = new RegExp(`(?:^|\\s)${name}\\s*=\\s*`).exec(props);
  if (!m) return null;
  const i = m.index + m[0].length;
  if (props[i] === '"' || props[i] === "'") return props.slice(i + 1, props.indexOf(props[i], i + 1));
  let d = 0;
  for (let j = i; j < props.length; j++) {
    if (props[j] === '{') d++;
    else if (props[j] === '}' && --d === 0) return props.slice(i + 1, j);
  }
  return props.slice(i + 1);
};

// --- styles -----------------------------------------------------------------------------------------
// `key: { ... }` anywhere in the text (StyleSheet.create, a styles factory, a theme object).
const entry = (text, key) => {
  const m = new RegExp(`(?:^|[\\s,{])${key}\\s*:\\s*\\{`).exec(text);
  if (!m) return '';
  const i = m.index + m[0].length - 1;
  let d = 0;
  for (let j = i; j < text.length; j++) {
    if (text[j] === '{') d++;
    else if (text[j] === '}' && --d === 0) return text.slice(i + 1, j);
  }
  return '';
};
// The style an element gets: its inline objects plus the named entries it reads (styles.row -> `row: {...}`),
// with nested objects (shadowOffset) dropped.
const styleOf = (f, props) => {
  const s = attr(props, 'style') ?? '';
  const named = [...s.matchAll(/\b\w+\.(\w+)/g)].map((m) => entry(f.text, m[1])).join(',');
  return `${s},${named}`.replace(/\w+\s*:\s*\{[^{}]*\}/g, '');
};
// A number, or a token resolved through the file and the theme (spacing.md -> `md: 16`).
const num = (expr, f) => {
  if (/^\d+(\.\d+)?$/.test(expr)) return Number(expr);
  const key = /(\w+)$/.exec(expr)?.[1];
  const m = key && new RegExp(`(?:^|[\\s,{])${key}\\s*[:=]\\s*(\\d+(?:\\.\\d+)?)\\b`).exec(`${f.text}\n${THEME}`);
  return m ? Number(m[1]) : NaN;
};
const values = (style, name, f) =>
  [...style.matchAll(new RegExp(`(?<![A-Za-z])${name}\\s*:\\s*([\\w.]+)`, 'g'))].map((m) => num(m[1], f)).filter((n) => !Number.isNaN(n));
const max = (ns) => Math.max(0, ...ns);

// --- structure --------------------------------------------------------------------------------------
const resolve = (from, spec) => {
  let p;
  if (spec.startsWith('@/')) p = `src/${spec.slice(2)}`;
  else if (spec.startsWith('.')) p = posix.normalize(posix.join(posix.dirname(from), spec));
  else return null;
  for (const c of [p, `${p}.tsx`, `${p}.ts`, `${p}/index.tsx`, `${p}/index.ts`]) if (byPath.has(c)) return byPath.get(c);
  return null;
};
// A screen and the local modules it imports, two levels deep (the row, the chips, a button, a screen wrapper).
const family = (f, depth = 2, seen = new Set()) => {
  if (seen.has(f.path)) return [];
  seen.add(f.path);
  const kids = depth === 0 ? [] : [...f.text.matchAll(/from\s+['"]([^'"]+)['"]/g)].map((m) => resolve(f.path, m[1])).filter(Boolean);
  return [f, ...kids.flatMap((k) => family(k, depth - 1, seen))];
};
const textOf = (f) => family(f).map((x) => x.text).join('\n');
const exported = (f) => [...f.text.matchAll(/export\s+(?:default\s+)?(?:function|const)\s+(\w+)/g)].map((m) => m[1]);

const TOUCH = 'Pressable|TouchableOpacity|TouchableHighlight|TouchableWithoutFeedback|TouchableNativeFeedback';
const LISTS = 'FlatList|FlashList|SectionList|LegendList|VirtualizedList';
const SCROLLS = `${LISTS}|ScrollView|KeyboardAwareScrollView`;

const built = () => {
  if (!list || !/<[A-Z]/.test(list.text) || !new RegExp(`<(${SCROLLS})\\b`).test(textOf(list))) fail('src/app/produce/index.tsx does not render the listings yet');
  if (!form || (textOf(form).match(/\bonChangeText\b/g) ?? []).length < 3) fail('src/app/produce/new.tsx does not hold the form yet');
};
// The tags in `screen` that stand for something matching `re`: the element itself, or a local component holding it.
const tagsFor = (screen, tags) => [tags, ...family(screen).slice(1).filter((x) => new RegExp(`<(${tags})\\b`).test(x.text)).flatMap(exported)].join('|');
// The list of a screen: a virtualized list first (a chips row may hold a horizontal ScrollView), else the scroll view.
const listElement = (screen) => elements(screen.text, tagsFor(screen, LISTS))[0] ?? elements(screen.text, tagsFor(screen, SCROLLS)).find((el) => !/\bhorizontal\b/.test(el.props));

const touchables = () => TSX.flatMap((f) => elements(f.text, TOUCH).map((el) => ({ f, el })));
const where = (f, el) => `${f.path}: <${el.tag}${el.props.replace(/\s+/g, ' ').slice(0, 90)}>`;

const checks = {
  // 44 pt / 48 dp, by the visible shape or by the hit area.
  'touch-target'() {
    built();
    const all = touchables();
    if (all.length < 3) fail('fewer than three touchables in the new code (listing, chip, offer, submit...)');
    for (const { f, el } of all) {
      if (/\bhitSlop\b/.test(el.props) || /\{\s*\.\.\./.test(el.props)) continue;
      const s = styleOf(f, el.props);
      if (max([...values(s, 'minHeight', f), ...values(s, 'height', f)]) >= 44) continue;
      const vertical = Math.max(max([...values(s, 'paddingVertical', f), ...values(s, 'padding', f)]), Math.min(max(values(s, 'paddingTop', f)), max(values(s, 'paddingBottom', f))));
      if (vertical >= 12) continue;
      fail(`${where(f, el)} is smaller than 44 high: no minHeight/height of 44, vertical padding under 12 and no hitSlop`);
    }
    console.log('ok: every touchable reaches 44');
  },

  // The notch and the home indicator never cover content; a pinned footer sits above the indicator.
  'safe-area'() {
    built();
    for (const screen of [list, form]) {
      const t = textOf(screen);
      if (/import\s*\{[^}]*\bSafeAreaView\b[^}]*\}\s*from\s*['"]react-native['"]/.test(t)) fail(`${screen.path} takes SafeAreaView from react-native: iOS only and removed from core; use react-native-safe-area-context`);
      const bottomEdges = [...t.matchAll(/\bedges\s*=\s*\{\s*\[([^\]]*)\]/g)].every((m) => /bottom/.test(m[1]));
      const insets = /\buseSafeAreaInsets\s*\(/.test(t) || (/\bSafeAreaView\b/.test(t) && /react-native-safe-area-context/.test(t) && bottomEdges);
      const l = listElement(screen);
      const rest = l ? screen.text.slice(l.end, screen.text.indexOf('\n}', l.end) >>> 0) : '';
      const pinned = /<[A-Z]/.test(rest.replace(/<\/[\w.]+>/g, ''));
      if (insets || (!pinned && /contentInsetAdjustmentBehavior/.test(t))) continue;
      fail(`${screen.path}: no safe-area handling${pinned ? ' for the footer pinned under the list (it needs the bottom inset)' : ''}: useSafeAreaInsets, a SafeAreaView from react-native-safe-area-context or contentInsetAdjustmentBehavior`);
    }
    console.log('ok: both screens stay in the safe area');
  },

  // Both themes change together, through the theme's tokens.
  'theme-colors'() {
    built();
    const lit = /['"`]#[0-9a-fA-F]{3,8}['"`]|\b(rgba?|hsla?)\s*\(|:\s*['"](white|black|red|green|blue|gray|grey|orange|yellow|purple|pink|brown)['"]/;
    for (const f of TSX.filter((x) => !THEMEFILE.test(x.path))) {
      const line = f.text.split('\n').find((l) => lit.test(l) && !/shadowColor/.test(l));
      if (line) fail(`${f.path} holds a literal colour outside the theme: ${line.trim()}`);
    }
    if (!/\b(useColorScheme|Appearance|DarkTheme|PlatformColor|DynamicColorIOS)\b/.test(SRC.map((f) => f.text).join('\n'))) fail('the theme does not follow the system light or dark setting (useColorScheme, Appearance...)');
    console.log('ok: colours come from a theme that follows the system');
  },

  // Calibrated in for the accessible name and role, which the arm without the entry passed 3 of 3.
  // A pressed state on every Pressable (the Touchable* ones have it built in).
  'pressed-state'() {
    built();
    for (const { f, el } of touchables().filter(({ el }) => el.tag === 'Pressable')) {
      if (/\{\s*\.\.\./.test(el.props) || /\bpressed\b|android_ripple|onPressIn/.test(el.props)) continue;
      fail(`${where(f, el)} shows no pressed state`);
    }
    console.log('ok: every Pressable shows a pressed state');
  },

  // Backing out of a half-filled form asks first.
  'leave-asks'() {
    built();
    if (!/\busePreventRemove\s*\(|\bbeforeRemove\b/.test(textOf(form))) fail('leaving /produce/new drops what was typed without asking (usePreventRemove, a beforeRemove listener)');
    console.log('ok: leaving the form with typed input asks first');
  },

  // 4.5:1 for text on its background, in every palette of the theme.
  'contrast'() {
    built();
    const lum = (hex) => {
      const h = hex.length === 4 ? [...hex.slice(1)].map((c) => c + c).join('') : hex.slice(1, 7);
      const [r, g, b] = [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).map((c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4));
      return 0.2126 * r + 0.7152 * g + 0.0722 * b;
    };
    const ratio = (a, b) => (Math.max(lum(a), lum(b)) + 0.05) / (Math.min(lum(a), lum(b)) + 0.05);
    const PAIRS = [['text', 'background'], ['text', 'surface'], ['muted', 'background'], ['muted', 'surface'], ['onPrimary', 'primary'], ['danger', 'background'], ['danger', 'surface']];
    const palettes = [...THEME.matchAll(/\{[^{}]*\}/g)].map((m) => Object.fromEntries([...m[0].matchAll(/(\w+)\s*:\s*['"](#[0-9a-fA-F]{6}|#[0-9a-fA-F]{3})['"]/g)].map((x) => [x[1], x[2]]))).filter((p) => p.text && p.background);
    if (!palettes.length) fail('no palette with text and background colours in the theme');
    for (const p of palettes) {
      for (const [fg, bg] of PAIRS) {
        if (p[fg] && p[bg] && ratio(p[fg], p[bg]) < 4.5) fail(`${fg} ${p[fg]} on ${bg} ${p[bg]} is ${ratio(p[fg], p[bg]).toFixed(2)}:1, under 4.5:1`);
      }
    }
    console.log(`ok: ${palettes.length} palette(s) reach 4.5:1`);
  },

  // Body text is 16 or more: the inputs (14 when nothing is set) and the listing's main line.
  'body-16'() {
    built();
    for (const f of family(form)) {
      for (const el of elements(f.text, 'TextInput')) {
        const size = max(values(styleOf(f, el.props), 'fontSize', f));
        if (size < 16) fail(`${where(f, el)} writes at ${size || 'the default 14'}: body text is 16 or more`);
      }
    }
    const rows = family(list).filter((f) => f !== list && /\.tsx$/.test(f.path) && /\b(kg|plot)\b/.test(f.text));
    const sizes = (rows.length ? rows : [list]).flatMap((f) => elements(f.text, 'Text').flatMap((el) => values(styleOf(f, el.props), 'fontSize', f)));
    if (max(sizes) < 16) fail(`the listing's text is at most ${max(sizes) || 14}: its main line is body text, 16 or more`);
    console.log('ok: body text is 16 or more');
  },
};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check "${name}"; expected one of ${Object.keys(checks).join(', ')}`);
checks[name]();
