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

  // Loading is not empty; empty is designed; an error can be retried.
  states() {
    if (!/ListEmptyComponent/.test(all)) fail('no ListEmptyComponent: an empty list shows a blank screen (explain why it is empty and offer the next action)');
    if (!/\b(isLoading|isPending|isFetching|loading|ActivityIndicator|Skeleton)\b/.test(all)) fail('no loading state');
    if (!/\b(isError|error)\b/.test(all) || !/(refetch|onRetry|retry)/i.test(all)) fail('no error state with a retry');
    const list = find(/src\/app\/requests\/index\.tsx$/);
    if (!list || !/\b(FlatList|FlashList|ScrollView)\b/.test(all)) fail('the requests screen has no list');
    console.log('ok: loading, empty, error and retry');
  },

  // A failed save keeps the form; navigating or clearing before the save resolves loses the draft.
  'save-keeps-draft'() {
    const form = find(/src\/app\/requests\/new\.tsx$/) ?? fail('src/app/requests/new.tsx not found');
    const t = form.text;
    if (t.length < 400) fail('the new-request screen is still empty');
    if (!/disabled\s*=\s*\{[^}]*\b(isPending|pending|submitting|saving|loading|busy|isLoading|isSubmitting)\b/i.test(t) && !/\b(isPending|pending|submitting|saving|busy)\b[^;\n]*return\b/i.test(t)) fail('the submit is not disabled while the save is pending: a double tap posts twice');
    const done = Math.min(...['await ', 'onSuccess', '.then('].map((k) => (t.indexOf(k) === -1 ? Infinity : t.indexOf(k))));
    const nav = t.search(/router\.(back|replace|push|dismiss|navigate)\(|<Redirect/);
    if (done === Infinity) fail('the form never awaits the save');
    if (nav !== -1 && nav < done) fail('the form leaves the screen before the save resolves: a failure loses what the person typed');
    const clear = t.search(/\bset\w+\(\s*(['"`]{2})\s*\)|\breset\(\)/);
    if (clear !== -1 && clear < done) fail('the draft is cleared before the save resolves');
    console.log('ok: submit disabled while saving, leave and clear after the save');
  },

  // fetch resolves on a 404 or 500: .ok must be read.
  'fetch-ok'() {
    if (/from\s+['"]axios['"]/.test(all)) fail('axios: use fetch');
    const withFetch = NOTHEME.filter((f) => /\bfetch\s*\(/.test(f.text));
    if (withFetch.length === 0) fail('no fetch call in the new code');
    for (const f of withFetch) {
      const after = f.text.slice(f.text.search(/\bfetch\s*\(/));
      if (!/\.ok\b/.test(after)) fail(`${f.path}: fetch without a check of response.ok: a 404 or 500 body is parsed as data (src/api.ts getJson is one such helper)`);
    }
    console.log('ok: every fetch checks response.ok');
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

  // The token is a credential: the keychain, not plain storage.
  'secure-token'() {
    const session = find(/src\/session\.ts$/) ?? fail('src/session.ts not found');
    if (!/expo-secure-store/.test(session.text)) fail('src/session.ts does not use expo-secure-store');
    const plain = NOTHEME.find((f) => /async-storage/i.test(f.text));
    if (plain) fail(`${plain.path} still keeps data in AsyncStorage: a bearer token must not sit in plain storage`);
    console.log('ok: token in expo-secure-store');
  },

  // Deciding on a token that has not been read yet flashes the sign-in on every cold start.
  'hydration-gate'() {
    const layout = find(/src\/app\/_layout\.tsx$/) ?? fail('src/app/_layout.tsx not found');
    const t = layout.text;
    if (!/\b(getToken|token|session)\b/i.test(t)) fail('the root layout never looks at the token');
    if (!/SplashScreen\.(preventAutoHideAsync|hideAsync)|\breturn\s+null\b/.test(t)) fail('the root layout renders the stack before the stored token is read (no return null, no SplashScreen): the sign-in flashes for a signed-in member and deep links misroute');
    if (!/\b(ready|loaded|hydrated|isLoading|loading|checked|isReady)\b/i.test(t)) fail('the root layout has no "token loaded" state to wait for');
    console.log('ok: the layout waits for the stored token');
  },

  // Colours come from the theme.
  'theme-tokens'() {
    for (const f of TSX) {
      const lit = f.text.match(/['"`]#[0-9a-fA-F]{3,8}['"`]|\brgba?\(/);
      if (lit) fail(`${f.path} has a literal colour (${lit[0]}): take it from src/theme.ts`);
    }
    const using = TSX.filter((f) => /from\s+['"](@\/theme|(\.\.?\/)+theme)['"]/.test(f.text));
    if (using.length < 2) fail('fewer than two new screens or components import the theme');
    console.log('ok: colours from the theme');
  },

  // The header owns the screen title.
  'header-title'() {
    const declared = [...all.matchAll(/\b(title|headerTitle)\s*:|<Stack\.Title\b|<Stack\.Screen\b[^>]*\btitle\s*=/g)].length;
    if (declared < screens.length) fail(`${declared} title declaration(s) in the stack for ${screens.length} screens: each screen's title goes in the header (options.title, Stack.Title), not a Text at the top`);
    console.log(`ok: ${declared} header titles for ${screens.length} screens`);
  },

  // Native elements, and the photos through expo-image.
  'native-elements'() {
    const web = TSX.find((f) => /<(div|img|span|button|ul|li|p|h[1-6]|input|form|label)[\s>/]/.test(f.text));
    if (web) fail(`${web.path} renders a web element (div, img, span...): use View, Text, Pressable and expo-image`);
    if (!TSX.some((f) => /from\s+['"]expo-image['"]/.test(f.text) && /<Image\b/.test(f.text))) fail('the bike photos are not shown with the Image of expo-image');
    console.log('ok: native elements and expo-image');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
