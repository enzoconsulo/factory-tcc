# Milestone review - phase panel-after

- Reviewed at: 2026-12-10T02:09:38Z
- Model: opus-5
- Verdict: approved
- Model verdict: approved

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

none

## Notes

- [julgado] visual (note), `/board?project_id=1` at 1280 px: Seis das sete colunas estão vazias e se esticam até a altura das 76 tarefas de Done, empurrando para muito abaixo o que vier depois do quadro. Fix: Limitar a altura do quadro, com um 'Show all' ou rolagem interna em Done, para que equipe e lições fiquem ao alcance. Anchor: rubric 1: hierarchy; DESIGN.md Layout, Project board (team table beside pending lessons after the board)
- [julgado] visual (note), `/board?project_id=1` at 1280 px: O toggle 'Grow back by itself' continua verde e On ao lado de 'Autopilot Disabled', e 'Spend cap' e 'Maximum rounds' não dizem o que acontece se ficarem vazios. Fix: Mostrar o toggle Off e desabilitado enquanto o autopilot estiver Disabled, e pôr uma linha de ajuda em note sob cada um dos dois campos. Anchor: rubric 5: components of the tile; DESIGN.md Toggles e Fields (help in note, soft)
- [julgado] visual (note), `/console` at 1280 px: As linhas do console trazem só o id da tarefa (T-048), sem o projeto, e com mais de um projeto o operador não sabe de qual deles é o evento. Fix: Incluir o nome do projeto em soft no texto do evento, por exemplo 'x1-gastos T-048 reviewer'. Anchor: rubric 1: hierarchy; DESIGN.md Console line
- [julgado] visual (note), `/console` at 390 px: O nome do modelo quebra no hífen em várias linhas ('sonnet-' numa linha e '5, US$ 0.06' na outra), o que atrapalha comparar modelo e custo. Fix: Impedir a quebra dentro do nome do modelo (white-space: nowrap no modelo e no custo), de modo que a linha só quebre entre eles. Anchor: rubric 7: coherence between widths
- [julgado] visual (note), `/board` at 1280 px: Os ícones de estado (Idle, Done) e o '+' de 'New project' parecem menores e mais finos que os da tela de referência. Fix: Usar os ícones em 16px com viewBox 0 0 16 16 e stroke-width 1.8, como no final.html. Anchor: rubric 10: finish; DESIGN.md Run state (16px outline icon, 1.8 stroke)
- [julgado] visual (note), `/board?project_id=1` at 1280 px: The toggle 'Grow back by itself' is still green and On next to 'Autopilot Disabled'. Spend cap and Maximum rounds still have no help line saying what an empty value does. Fix: Show the toggle Off and disabled while autopilot is Disabled, and add a note-size soft help line under each of the two fields. Anchor: DESIGN.md Toggles / Fields (help in note, soft)
- [julgado] visual (note), `/board?project_id=1` at 1280 px: The six empty columns stretch to the height of the 76 tasks in Done. The team table and lessons that follow the board are pushed far down the page. Fix: Cap the board height with internal scrolling in Done, or show a limited number of tasks with a 'Show all' link. Anchor: rubric 1: hierarchy
- [julgado] visual (note), `/projects/new` at 1280 px: The form is left-aligned at 640px with the right half of the screen empty. The Domain field has no help text. Fix: Add a note-size help line under Domain listing the accepted values. Keep the 640px column as DESIGN.md says. Anchor: rubric 2: spacing rhythm

## Discarded

none

## Design conformity

- Against: _management/DESIGN.md
- Verdict: deviates
- Cor: conforme, com sinais sempre acompanhados de palavra ou ícone; só o placeholder 'my-project' parece um cinza fora da paleta e deveria ser soft.
- Tipografia: conforme; Schibsted Grotesk nas palavras e Red Hat Mono nos dados, com títulos, estados e botões na escala.
- Raios e profundidade: conformes, com superfícies planas, réguas de 1px, raios de 4px e 6px e nenhuma sombra.
- Componentes: cabeçalho, track, botões, campos, linhas do console e quadro de tarefas conformes; faltam as linhas de ajuda nos campos do autopilot.
- Ícones: os de estado e o '+' parecem menores e mais finos que o padrão de 16px com traço 1.8.
- Layout: conforme; em 390px os blocos de /board empilham e New project segue em uma coluna de até 640px.

## Scores

- rubric 1 hierarchy: 4 (first 4, second 4)
- rubric 2 spacing rhythm: 4 (first 4, second 4)
- rubric 3 palette fidelity: 4 (first 4, second 4)
- rubric 4 typography of the tile: 4 (first 4, second 5)
- rubric 5 components of the tile: 4 (first 4, second 4)
- rubric 6 states: 4 (first 4, second 4)
- rubric 7 coherence between widths: 4 (first 4, second 4)
- rubric 10 finish: 4 (first 4, second 4)
Minimum: 3 per item, mean 3.5
Result: passed

Second judge: sonnet-5
