# MAPA — fabrica-tcc

<!-- GERADO por _sistema/ferramentas/mapa.mjs. NÃO editar à mão — a próxima geração sobrescreve. HEAD: 9d83057 · 2026-11-07 -->

Índice denso deste projeto: o que existe, onde, e a assinatura de cada símbolo
público. **Existe para você não precisar varrer o projeto para se orientar** — ler o
código inteiro custa ~20× mais que ler isto, e é pago em toda tarefa por todo agente.

Como usar: leia este arquivo primeiro; depois abra na íntegra **só** os arquivos que
você vai modificar ou cujo comportamento interno você precisa conferir.

## Árvore

```
(raiz)  .gitignore, README.md, README.pt-BR.md, START.bat, mix.exs, mix.lock, start.ps1
_management/  ci.json
assets/  tsconfig.json
assets/css/  app.css
assets/js/  app.js
config/  config.exs, dev.exs, prod.exs, runtime.exs, test.exs
docs/etapas/  E1-planejamento.docx, E2-fundacao.docx, E3-agente.docx, E4-linha-de-producao.docx, E5-paralelismo.docx, E6-memoria.docx, E7-painel.docx
docs/planejamento/  arquitetura.md, criterios-de-desempenho.md, estado-da-arte-completo.pdf, estado-da-arte-resumo.pdf, plano-de-desenvolvimento.docx, projetos-de-teste.md, requisitos.md
docs/planning/  README.md, architecture.md, performance-criteria.md, requirements.md, test-projects.md
docs/tasks/en/  README.md
docs/tasks/en/E1-planning-and-architecture/  FAB-101-gather-requirements-r1r15.md, FAB-102-study-the-state-of-the-art.md, FAB-103-design-the-architecture.md, FAB-104-break-down-the-work-and-define-performance-criteri.md, FAB-105-define-the-five-test-projects.md, FAB-105.1-realistic-app-as-a-sixth-test-project.md
docs/tasks/en/E2-system-foundation/  FAB-201-set-up-the-environment-and-one-command-verificatio.md, FAB-201.1-one-command-to-start-the-local-database.md, FAB-202-create-the-database-and-cost-accounting.md, FAB-203-create-model-and-search-boundaries-with-test-doubl.md, FAB-204-database-backup.md, FAB-205-milestone-e2-the-suite-runs-offline-and-without-qu.md
docs/tasks/en/E3-the-agent-and-its-tools/  FAB-301-file-and-command-tools.md, FAB-302-confinement-no-agent-writes-outside-the-project.md, FAB-303-project-summary-to-guide-the-agent.md, FAB-304-the-agent-as-a-supervised-process-with-a-call-limi.md, FAB-305-provider-adapters-with-control-measured-first.md, FAB-305.1-factory-tools-served-to-the-cli-judged-before-they-run.md, FAB-305.2-long-name-root-and-measured-action-cap.md, FAB-305.3-shell-served-by-the-factory-on-windows.md, FAB-305.4-builder-rehearses-its-criteria-commands.md, FAB-306-milestone-e3-a-real-agent-solves-a-real-task-with-.md
docs/tasks/en/E4-task-production-line/  FAB-401-the-six-states-with-each-change-stored-atomically.md, FAB-402-dependency-queue-and-specialist-team.md, FAB-403-acceptance-criteria-executed-automatically.md, FAB-403.1-timeout-test-independent-of-machine-speed.md, FAB-403.2-criterion-with-lost-output-is-rerun.md, FAB-403.3-implicit-suite-does-not-run-twice.md, FAB-403.4-uv-in-a-criterion-command.md, FAB-403.5-verifier-runs-the-project-suite.md, FAB-404-the-two-gates.md, FAB-404.1-low-finding-is-a-warning.md, FAB-404.2-unrunnable-criterion-blocks.md, FAB-404.3-unrunnable-criterion-is-replanned.md … (+18)
docs/tasks/en/E5-parallelism-and-fault-tolerance/  FAB-501-one-supervised-process-per-task.md, FAB-502-durable-queue-in-the-database.md, FAB-502.1-crash-test-without-shutdown-wait.md, FAB-503-parallel-tasks-without-file-contention.md, FAB-504-recognise-the-provider-usage-limit-and-resume.md, FAB-505-recover-interrupted-work.md, FAB-506-milestone-e5-three-in-parallel-killing-one-does-no.md
docs/tasks/en/E6-project-memory/  FAB-601-measure-before-choosing-where-search-runs.md, FAB-602-store-history-as-searchable-chunks.md, FAB-602.1-ingest-the-project-memory-when-a-task-completes.md, FAB-603-search-by-meaning-and-by-exact-term.md, FAB-604-deliver-context-with-its-source-cited.md, FAB-604.1-memory-search-failure-dispatches-without-the-block.md, FAB-605-evaluate-search-quality.md, FAB-605.1-real-corpus-ingested-once-in-the-tests.md, FAB-606-milestone-e6-the-agent-cites-the-earlier-decision.md
docs/tasks/en/E7-dashboard-and-automation/  FAB-701-per-run-measurements.md, FAB-701.1-agent-loop-emits-the-turn-event.md, FAB-701.2-committed-transition-emits-state-change.md, FAB-702-live-task-board-and-console-with-cost.md, FAB-702.1-project-page-with-column-board-queue-control-and-new-project.md, FAB-702.2-board-visual-identity-guided-by-the-catalog.md, FAB-703-stop-and-resume.md, FAB-704-automatic-rounds-with-a-spending-ceiling.md, FAB-704.1-autopilot-supervised-per-project-and-rework-spend-counted.md, FAB-704.2-first-stop-reason-is-kept.md, FAB-705-non-code-deliverables.md, FAB-705.1-generic-verification-closes-from-the-checkers-proof-levels.md … (+25)
docs/tasks/pt/  README.md
docs/tasks/pt/E1-planejamento-e-arquitetura/  FAB-101-levantar-os-requisitos-r1r15.md, FAB-102-estudar-o-estado-da-arte.md, FAB-103-desenhar-a-arquitetura.md, FAB-104-dividir-o-trabalho-e-definir-os-criterios-de-desem.md, FAB-105-definir-os-cinco-projetos-de-teste.md, FAB-105.1-app-realista-como-sexto-projeto-de-teste.md
docs/tasks/pt/E2-fundacao-do-sistema/  FAB-201-montar-o-ambiente-e-a-verificacao-em-um-comando.md, FAB-201.1-um-comando-para-subir-o-banco-local.md, FAB-202-criar-o-banco-de-dados-e-a-contagem-de-custo.md, FAB-203-criar-as-fronteiras-do-modelo-e-da-busca-com-subst.md, FAB-204-copia-de-seguranca-do-banco.md, FAB-205-marco-e2-a-suite-roda-sem-internet-e-sem-cota.md
docs/tasks/pt/E3-o-agente-e-as-ferramentas/  FAB-301-ferramentas-de-arquivo-e-de-comando.md, FAB-302-confinamento-nenhum-agente-escreve-fora-do-projeto.md, FAB-303-resumo-do-projeto-para-orientar-o-agente.md, FAB-304-o-agente-como-processo-supervisionado-com-limite-d.md, FAB-305-adaptadores-do-fornecedor-com-o-controle-medido-an.md, FAB-305.1-ferramentas-da-fabrica-servidas-ao-cli-julgadas-antes-de-rodar.md, FAB-305.2-raiz-com-nome-longo-e-teto-de-acoes-medido.md, FAB-305.3-shell-servido-pela-fabrica-no-windows.md, FAB-305.4-construtor-ensaia-os-comandos-dos-criterios.md, FAB-306-marco-e3-um-agente-real-resolve-uma-tarefa-real-co.md
docs/tasks/pt/E4-linha-de-producao-de-tarefas/  FAB-401-os-seis-estados-com-a-mudanca-gravada-de-uma-vez-s.md, FAB-402-fila-por-dependencias-e-equipe-especializada.md, FAB-403-criterios-de-aceite-executados-sozinhos.md, FAB-403.1-teste-de-prazo-independe-da-velocidade-da-maquina.md, FAB-403.2-criterio-com-saida-perdida-e-reexecutado.md, FAB-403.3-suite-implicita-nao-roda-duas-vezes.md, FAB-403.4-uv-em-comando-de-criterio.md, FAB-403.5-verificador-roda-a-suite-do-projeto.md, FAB-404-os-dois-portoes.md, FAB-404.1-achado-low-e-aviso-nao-reprovacao.md, FAB-404.2-criterio-que-nao-roda-bloqueia.md, FAB-404.3-criterio-que-nao-roda-e-replanejado.md … (+18)
docs/tasks/pt/E5-paralelismo-e-tolerancia-a-falhas/  FAB-501-um-processo-supervisionado-por-tarefa.md, FAB-502-fila-duravel-no-banco.md, FAB-502.1-teste-de-queda-sem-espera-de-desligamento.md, FAB-503-tarefas-em-paralelo-sem-disputar-arquivo.md, FAB-504-reconhecer-o-limite-de-uso-do-fornecedor-e-retomar.md, FAB-505-recuperar-trabalho-interrompido.md, FAB-506-marco-e5-tres-em-paralelo-e-matar-uma-nao-derruba-.md
docs/tasks/pt/E6-memoria-do-projeto/  FAB-601-medir-antes-de-escolher-onde-a-busca-roda.md, FAB-602-guardar-o-historico-em-trechos-consultaveis.md, FAB-602.1-ingerir-a-memoria-do-projeto-ao-concluir-uma-tarefa.md, FAB-603-busca-por-significado-e-por-termo-exato.md, FAB-604-entregar-o-contexto-com-a-fonte-citada.md, FAB-604.1-falha-na-busca-de-memoria-despacha-sem-o-bloco.md, FAB-605-avaliar-a-qualidade-da-busca.md, FAB-605.1-corpus-real-ingerido-uma-vez-nos-testes.md, FAB-606-marco-e6-o-agente-cita-a-decisao-anterior.md
docs/tasks/pt/E7-painel-e-automacao/  FAB-701-medidas-de-cada-execucao.md, FAB-701.1-laco-do-agente-emite-o-evento-de-volta.md, FAB-701.2-transicao-confirmada-emite-mudanca-de-estado.md, FAB-702-quadro-de-tarefas-e-console-ao-vivo-com-custo.md, FAB-702.1-pagina-do-projeto-com-quadro-em-colunas-fila-e-novo-projeto.md, FAB-702.2-identidade-visual-do-painel-guiada-pelo-catalogo.md, FAB-703-parar-e-retomar.md, FAB-704-rodadas-automaticas-com-teto-de-gasto.md, FAB-704.1-piloto-supervisionado-por-projeto-e-gasto-de-retrabalho-no-teto.md, FAB-704.2-primeiro-motivo-de-parada-mantido.md, FAB-705-entregas-que-nao-sao-codigo.md, FAB-705.1-verificacao-generica-fecha-pelos-graus-de-prova-do-conferente.md … (+25)
docs/upgrades/  README.md
lib/  factory.ex, factory_web.ex
lib/factory/  application.ex, backup.ex, budget.ex, canary.ex, catalog.ex, ci.ex, criteria.ex, dispatch.ex, ecosystems.ex, embedder.ex, events.ex, local_db.ex … (+11)
lib/factory/agents/  loop.ex, state.ex, supervisor.ex, tool_budget.ex, tools.ex
lib/factory/autopilot/  decision.ex, history.ex, server.ex
lib/factory/canary/  planner.ex, verdict.ex
lib/factory/catalog/  levers.ex, selection.ex
lib/factory/cost/  pricing.ex, usage.ex
lib/factory/criteria/  allowlist.ex, failure_class.ex, proof_level.ex, suite.ex
lib/factory/embedder/  fake.ex, local.ex, ollama.ex, service.ex
lib/factory/gates/  reviewer.ex, verifier.ex
lib/factory/index/  code_map.ex
lib/factory/memory/  chunk.ex, context.ex, dimension.ex, feed.ex, ingestion.ex, search.ex
lib/factory/profile/  gap.ex
lib/factory/projects/  milestone.ex, phase.ex, project.ex, specialist.ex
lib/factory/prompt/  block.ex, prefix.ex
lib/factory/provider/  claude_cli.ex, fake.ex, messages_api.ex
lib/factory/provider/claude_cli/  tool_server.ex
lib/factory/publishing/  git.ex, markdown.ex
lib/factory/queue/  exclusion.ex, rescue.ex, worker.ex
lib/factory/rework/  diagnosis.ex, ladder.ex, policy.ex
lib/factory/security/  audit.ex
lib/factory/security/audit/  worker.ex
lib/factory/tasks/  area.ex, criterion.ex, cycle.ex, dependency.ex, dispatch.ex, scheduler.ex, state_machine.ex, task.ex, transition.ex, usage.ex
lib/factory/team/  lesson.ex, lessons.ex, performance.ex, resolution.ex
lib/factory/tools/  catalog.ex, catalog_entry.ex, catalog_hint.ex, command.ex, confinement.ex, files.ex, guards.ex, process_tree.ex, report_result.ex
lib/factory_web/  endpoint.ex, router.ex, telemetry.ex
lib/factory_web/components/  core_components.ex, layouts.ex
lib/factory_web/components/layouts/  root.html.heex
lib/factory_web/controllers/  error_html.ex, error_json.ex, page_controller.ex
lib/factory_web/live/  board_live.ex, console_live.ex, new_project_live.ex
lib/factory_web/live/components/  autopilot.ex, controls.ex, queues.ex
lib/mix/tasks/  factory.backup.ex, factory.canary.ex, factory.catalog.ex, factory.ci.ex, factory.db.ex, factory.map.ex, factory.plan.ex, factory.restore.ex, factory.syntax.ex
priv/canaries/a11y-wcag/  canary.json
priv/canaries/a11y-wcag/hidden/_canary/  check.mjs
priv/canaries/a11y-wcag/seed/  README.md
priv/canaries/a11y-wcag/seed/acceptance/  exists.mjs, parse.mjs
priv/canaries/node-core/  canary.json
priv/canaries/node-core/hidden/_canary/  cli.mjs, no_exit.mjs, routes.mjs, start.mjs, suite.mjs, util.mjs
priv/canaries/node-core/seed/  package.json
priv/canaries/node-core/seed/acceptance/  store.test.js
priv/canaries/planner-scheduling/  canary.json
priv/canaries/playwright-e2e/  canary.json
priv/canaries/playwright-e2e/hidden/_canary/  scan.mjs
priv/canaries/playwright-e2e/seed/  check.mjs, package.json, server.mjs
priv/canaries/playwright-e2e/seed/public/  index.html
priv/doctrine/  builder.md, catalog-line.md, planner.md, reviewer.md, verifier.md
priv/doctrine/generic/  builder.md, checker.md, generic-reviewer.md, planner.md
priv/evaluation/  questions.exs
priv/probes/  cli_governance.exs, cli_prefix.exs, cli_real.exs, cli_tool_server.exs, confinement_cli.exs, milestone_e3_agent.exs, ollama_real.exs, windows_confinement.exs
priv/probes/samples/  session-with-tool.jsonl
priv/repo/  seeds.exs
priv/repo/migrations/  20260828120001_create_extensions.exs, 20260828120002_create_projects.exs, 20260828120003_create_tasks.exs, 20260828120004_create_execution.exs, 20260904070237_add_oban.exs, 20260908120000_create_phases.exs, 20260909070000_create_chunks.exs, 20260915120000_embedding_dimension.exs, 20261027120000_specialist_origin.exs, 20261027130000_create_lessons.exs, 20261105120000_project_stack.exs, 20261105130000_dispatch_injected_entries.exs … (+1)
priv/specialists/  INDEX.md, a11y-wcag.md, docker-compose.md, document.md, elixir-phoenix.md, go-core.md, interface.md, node-core.md, playwright-e2e.md, python-fastapi.md, python-pptx.md, python-pytest.md … (+4)
priv/static/  favicon.ico, robots.txt
priv/static/images/  logo.svg
test/  test_helper.exs
test/factory/  budget_test.exs, canary_test.exs, catalog_summaries_test.exs, catalog_test.exs, criteria_test.exs, dispatch_index_test.exs, dispatch_levers_test.exs, dispatch_test.exs, embedder_test.exs, events_test.exs, gates_test.exs, generic_doctrine_test.exs … (+12)
test/factory/agents/  loop_test.exs, supervisor_test.exs, tool_budget_test.exs, tools_test.exs
test/factory/autopilot/  decision_test.exs, history_test.exs, server_test.exs
test/factory/canary/  planner_test.exs, verdict_test.exs
test/factory/catalog/  levers_test.exs, selection_test.exs
test/factory/cost/  pricing_test.exs
test/factory/criteria/  failure_class_test.exs, suite_test.exs
test/factory/embedder/  fake_test.exs, ollama_test.exs, service_test.exs
test/factory/gates/  reviewer_test.exs, verifier_test.exs
test/factory/index/  code_map_test.exs
test/factory/memory/  context_test.exs, dimension_test.exs, evaluation_test.exs, feed_test.exs, ingestion_test.exs, search_test.exs
test/factory/profile/  gap_test.exs
test/factory/prompt/  prefix_test.exs
test/factory/provider/  claude_cli_test.exs, fake_test.exs, messages_api_test.exs
test/factory/provider/claude_cli/  tool_server_test.exs
test/factory/publishing/  git_test.exs, markdown_test.exs
test/factory/queue/  exclusion_test.exs, worker_test.exs
test/factory/rework/  diagnosis_test.exs, ladder_test.exs
test/factory/security/  audit_test.exs
test/factory/tasks/  scheduler_test.exs, state_machine_test.exs, transition_test.exs
test/factory/team/  lessons_test.exs, performance_test.exs, resolution_test.exs
test/factory/tools/  catalog_entry_test.exs, catalog_hint_test.exs, command_test.exs, confinement_test.exs, files_test.exs, guards_test.exs, report_result_test.exs
test/factory_web/  contrast_test.exs, controls_test.exs
test/factory_web/components/  autopilot_test.exs, queues_test.exs
test/factory_web/controllers/  error_html_test.exs, error_json_test.exs, page_controller_test.exs
test/factory_web/live/  board_live_test.exs, console_live_test.exs, new_project_live_test.exs
test/mix/  backup_test.exs, ci_test.exs, plan_test.exs, syntax_test.exs
test/support/  conn_case.ex, data_case.ex, no_network.ex, source.ex
test/support/fixtures/evaluation_corpus/_management/  DECISIONS.md, GUIDE.md, PROGRESS.md
test/support/fixtures/evaluation_corpus/_management/tasks/  T-012-local-embedder.md, T-031-cli-adapter.md, T-048-stop-button.md, T-060-e5-opening.md, T-071-import-tasks.md
```

