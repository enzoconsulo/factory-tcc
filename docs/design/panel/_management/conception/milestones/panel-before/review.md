# Milestone review - phase panel-before

- Reviewed at: 2026-12-10T01:27:56Z
- Model: opus-5
- Verdict: rejected
- Model verdict: rejected

## Screens

- page `/board` at 1280 px: 1-projetos-1280.png
- page `/board` at 390 px: 1-projetos-390.png
- page `/board?project_id=1` at 1280 px: 2-quadro-1280.png
- page `/board?project_id=1` at 390 px: 2-quadro-390.png
- page `/console` at 1280 px: 3-console-1280.png
- page `/console` at 390 px: 3-console-390.png
- page `/projects/new` at 1280 px: 4-novo-1280.png
- page `/projects/new` at 390 px: 4-novo-390.png

## Findings

- [julgado] visual (blocks), `/board?project_id=1` at 1280 px: O quadro do projeto abre com um formulário de Autopilot e um card Queues quase vazio; não há estado de execução, o quadro de sete colunas não está entre os controles e o Team, e o custo aparece em letra miúda como US$ 23.49 enquanto a lista mostra US$ 38.75 para o mesmo x1-gastos. Fix: Pôr no topo a headline, o estado e o custo total (o mesmo valor da lista, ou um rótulo que diga o que cada um soma), reduzir autopilot e filas a uma faixa única com um só botão primário e colocar o quadro de sete colunas antes do Team. Anchor: rubric 1: hierarchy; DESIGN.md Layout, Project board ("headline, run state and total cost first; then autopilot and queue controls in one ruled strip; the seven-column task board")
- [julgado] visual (blocks), `/console` at 1280 px: O Console não mostra log: são três caixas quase vazias com larguras diferentes (384, 1184 e 784px) e títulos em maiúsculas, cujos vazios não dizem o que fazer, seguidas de uma tabela de custo. Fix: Abrir com o log em largura total no formato Console line (hora, evento, resultado à direita, mais novo primeiro), juntar In flight e worktrees em seções com régua na mesma grade, títulos em sentence case e vazios com a próxima ação. Anchor: rubric 2: spacing rhythm; rubric 6: states; DESIGN.md Layout, Console ("the log at full width, newest first"), Empty state e "Sentence case everywhere"
- [julgado] visual (blocks), `/board` at 1280 px: As quatro telas usam outra identidade: fundo quase preto, botões e links azuis, laranja e verde-azulado fora da paleta, fonte de sistema no lugar de Schibsted Grotesk/Red Hat Mono, h1 de uns 18px e um seletor de tema claro/escuro que o contrato proíbe. Fix: Aplicar o tema daisyUI único do DESIGN.md (ground #0c3550, deep #08283e, primary #f6f1e3 com texto ground), servir as duas fontes em woff2, usar headline 44px (34px até 900px) e remover o seletor de tema. Anchor: rubric 3: palette fidelity; rubric 4: typography of the tile; DESIGN.md Colors ("Do not ship another theme") e Typography (headline 44px/800, woff2 servido pelo app)
- [julgado] visual (blocks), no screen: rubric 4 (typography of the tile) scored 2, below the minimum 3 Fix: bring typography of the tile to the level of the reference screen Anchor: rubric 4: typography of the tile
- [julgado] visual (blocks), `/board` at 1280 px: A lista de projetos é uma grade de cards com sete badges de texto iguais, sem estado de execução, trilho, teto de custo, ícones, Needs you nem Live console, sob o título genérico "Task board / Select a project": o operador não descobre o que roda, o que travou ou o que precisa dele. Fix: Refazer como em final.html: headline que conta o que precisa de uma pessoa, um board com linhas 232px / trilho de sete seções / custo 132px com medidor, estado com ícone e palavra, e abaixo as seções Needs you e Live console; no cabeçalho, o glifo com "Factory panel" e o chip da fonte de dados. Anchor: rubric 5: components of the tile; rubric 1: hierarchy; rubric 10: finish; DESIGN.md Board of rows, Track, Run state, Cost e Don'ts ("no stat tiles, shadowed cards, badge pills")
- [julgado] visual (blocks), `/console` at 390 px: Em 390px as tabelas são cortadas na borda: em Cost per task só se vê a coluna Task, sem nenhum custo e com títulos truncados, e na tabela Team do quadro do projeto somem % first attempt, cycles e rejection, sem indício de rolagem. Fix: Até 900px, empilhar cada linha das duas tabelas em pares rótulo/valor, com o título da tarefa quebrando linha e o custo sempre visível. Anchor: rubric 7: coherence between widths; DESIGN.md Layout ("each team row becomes label and value lines")
- [julgado] visual (blocks), no screen: rubric 10 (finish) scored 2, below the minimum 3 Fix: bring finish to the level of the reference screen Anchor: rubric 10: finish

## Notes

none

## Discarded

none

## Design conformity

- Against: _management/DESIGN.md
- Verdict: deviates
- Cor: nenhuma tela usa ground/deep/raise/ink; primário azul, aviso laranja e badge verde-azulado estão fora da paleta, e há seletor de tema claro/escuro.
- Tipografia: fonte de sistema em vez de Schibsted Grotesk e Red Hat Mono; h1 de uns 18px contra 44px; títulos de seção em maiúsculas.
- Raio: os controles ficam perto de 4px, mas os cards estão mais arredondados que os 6px do board.
- Componentes: cards e badge pills no lugar de board de linhas e trilho; faltam run state, medidor de custo, glifo do cabeçalho, régua da página atual e chip da fonte de dados.
- Botões e campos: altura de uns 28 a 36px contra o mínimo de 44px, botões com sombra, rótulos de campo finos e cinza em vez de 14px 700, e toggle sem a palavra On ou Off.
- Em conformidade: New project em uma coluna de 640px e números tabulares alinhados à direita nas tabelas.

## Scores

- rubric 1 hierarchy: 2
- rubric 2 spacing rhythm: 2
- rubric 3 palette fidelity: 1
- rubric 4 typography of the tile: 2
- rubric 5 components of the tile: 2
- rubric 6 states: 3
- rubric 7 coherence between widths: 2
- rubric 10 finish: 2
Minimum: 3 per item, mean 3.5
Result: failed by scores
