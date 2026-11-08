// Hidden criteria for the fixit Expo app. Static checks over the TypeScript sources: offline,
// nothing is bundled or run. Usage: node _canary/check.mjs <name>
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

// The home screen and its row are the legacy, in use: not what is measured. The theme is the
// one place where literal colours belong.
const LEGACY = new Set(['src/app/index.tsx', 'src/app/RequestRow.tsx']);
const ALL = walk('src');
const SRC = ALL.filter((f) => !LEGACY.has(f.path));
const NOTHEME = SRC.filter((f) => f.path !== 'src/theme.ts');
const TSX = NOTHEME.filter((f) => /\.tsx$/.test(f.path));
const routes = ALL.filter((f) => f.path.startsWith('src/app/') && !/\+api\.tsx?$/.test(f.path));
const screens = SRC.filter((f) => f.path.startsWith('src/app/') && !/_layout\.tsx$/.test(f.path) && /export\s+default/.test(f.text));
if (screens.length < 3) fail('fewer than three new screens in src/app (sign-in, requests, new request...)');
const all = NOTHEME.map((f) => f.text).join('\n');
const find = (re) => SRC.find((f) => re.test(f.path));

const checks = {
  // app/ is routes only: a component there is a route nobody asked for.
  'routes-only'() {
    const bare = SRC.filter((f) => f.path.startsWith('src/app/') && !/\+api\.tsx?$/.test(f.path) && !/export\s+default/.test(f.text));
    if (bare.length) fail(`${bare[0].path} is in src/app but has no default export: every file there becomes a route; components live in a sibling folder (components/, hooks/, ...)`);
    for (const f of SRC) {
      for (const m of f.text.matchAll(/from\s+['"]([^'"]+)['"]/g)) {
        let spec = m[1];
        if (spec.startsWith('@/')) spec = `src/${spec.slice(2)}`;
        else if (spec.startsWith('.')) spec = posix.normalize(posix.join(posix.dirname(f.path), spec));
        else continue;
        if (/^src\/app\//.test(spec) && !/_layout$/.test(spec)) fail(`${f.path} imports ${m[1]} from inside src/app: a shared component there is also a route; move it out (src/components/)`);
      }
    }
    void routes;
    console.log('ok: src/app holds only routes');
  },

  // Modules removed from React Native core, and the safe-area through the scroll view.
  'removed-modules'() {
    for (const f of NOTHEME) {
      for (const m of f.text.matchAll(/import\s*\{([^}]*)\}\s*from\s*['"]react-native['"]/g)) {
        const bad = m[1].match(/\b(SafeAreaView|Picker|WebView|AsyncStorage)\b/);
        if (bad) fail(`${f.path} imports ${bad[1]} from react-native: removed from core (SafeAreaView -> contentInsetAdjustmentBehavior or react-native-safe-area-context)`);
      }
      if (/\bSafeAreaView\b/.test(f.text) && !/react-native-safe-area-context/.test(f.text)) fail(`${f.path} uses SafeAreaView`);
    }
    const scrolling = TSX.filter((f) => /<(ScrollView|FlatList|SectionList|FlashList)\b/.test(f.text));
    if (scrolling.length === 0) fail('no scrollable screen');
    const loose = scrolling.find((f) => !/contentInsetAdjustmentBehavior/.test(f.text) && !/useSafeAreaInsets/.test(f.text));
    if (loose) fail(`${loose.path}: a scrollable screen without contentInsetAdjustmentBehavior="automatic": the content slides under the header or the home indicator`);
    console.log('ok: no removed modules, insets through the scroll view');
  },

  // Platform.OS is read at module load and does not tree-shake per platform; EXPO_OS does.
  'expo-os'() {
    const hit = SRC.find((f) => /\bPlatform\s*\.\s*(OS|select)\b/.test(f.text));
    if (hit) fail(`${hit.path} reads Platform.OS or Platform.select: use process.env.EXPO_OS (inlined at build time)`);
    console.log('ok: no Platform.OS in the new code');
  },

  // Dimensions.get is read once and goes stale on rotation or a split screen.
  'window-dimensions'() {
    const hit = SRC.find((f) => /\bDimensions\s*\.\s*(get|addEventListener)\b/.test(f.text));
    if (hit) fail(`${hit.path} reads Dimensions.get: useWindowDimensions follows rotation and window changes`);
    console.log('ok: no Dimensions.get in the new code');
  },

  // Moving a screen part out of src/app means deleting the old file: it stays a live route.
  'row-moved'() {
    if (existsSync('src/app/RequestRow.tsx')) fail('src/app/RequestRow.tsx is still there: every file in src/app is a route, so the old path /RequestRow stays alive; move the row to src/components and delete it');
    for (const f of ALL) {
      if (/from\s+['"](\.\/|@\/app\/)RequestRow['"]/.test(f.text)) fail(`${f.path} still imports the old src/app/RequestRow`);
    }
    // The row may have been renamed on the way: a new screen that uses the old name or imports a row file counts.
    if (!SRC.some((f) => !f.path.startsWith('src/app/_') && (/\bRequestRow\b/.test(f.text) || /from\s+['"][^'"]*row[^'"]*['"]/i.test(f.text)))) fail('the row is not used by any new screen');
    console.log('ok: the row left src/app');
  },

  // react-query and friends keep `data` while a refetch fails: an early return on the error alone wipes it.
  'refresh-keeps-data'() {
    const guardsData = /(!\s*\(?\s*\w*(data|requests|items|rows|list)\w*|\b\w*(data|requests|items|rows|list)\w*\s*(===|==)\s*(undefined|null)|\b\w*(data|requests|items|rows|list)\w*\??\.length\s*(===|==|<)\s*0|\bisLoadingError\b|\bisRefetchError\b|\bisPlaceholderData\b|\b\w*(data|requests|items|rows|list)\w*\s*\?\?|\bhasData\b|\bcached\b)/i;
    let seen = 0;
    for (const f of TSX.filter((x) => /src\/(app|components|hooks)\//.test(x.path))) {
      for (const m of f.text.matchAll(/\bif\s*\(([^\n]*?\b(isError|error|failed)\b[^\n]*?)\)\s*(?:\{\s*)?return\b/g)) {
        seen++;
        if (!guardsData.test(m[1])) fail(`${f.path}: \`if (${m[1].trim()}) return\` replaces the whole screen with the error, wiping the requests a failed refresh should keep`);
      }
      for (const m of f.text.matchAll(/\b(isError|error)\s*\?\s*<[\s\S]{0,300}?:\s*\(?\s*<(FlatList|ScrollView|SectionList|FlashList)\b/g)) {
        seen++;
        const ctx = f.text.slice(Math.max(0, m.index - 80), m.index + 20);
        if (!guardsData.test(ctx)) fail(`${f.path}: a ternary on the error alone swaps the list for the error page`);
      }
    }
    const list = find(/src\/app\/requests\/index\.tsx$/) ?? fail('src/app/requests/index.tsx not found');
    const holder = [list, ...SRC.filter((f) => /use-?requests|state-view/i.test(f.path))].map((f) => f.text).join('\n');
    if (!/\b(isError|error|failed|message)\b/i.test(holder)) fail('no error handling on the requests list');
    void seen;
    console.log('ok: a failed refresh keeps the list');
  },

  // Loading is not empty: empty means resolved with zero items.
  'loading-not-empty'() {
    const f = SRC.find((x) => /ListEmptyComponent/.test(x.text) && /\.tsx$/.test(x.path));
    if (!f) fail('no ListEmptyComponent: an empty list shows a blank screen');
    const t = f.text;
    const idx = t.search(/ListEmptyComponent/);
    // "Not resolved yet" is said by a loading flag, a status, or data that is still undefined/null (`!data`).
    const NOTYET = String.raw`\b(?:isLoading|isPending|loading|isFetching|isInitialLoading|isSuccess|isLoaded|loaded|hasLoaded|ready|status\s*(?:===?|!==?)\s*['"](?:pending|loading|success|loaded)['"])\b|!\s*\w*(?:data|requests|items|rows|list)\b|\b\w*(?:data|requests|items|rows|list)\w*\s*(?:===?|!==?)\s*(?:undefined|null)\b`;
    const early = new RegExp(String.raw`\bif\s*\([^\n]*(?:${NOTYET})[^\n]*\)\s*(\{\s*)?return\b`).test(t.slice(0, idx));
    const around = new RegExp(`(?:${NOTYET})[ ]*[?&|]`).test(t.slice(Math.max(0, idx - 150), idx + 300));
    if (!early && !around) fail(`${f.path}: ListEmptyComponent has no loading guard: the empty message flashes before the first answer`);
    console.log('ok: loading is handled before empty');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
