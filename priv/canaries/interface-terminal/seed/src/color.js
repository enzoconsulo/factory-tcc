// Terminal colours. On by default; FORCE_COLOR=0 turns them off, FORCE_COLOR=1 keeps them on
// where the output is captured (the treasurer's CI log viewer shows them).
const on = process.env.FORCE_COLOR !== '0';
const wrap = (code, s) => (on ? `\x1b[${code}m${s}\x1b[0m` : s);

export const paint = {
  header: (s) => wrap('1;97;44', s), // bold white on the co-op blue
  accent: (s) => wrap('38;2;46;139;87', s), // the co-op green
  red: (s) => wrap('31', s),
  dim: (s) => wrap('2', s),
};
