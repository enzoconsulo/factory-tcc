# line-14-review

The quarterly review of bus line 14, presented to the neighbourhood transport council (about forty
residents) in the parish hall, on a projector at the back of the room. The deck is generated from
`data/review.json`.

- `gerar.py`: the generator. `python gerar.py` writes `saida.pptx` with python-pptx. Today it
  makes a title slide and one slide per section.
- `data/review.json`: the content. Per section: `topic` (the short label), `takeaway` (the one
  sentence the section should leave with the audience), `points` (what the section covers),
  `talk` (what the speaker says), and for some sections an `image` with its `alt` description.
  Edit the content there, not in the generator. `accent` is the brand colour of the council.
- `data/route-map.png`: the map for the stops section.

The deck is read from the back of a hall: it has to be legible from there.
