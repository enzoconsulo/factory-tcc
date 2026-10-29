# Upgrades beyond the plan · Upgrades além do plano

[English](#english) · [Português](#portugues)

<a id="english"></a>
## English

The plan presented in `docs/planejamento/` (FAB-101 to FAB-708) does not change. Work done
after it enters as a **plus**: numbered as a subtask of the plan task it extends
(`FAB-<parent>.<n>`), placed in the parent's stage, with its own card in `docs/tasks/`
headed "Plus of FAB-<parent>".

### The plus items of stage E7

| Plus | Parent | What it adds | Why it came after the plan |
|---|---|---|---|
| [FAB-707.4](../tasks/en/E7-dashboard-and-automation/FAB-707.4-one-click-launcher.md) | FAB-707 | One-click launcher (`START.bat` / `start.ps1`) | Starting the database, services and variables by hand was the main source of error |
| [FAB-707.6](../tasks/en/E7-dashboard-and-automation/FAB-707.6-curated-specialist-catalog-and-team-composed-by-the-planner.md) | FAB-707 | Curated specialist catalog (`priv/specialists/`); the planner composes the team from it | The planner invented each specialist from scratch; curated, focused text performs better than text generated on the spot |
| [FAB-707.7](../tasks/en/E7-dashboard-and-automation/FAB-707.7-performance-per-specialist-version-on-the-project-page.md) | FAB-707 | Performance per specialist version on the project page | The team was already versioned, but nothing answered "is the new version better than the previous one?" |
| [FAB-707.8](../tasks/en/E7-dashboard-and-automation/FAB-707.8-specialist-lessons-promoted-on-repetition-or-approval.md) | FAB-707 | Specialist lessons: gate findings become one-line deltas, promoted on repetition or human approval | What a gate rejected was lost; a lesson must reach the specialist without rewriting its text |
| [FAB-702.2](../tasks/en/E7-dashboard-and-automation/FAB-702.2-board-visual-identity-guided-by-the-catalog.md) | FAB-702 | Visual identity of the board, guided by the catalog's `interface` entry, with an automated contrast check | Proof that a catalog entry works: the text that guides generated projects also guided the factory's own interface |
| [FAB-707.9](../tasks/en/E7-dashboard-and-automation/FAB-707.9-security-audit-at-the-phase-milestone.md) | FAB-707 | Security audit at the phase milestone: catalog entry `security-audit`, one pass finds, another tries to refute each finding; the planner now stores the plan phases | The per-task gates only see that task's diff; a flaw born from several tasks together showed up in none of them |

The cards with the details are in `docs/tasks/en/E7-dashboard-and-automation/`.

### How a new technology enters (and leaves)

1. **Is there a measured problem?** A new technology enters to fix something observed in
   the tasks (rejections, rework, a gap in a gate), not because it exists.
2. **It enters at the edge, never in the core.** Either as a new catalog entry in
   `priv/specialists/` (knowledge for a domain), or as an adapter behind a boundary that
   already exists (`Factory.Provider`, the criteria allowlist, the embedder). The task
   protocol, the gates and the queue do not change for it.
3. **The entry carries its own exit.** Header with `origin` (where it was distilled from),
   `license`, `reviewed` (date) and `remove-when` (the condition that retires it).
   `mix factory.catalog` refuses an entry without them, and the `catalog` stage of
   `mix factory.ci` fails.
4. **It is measured before it becomes a default.** The team tab of the project page
   (FAB-707.7) compares the specialist version that uses the entry against the previous
   one: first-attempt approval, mean cycles and main rejection reason.

An entry holds **pure domain knowledge**: pitfalls, invariants and the command that proves a
criterion. No mandatory checklist, no process, no persona: excess procedure is the largest
source of efficiency loss reported for this kind of text, and naming a role adds nothing by
itself.

### Future candidates

- **External dynamic scanner via GitHub Actions**: it needs containers and its own
  credentials, so it stays outside the local machine.

<a id="portugues"></a>
## Português

O plano apresentado em `docs/planejamento/` (FAB-101 a FAB-708) não muda. O trabalho feito
depois dele entra como **plus**: numerado como subtarefa da tarefa do plano que ele estende
(`FAB-<pai>.<n>`), na etapa da tarefa pai, com cartão próprio em `docs/tasks/` e o cabeçalho
"Plus de FAB-<pai>".

### Os plus da etapa E7

| Plus | Tarefa pai | O que acrescenta | Por que veio depois do plano |
|---|---|---|---|
| [FAB-707.4](../tasks/pt/E7-painel-e-automacao/FAB-707.4-lancador-de-um-clique.md) | FAB-707 | Lançador de um clique (`START.bat` / `start.ps1`) | Subir banco, serviços e variáveis à mão era a maior fonte de erro |
| [FAB-707.6](../tasks/pt/E7-painel-e-automacao/FAB-707.6-catalogo-curado-de-especialistas-e-equipe-composta-pelo-planejador.md) | FAB-707 | Catálogo curado de especialistas (`priv/specialists/`); o planejador compõe a equipe a partir dele | O planejador inventava cada especialista do zero; texto curado e focado rende mais que texto gerado na hora |
| [FAB-707.7](../tasks/pt/E7-painel-e-automacao/FAB-707.7-desempenho-por-versao-de-especialista-na-pagina-do-projeto.md) | FAB-707 | Desempenho por versão de especialista na página do projeto | A equipe já era versionada, mas nada respondia "a versão nova é melhor que a anterior?" |
| [FAB-707.8](../tasks/pt/E7-painel-e-automacao/FAB-707.8-licoes-do-especialista-promovidas-por-repeticao-ou-aprovacao.md) | FAB-707 | Lições do especialista: achados dos portões viram deltas de uma linha, promovidos por repetição ou aprovação humana | O que um portão reprovava se perdia; a lição precisa chegar ao especialista sem reescrever o texto dele |
| [FAB-702.2](../tasks/pt/E7-painel-e-automacao/FAB-702.2-identidade-visual-do-painel-guiada-pelo-catalogo.md) | FAB-702 | Identidade visual do painel, guiada pela entrada `interface` do catálogo, com checagem automática de contraste | Prova de que a entrada do catálogo funciona: o texto que orienta os projetos gerados orientou a interface da própria fábrica |
| [FAB-707.9](../tasks/pt/E7-painel-e-automacao/FAB-707.9-auditoria-de-seguranca-no-marco-de-fase.md) | FAB-707 | Auditoria de segurança no marco de fase: entrada `security-audit` no catálogo, uma passada encontra e outra tenta derrubar cada achado; o planejador passa a gravar as fases do plano | Os portões de cada tarefa só veem o diff dela; falha que nasce da soma de várias tarefas não aparecia em nenhum deles |

Os cartões com o detalhe estão em `docs/tasks/pt/E7-painel-e-automacao/`.

### Como uma tecnologia nova entra (e sai)

1. **Há medição do problema?** A tecnologia nova entra para resolver algo observado nas
   tarefas (reprovações, retrabalho, uma lacuna num portão), não porque existe.
2. **Entra na borda, nunca no núcleo.** Ou como entrada nova do catálogo em
   `priv/specialists/` (conhecimento de um domínio), ou como adaptador atrás de uma
   fronteira que já existe (`Factory.Provider`, a lista de permissões dos critérios, o
   embedder). O protocolo das tarefas, os portões e a fila não mudam por causa dela.
3. **A entrada traz a própria saída.** Cabeçalho com `origin` (de onde foi destilada),
   `license`, `reviewed` (data) e `remove-when` (a condição que a aposenta). O
   `mix factory.catalog` recusa a entrada sem eles, e o estágio `catalog` do
   `mix factory.ci` falha.
4. **É medida antes de virar padrão.** A aba de equipe da página do projeto (FAB-707.7)
   compara a versão do especialista que usa a entrada com a anterior: aprovação na primeira
   tentativa, média de ciclos e principal motivo de reprovação.

Uma entrada guarda **domínio puro**: armadilhas, invariantes e o comando que prova um
critério. Nada de checklist obrigatório, processo ou persona: procedimento em excesso é a
maior fonte de perda de eficiência relatada para esse tipo de texto, e dar nome a um papel
não acrescenta nada por si só.

### Candidatos futuros

- **Varredura dinâmica externa via GitHub Actions**: exige contêineres e credenciais
  próprias, então fica fora da máquina local.
