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
| [FAB-707.11](../tasks/en/E7-dashboard-and-automation/FAB-707.11-project-stack-decided-by-code.md) | FAB-707 | Project stack decided by code (`Factory.Stack`): a technology named in the request binds, a deviation from the type's default needs a criterion and a reason | Letting the model pick the stack leans it toward what it knows best; the stack must be project data for the catalog to know what to inject |
| [FAB-707.12](../tasks/en/E7-dashboard-and-automation/FAB-707.12-catalog-entries-injected-into-the-dispatch-by-stack-and-area.md) | FAB-707 | Entries labelled and injected into each dispatch: up to 2 by stack, 1 by task area, recorded in `dispatches.injected_entries` | A catalog entry only reached the builder if the planner picked it; the choice now lives in code and leaves a record |
| [FAB-707.13](../tasks/en/E7-dashboard-and-automation/FAB-707.13-nine-new-catalog-entries.md) | FAB-707 | Nine new catalog entries (14 in total), all reachable from the stack | A stack label with no entry left the dispatch without curated knowledge |
| [FAB-707.14](../tasks/en/E7-dashboard-and-automation/FAB-707.14-project-profile-and-catalog-gap-as-a-task.md) | FAB-707 | Project profile derived from its files and sent in every dispatch; a catalog gap becomes a blocked task | Old projects were not born with a stack; what the catalog does not cover must be visible |
| [FAB-707.15](../tasks/en/E7-dashboard-and-automation/FAB-707.15-lean-a-b-canary-to-measure-a-catalog-entry.md) | FAB-707 | Lean A/B canary (`mix factory.canary`): the same mini-project WITH and WITHOUT an entry, hidden criteria, keep or retire | Each entry promises an exit (`remove-when`); without a measurement nobody knows when to take it |

The cards with the details are in `docs/tasks/en/E7-dashboard-and-automation/`.

### Catalog entries added with FAB-707.13

Nine entries joined the five that existed (14 in total). Each one is reachable from some stack
(or, for `interface`, `sql-ecto` and `security-audit`, by task area or milestone).

| Entry | When it applies | Proof |
|---|---|---|
| `node-core` | CLI, HTTP/WebSocket server or script in plain Node | `node --test` |
| `python-pytest` | Python project with tests in pytest | `uv run pytest` |
| `python-pptx` | Generation of a `.pptx` presentation | the generator run with the project's verifier |
| `document` | Generation of a `.docx` document and derived `.md`/`.pdf` | the generator run with the verifier that rereads the `.docx` |
| `python-fastapi` | Python API with FastAPI + pydantic v2 + SQLAlchemy async | `uv run pytest` |
| `go-core` | Go project | `go test ./...` and `go vet ./...` |
| `rust-core` | Rust project | `cargo test` and `cargo clippy --all-targets -- -D warnings` |
| `playwright-e2e` | E2E test with Playwright | `npx playwright test` |
| `docker-compose` | Dockerfile and Docker Compose | `docker compose config` and `docker build` |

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
5. **It is measured with the canary before it is retired.** `mix factory.canary <mini-project>
   --n 10` builds the same mini-project n times WITH the entry and n WITHOUT it, checks
   criteria the agent never saw and answers `keep` or `retire` (FAB-707.15). An entry is retired
   only if it ties on every model tested; a gain of 30% of the runs on any criterion, or a
   higher mean score, keeps it. Measured on 7 entries, two models, n=10 per arm: none tied,
   all stayed, and a criterion where an entry made things worse (contrast in `interface`) was
   fixed. The table is in the FAB-707.15 card.

An entry holds **pure domain knowledge**: pitfalls, invariants and the command that proves a
criterion. No mandatory checklist, no process, no persona: excess procedure is the largest
source of efficiency loss reported for this kind of text, and naming a role adds nothing by
itself.

### Why the catalog is tested with canaries

A canary is a small A/B test: the same mini-project built by the factory's own agents WITH a
catalog entry and WITHOUT it, scored afterwards against hidden criteria. It answers three
questions: does the entry **reach** the agent, does it change the result **in the direction it
teaches**, and does it **break** anything that worked without it. It is needed because each of
these failures was observed, and none of them shows up by reading the entry:

1. **Knowledge can be ignored.** Text placed in the dispatch is not necessarily used: an index
   of entries offered on demand was never consulted until the agent was told when to use it
   (FAB-707.18, FAB-707.23).
2. **Knowledge can make things worse.** The first `docker-compose` entry had a single example
   pinning one image tag; the agent learned to pin only that one and left the others floating,
   doing worse than with no entry at all. Rewritten, it stayed. The same happened to the
   contrast rule in `interface`.
