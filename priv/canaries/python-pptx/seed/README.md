# assembleia

The slides of a residents' association for its quarterly assembly, generated from the content in
`data/talk.json` (the title, the brand colour and one entry per section with its bullets, the
speaker's notes and, for some sections, an image).

- `gerar.py`: the generator. `python gerar.py` writes `saida.pptx` with python-pptx. Today it
  only makes the title slide.
- `data/talk.json`: the content. Edit the content there, not in the generator.
- `data/orcamento.png`: the chart of the budget section.

The board reads the deck on a projector in a hall: it has to be legible from the back row.
