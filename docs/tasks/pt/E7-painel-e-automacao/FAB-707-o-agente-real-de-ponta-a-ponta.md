# FAB-707 · O agente real de ponta a ponta

> ✅ Concluída · Etapa **E7 — Painel e automação** · Pacote Integração · História

## A ideia

Juntar as peças no caminho real: a fila pega a tarefa, monta a mensagem com a doutrina do papel, entrega ferramentas presas às áreas, sobe o agente e aplica o portão do papel ao resultado.

## Visão geral

```mermaid
flowchart LR
  J["job na fila"] --> M["monta a mensagem<br/>ferramentas · doutrina<br/>índice · tarefa"]
  M --> T["ferramentas presas<br/>às áreas"]
  T --> L["agente real<br/>sob supervisor"]
  L --> G{"portão do papel"}
  G --> S["novo estado<br/>+ custo gravado"]
```

## O que foi feito

Liga todas as peças no caminho real: o despacho do agente passa a ser montado a partir da tarefa e da doutrina escrita de cada papel (construtor, verificador, revisor), e a fila sobe o agente real com suas ferramentas, grava o resultado e aplica os portões. Inclui `mix factory.syntax`, que verifica a sintaxe de um arquivo Elixir sem executá-lo.

## Por que existe

Fecha o laço de ponta a ponta: sem esta integração, cada mecanismo funcionava isolado nos testes mas nenhum agente real passava por todos eles.

## Como foi feito

- `Factory.Dispatch.build/4` monta as quatro faixas do prefixo (ferramentas, doutrina, índice, tarefa) a partir da tarefa real
- Doutrinas por papel em `priv/doctrine/builder.md`, `verifier.md` e `reviewer.md`
- `Factory.Agents.Tools.build/4` liga cada nome do catálogo à função real, presa à raiz e às áreas da tarefa
- `Factory.Queue.Worker.perform/1` sobe `Agents.Loop` sob o supervisor e julga por papel; cota batida devolve o mesmo job à fila sem gastar tentativa
- A fila envia `prefix.text` (faixas mais o bloco de memória recuperado) como primeira mensagem; o `Factory.Queue.WorkerTest` afirma que a fonte e o corpo do bloco chegam ao provedor
- Risco antigo, agora fechado (FAB-707.20): a ferramenta `run` recusa escrita do `git`; o commit passa só pelo caminho restrito às áreas

**Exemplo:** `mix factory.syntax priv/probes/confinement_cli.exs` confirma que um probe que gastaria cota ao menos compila, sem rodá-lo.

## Critérios de aceite

- [x] Construtor, verificador e revisor têm doutrina própria
- [x] A fila despacha o agente real e grava o resultado
- [x] Verificação de sintaxe sem executar o arquivo

## Como verificar

```bash
mix test test/factory/dispatch_test.exs
mix test test/factory/agents/tools_test.exs
mix test test/mix/syntax_test.exs
mix test test/factory/queue/worker_test.exs
```

## Onde está no código

`Factory.Dispatch` · `Factory.Agents.Tools` · `Factory.Queue.Worker` · `Mix.Tasks.Factory.Syntax`

## Commits

- feat(agents): bind each role's catalog to the real tools, confined to the task areas (FAB-707)
- feat(dispatch): assemble the agent's initial message from the four prompt bands and memory (FAB-707)
- feat(queue): run the real agent with its role doctrine, dispatch prefix and tools (FAB-707)
- feat(mix): add mix factory.syntax and list the E7 checks in the README (FAB-707)
