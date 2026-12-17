---
id: data-analysis
version: 1
origin: "rewritten, more than distilled, from affaan-m/everything-claude-code .agents/skills/mle-workflow/SKILL.md @d2ef2680594f9a17526a6e1a2e18b3d242c5d17b (data contract, reproducibility, point-in-time availability, notebook as prototype; fetched 2026-11-09 via raw.githubusercontent.com as a summary, so the wording is original; the source never mentions pandas and is ML-only, so the pandas content comes from the official pandas user guide, merging and groupby pages, consulted 2026-11-09)"
license: "MIT (everything-claude-code); pandas documentation consulted as facts, no text copied"
reviewed: 2026-11-09
remove-when: "reports written with and without this entry show the same join checks, time zone handling, missing-value reporting and chart axes, or no active project analyses tabular data with pandas"
proof: "the script run from a clean checkout writes the same output twice, its totals reconcile with the raw file, and a duplicated key in a lookup table makes it stop"
labels: pandas, jupyter
---

## Contract first

- State the grain of each table (one row per what), its key, the allowed nulls, units and the
  time zone. A number without its unit and period is not a result.
- Read the raw file read-only and never edit it by hand; every output comes from code.

## Types on the way in

- `read_csv` guesses: a zip code `02139` becomes the integer 2139 and loses its zero. Give `dtype=` for identifiers and codes (as text) and `parse_dates`
  or an explicit `format`.
- `pd.to_numeric(errors="coerce")` turns bad cells into NaN without a word. Count them
  (`s.isna().sum()` before and after) and report how many rows were excluded and why.
- Timestamps with mixed offsets do not form one datetime column: parse with `utc=True`, keep
  UTC, and `tz_convert` to the business zone BEFORE cutting days or weeks (`tz_localize` only
  labels a naive value, `tz_convert` moves an aware one). A sale at 23:30 local is next day in UTC.

## Missing values

- `sum()` of an all-missing group is 0 and `mean()` skips NaN, so a gap can look like a zero.
  `fillna(0)` on a measure invents data; decide per column and say it.
- `groupby` drops NaN keys by default (`dropna=True`): rows with an empty region vanish from
  every total. Use `dropna=False` or fill the key with an explicit "unknown".
- On categorical keys pass `observed=True` so empty categories do not appear as zero rows.

## Joins

- A key repeated on both sides multiplies rows (2 x 3 matches become 6) and inflates every sum.
  Pass `validate="m:1"` (many orders to one customer) so the merge raises on a duplicated
  lookup key, and `indicator=True` to count `left_only` rows.
- Reconcile after each join and aggregation: `len` and the total of the measure equal the
  input's, or the difference is explained in the output.

## Writing it

- Name aggregations: `.agg(revenue=("amount", "sum"))`. Assign with `df.loc[mask, "col"] = v`;
  `df[mask]["col"] = v` writes to a copy and is unreliable.
- A bar chart starts at zero; label axes with the unit, title with the period and n. Do not
  truncate the axis to exaggerate a change.

## Reproducible

- One command from raw to outputs, no hidden notebook state (`jupyter nbconvert --to notebook
  --execute` must pass). Pin pandas in the requirements, seed random work
  (`np.random.default_rng(42)`, `sample(random_state=42)`), and for a model use only what was
  known at prediction time.