3. **The model often already knows.** For several domains the arm without the entry already
   passed most criteria. Without measuring, the catalog grows with text that only takes space
   in every dispatch.
4. **The test itself can be wrong.** Some hidden criteria rejected correct code (a pattern
   that only matched one line, an alias, a status code mentioned in a comment). Rule adopted:
   a criterion that fails on both arms, or an arm WITH the entry doing worse than WITHOUT,
   makes the check suspect first; the canary records why each check failed and can keep the
   final tree of each run, so a fixed check is rescored without running again.

**Design.** The request is neutral and never states the criteria; the seed carries legacy code
that makes the obvious path the wrong one; criteria are static and hidden. Calibration runs
only the arm WITHOUT the entry and drops criteria it already passes. A tie keeps the entry;
only an entry that makes things worse without a 30% gain on any criterion leaves. An entry
that reaches 0.9 is run again on a second seed from another domain and must stay within 0.1.

**Limits.** The criteria come from the entry itself, which favours the arm WITH it by
construction; calibration keeps only criteria where the arm WITHOUT fails, which inflates the
difference; some criteria measure adherence to the entry's doctrine, not quality; the checks
are textual and do not compile or run the code; with n=3 each run is worth 0.33 per criterion,
so differences under 0.1 are noise; a second seed by the same author measures transfer, not
real value. The canary is therefore a test of **reach, direction and regression**. Whether the
catalog improves real projects (less rework, fewer defects) is answered by the A/B on the test
projects (FAB-707.17), not by the canary.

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
| [FAB-707.11](../tasks/pt/E7-painel-e-automacao/FAB-707.11-pilha-do-projeto-decidida-por-codigo.md) | FAB-707 | Pilha do projeto decidida por código (`Factory.Stack`): tecnologia citada no pedido manda, desvio do padrão do tipo exige critério e motivo | Deixar o modelo escolher a pilha o inclina ao que ele conhece melhor; a pilha precisa ser dado do projeto para o catálogo saber o que injetar |
| [FAB-707.12](../tasks/pt/E7-painel-e-automacao/FAB-707.12-entradas-do-catalogo-injetadas-no-despacho-por-pilha-e-area.md) | FAB-707 | Entradas etiquetadas e injetadas em cada despacho: até 2 pela pilha, 1 pela área da tarefa, registradas em `dispatches.injected_entries` | A entrada do catálogo só chegava ao construtor se o planejador a escolhesse; a escolha agora está em código e deixa rastro |
| [FAB-707.13](../tasks/pt/E7-painel-e-automacao/FAB-707.13-nove-entradas-novas-no-catalogo.md) | FAB-707 | Nove entradas novas no catálogo (14 ao todo), todas alcançáveis pela pilha | Rótulo da pilha sem entrada deixava o despacho sem conhecimento curado |
| [FAB-707.14](../tasks/pt/E7-painel-e-automacao/FAB-707.14-perfil-do-projeto-e-lacuna-de-catalogo-como-tarefa.md) | FAB-707 | Perfil do projeto derivado dos arquivos e enviado em todo despacho; lacuna de catálogo vira tarefa bloqueada | Projeto antigo não nasceu com pilha; o que o catálogo não cobre precisa ficar visível |
| [FAB-707.15](../tasks/pt/E7-painel-e-automacao/FAB-707.15-canario-a-b-enxuto-para-medir-uma-entrada-do-catalogo.md) | FAB-707 | Canário A/B enxuto (`mix factory.canary`): o mesmo mini-projeto COM e SEM uma entrada, critérios ocultos, manter ou aposentar | Cada entrada promete uma saída (`remove-when`); sem medição ninguém sabe quando cumpri-la |

Os cartões com o detalhe estão em `docs/tasks/pt/E7-painel-e-automacao/`.

### Entradas do catálogo acrescentadas com a FAB-707.13

Nove entradas se somaram às cinco que já existiam (14 ao todo). Cada uma é alcançável por
alguma pilha (ou, no caso de `interface`, `sql-ecto` e `security-audit`, pela área da tarefa
ou pelo marco).

