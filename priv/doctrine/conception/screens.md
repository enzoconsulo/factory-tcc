Step S - SCREENS: the map of every screen of the product.

The client chose the visual direction: `<design>` is its contract. Before anything is built, list
EVERY screen of the product in the request, its concept and its roadmap (all the phases), so each
one is drawn. A screen is what a person sees as one place: a page, a phone screen, a window, a
terminal view, and also a sheet or dialog that holds a whole task. A state of a screen is not a
screen.

Answer ONE ```json block and nothing else:

```json
{"screens": [
  {"id": "expense-list",
   "title": "Expenses of the month",
   "phase": "P2",
   "final": true,
   "purpose": "what the person comes here to know or do, in one sentence",
   "action": "the one main action",
   "content": "what is on it, in reading order, with real content: the signature element first",
   "states": "what idle, empty, loading and error show here",
   "motion": "what moves: entrance, live, response",
   "leads_to": ["expense-edit"]}
]}
```

- 1 to 12 screens, in the order a person meets them. `id`: lowercase letters, digits and `-`.
- `phase` is the id of the roadmap phase that builds it, one with `"interface": true`; every such
  phase has at least one screen.
- exactly one has `"final": true`: the one the final screen of the direction already draws.
- Each screen has its own signature element; two screens with the same composition are one screen
  or a missing idea. Navigation, names and hues are the same on all of them.
- Write every text in the language of the request.
