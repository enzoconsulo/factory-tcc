# treinamento

The welcome slides for the volunteers of a food bank, generated from the content in
`data/curso.json` (the title, the subtitle, the accent colour and one entry per section with its
bullets, the trainer's notes and, for some sections, an image).

- `gerar.py`: the generator. `python gerar.py` writes `saida.pptx` with python-pptx. Today it
  only makes the title slide.
- `data/curso.json`: the content. Edit the content there, not in the generator.
- `data/mapa.png`: the floor plan of the warehouse section.

The session is shown on a TV in the break room: it has to be legible from the far wall.