| Entrada | Quando vale | Prova |
|---|---|---|
| `node-core` | CLI, servidor HTTP/WebSocket ou script em Node puro | `node --test` |
| `python-pytest` | Projeto Python com testes em pytest | `uv run pytest` |
| `python-pptx` | Geração de apresentação `.pptx` | o gerador rodado com o verificador do projeto |
| `document` | Geração de documento `.docx` e `.md`/`.pdf` derivados | o gerador rodado com o verificador que relê o `.docx` |
| `python-fastapi` | API Python com FastAPI + pydantic v2 + SQLAlchemy async | `uv run pytest` |
| `go-core` | Projeto em Go | `go test ./...` e `go vet ./...` |
| `rust-core` | Projeto em Rust | `cargo test` e `cargo clippy --all-targets -- -D warnings` |
| `playwright-e2e` | Teste E2E com Playwright | `npx playwright test` |
| `docker-compose` | Dockerfile e Docker Compose | `docker compose config` e `docker build` |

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
5. **É medida com o canário antes de ser aposentada.** `mix factory.canary <mini-projeto>
   --n 10` faz o mesmo mini-projeto n vezes COM a entrada e n SEM ela, confere critérios que o
   agente nunca viu e responde `keep` ou `retire` (FAB-707.15). A entrada só é aposentada se
   empatar em todos os modelos testados; ganho de 30% das execuções em qualquer critério, ou
   nota média maior, a mantém. Medido em 7 entradas, dois modelos, n=10 por braço: nenhuma
   empatou, todas ficaram, e um critério em que uma entrada piorava o resultado (contraste na
   `interface`) foi corrigido. A tabela está no cartão da FAB-707.15.

Uma entrada guarda **domínio puro**: armadilhas, invariantes e o comando que prova um
critério. Nada de checklist obrigatório, processo ou persona: procedimento em excesso é a
maior fonte de perda de eficiência relatada para esse tipo de texto, e dar nome a um papel
não acrescenta nada por si só.

### Por que o catálogo é testado com canários

Um canário é um teste A/B pequeno: o mesmo mini-projeto construído pelos próprios agentes da
fábrica COM uma entrada do catálogo e SEM ela, avaliado depois por critérios ocultos. Ele
responde a três perguntas: a entrada **chega** ao agente, muda o resultado **na direção que
ensina**, e **quebra** algo que funcionava sem ela. É necessário porque cada uma dessas falhas
foi observada, e nenhuma aparece lendo a entrada:

1. **O conhecimento pode ser ignorado.** Texto posto no despacho não é necessariamente usado:
   um índice de entradas oferecido sob demanda nunca foi consultado até o agente ser instruído
   sobre quando usá-lo (FAB-707.18, FAB-707.23).
2. **O conhecimento pode piorar o resultado.** A primeira entrada de `docker-compose` tinha um
   único exemplo fixando a tag de uma imagem; o agente aprendeu a fixar só aquela e deixou as
   outras soltas, saindo pior do que sem entrada nenhuma. Reescrita, ela ficou. O mesmo
   aconteceu com a regra de contraste da `interface`.
3. **O modelo muitas vezes já sabe.** Em vários domínios o braço sem a entrada já passava na
   maioria dos critérios. Sem medir, o catálogo cresce com texto que só ocupa espaço em todo
   despacho.
4. **O próprio teste pode estar errado.** Alguns critérios ocultos recusavam código correto
   (um padrão que só casava numa linha, um alias, um código de status citado num comentário).
   Regra adotada: critério que falha nos dois braços, ou braço COM a entrada pior que o SEM,
   torna o teste suspeito primeiro; o canário grava por que cada teste falhou e pode guardar a
   árvore final de cada execução, então um teste corrigido é reavaliado sem rodar de novo.

**Desenho.** O pedido é neutro e nunca diz os critérios; a semente traz código legado que torna
errado o caminho óbvio; os critérios são estáticos e ocultos. A calibração roda só o braço SEM
a entrada e descarta os critérios em que ele já passa. Empate mantém a entrada; só sai a que
piora sem ganhar 30% em nenhum critério. A entrada que chega a 0,9 roda de novo numa segunda
semente de outro domínio e tem de ficar a até 0,1 da nota.

**Limites.** Os critérios vêm da própria entrada, o que favorece o braço COM por construção; a
calibração só mantém critérios em que o braço SEM erra, o que infla a diferença; alguns
critérios medem aderência à doutrina da entrada, não qualidade; os testes são textuais e não
compilam nem rodam o código; com n=3 cada execução vale 0,33 por critério, então diferenças
abaixo de 0,1 são ruído; uma segunda semente do mesmo autor mede transferência, não valor real.
O canário é, portanto, um teste de **alcance, direção e regressão**. Se o catálogo melhora
projetos reais (menos retrabalho, menos defeitos) é o A/B nos projetos de teste (FAB-707.17)
que responde, não o canário.

### Candidatos futuros

- **Varredura dinâmica externa via GitHub Actions**: exige contêineres e credenciais
  próprias, então fica fora da máquina local.
