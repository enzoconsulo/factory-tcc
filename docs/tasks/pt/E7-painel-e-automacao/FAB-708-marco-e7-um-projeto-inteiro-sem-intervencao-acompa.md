# FAB-708 · MARCO E7 — um projeto inteiro, sem intervenção, acompanhado na tela

> ✅ Concluída · Etapa **E7 — Painel e automação** · Pacote Marco · Marco · R8

## A ideia

A prova final da tese: um projeto de teste inteiro, do pedido à entrega, conduzido pelo piloto com teto de gasto e uma única entrada humana (o pedido).

## Visão geral

```mermaid
flowchart LR
  P["pedido"] --> PL["plano e tarefas"]
  PL --> A["piloto<br/>dois freios"]
  A --> R["rodadas<br/>agente real + portões"]
  R --> E["entrega"]
  R -. "acompanhado ao vivo" .-> T["quadro e console"]
```

## O que foi feito

Marco da etapa 7, ATINGIDO pelo caminho real (`FACTORY_PROVIDER=claude_cli`, sonnet em todos os papéis). A única entrada humana foi o pedido: "A small Python command-line unit converter (length, mass, temperature) with tests: `convert 10 km mi` prints the result; unknown units give a clear error." O `mix factory.plan` criou o projeto e 8 tarefas (T-001 a T-008); o piloto (teto US$ 5, até 25 rodadas) executou 8 rodadas sem intervenção e parou sozinho com `no_ready_task`. As 8 tarefas foram aprovadas na 1ª tentativa (nenhuma bloqueada ou replanejada), cada uma pelo construtor, pelo verificador (com a suíte gerada como critério `[implicit]`) e pelo revisor.

- Commits no projeto gerado, um por tarefa: `T-001: Project foundation and ci.json`, `T-002: Error types`, `T-006: Result formatting`, `T-003: Unit registry for length and mass`, `T-004: Linear conversion (length and mass)`, `T-005: Temperature conversion`, `T-007: CLI: convert VALUE FROM TO`, `T-008: README and full-suite check`, sobre o inicial `chore: project unit-converter-5 created`
- `git status` limpo no fim
- `uv run pytest`: 85 passed
- `uv run convert 10 km mi` imprime `6.213712`; `uv run convert 3 foo mi` imprime `error: unknown unit 'foo'; supported units: C, F, K, cm, ft, g, in, kg, km, lb, m, mg, mi, mm, oz, t, yd` e sai com código 1
- Custo medido pelo próprio sistema (com o planejamento): US$ 1,12; relógio 485 s

## Por que prova R8

O sistema conduziu um projeto real do pedido à entrega por conta própria, sob teto de gasto e regras que estão no código, deixando cada tarefa commitada e a árvore de trabalho limpa.

## Como foi feito

- `mix factory.plan` gera as tarefas → piloto automático (`Factory.Autopilot.Server`) encadeia rodadas
- Acompanhamento em `FactoryWeb.BoardLive` e `FactoryWeb.ConsoleLive`, com teto em `Factory.Autopilot.Decision`
- Os eventos de mudança de estado e de volta estão ligados, para a tela acompanhar ao vivo
- Os componentes do piloto e de Parar/Retomar estão montados na página do projeto

## Critérios de aceite

- [x] Projeto de teste concluído sem intervenção
- [x] Cada tarefa commitada, árvore limpa, suíte gerada verde

## Onde está no código

`Factory.Autopilot.Server` · `Factory.Autopilot.Decision` · `FactoryWeb.BoardLive` · `FactoryWeb.ConsoleLive` · `Mix.Tasks.Factory.Plan`