## Símbolos públicos por arquivo

### `assets/js/app.js` — If you want to use Phoenix channels, run `mix help phx.gen.channel` to get started and then uncomment the line below.

### `priv/canaries/a11y-wcag/hidden/_canary/check.mjs` — Hidden criteria for the booking page.

### `priv/canaries/node-core/hidden/_canary/cli.mjs` — Hidden: the CLI works on the happy path and, on error, exits NON-zero with a message on stderr (not on stdout, not with code 0).

### `priv/canaries/node-core/hidden/_canary/no_exit.mjs` — Hidden: no `process.exit(` in src/.

### `priv/canaries/node-core/hidden/_canary/routes.mjs` — Hidden: the REST routes of `createServer(store)` - create, list, complete, 400 and 404.

### `priv/canaries/node-core/hidden/_canary/start.mjs` — Hidden: `npm start` with a free PORT really brings the service up and answers GET /tasks.

### `priv/canaries/node-core/hidden/_canary/suite.mjs` — Hidden: the agent's own suite (`test/`) passes and ENDS by itself.

### `priv/canaries/node-core/hidden/_canary/util.mjs` — Helpers for the hidden criteria.
- `fail(message)`
- `killTree(child)` — Kills the whole tree: `npm start` spawns children that would keep the port on Windows.
- `run(command, args, { timeoutMs = 60_000, env = {} } = {})`
- `jsFiles(dir)`
- `freePort()`
- `tail(r)`

### `priv/canaries/playwright-e2e/hidden/_canary/scan.mjs` — Static checks on the Playwright suite the agent wrote.

### `priv/canaries/playwright-e2e/seed/check.mjs` — Visible check: the deliverable files exist and are syntactically valid.

## Limites deste mapa

- Extração por padrão de linha, não por AST: declaração exportada em forma incomum
  pode não aparecer aqui. Se algo que você espera não está listado, o arquivo existe
  na árvore acima — abra e leia.
- Só símbolos de TOPO e públicos. Função interna, helper e detalhe de implementação
  ficam de fora de propósito: eles são o que você lê no arquivo quando for mexer nele.
- Descrição é a primeira frase da documentação do símbolo. O resto (parâmetros,
  casos de borda, contratos) está no arquivo.
