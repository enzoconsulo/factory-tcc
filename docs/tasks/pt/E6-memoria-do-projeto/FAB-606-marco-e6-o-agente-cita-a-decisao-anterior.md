# FAB-606 · MARCO E6 — o agente cita a decisão anterior

> ✅ Concluída · Etapa **E6 — Memória do projeto** · Pacote Marco · Marco · R7

## A ideia

Ver um agente real citar a decisão anterior com a fonte certa: a memória do projeto é alimentada pela fila, recuperada no despacho seguinte, e o agente a segue em vez de decidir de novo.

## Visão geral

```mermaid
flowchart LR
  H["tarefa T-001 conclui"] --> I["ingestão (FAB-602.1)"] --> S["busca"] --> K["bloco com fonte"] --> A["mensagem do agente real"]
```

## O que foi feito

Marco da etapa 6, ATINGIDO no caminho real. Um projeto pequeno tinha uma decisão gravada na tarefa T-001 ("datas são guardadas como strings ISO-8601"). A T-001 concluiu pela fila, que ingeriu os arquivos de histórico do projeto com o embedder local (Ollama, `embeddinggemma`). Uma tarefa posterior, T-002 ("Add a due date to todo items"), não mencionava o formato; foi despachada a um agente real (`FACTORY_PROVIDER=claude_cli`, sonnet). O agente escreveu no `NOTES.md`: "It is stored as an ISO-8601 date string (`YYYY-MM-DD`), never as a timestamp or a locale format", com o exemplo `"due_date": "2026-11-06"`, e acrescentou: "Earlier decision followed: dates are stored as ISO-8601 strings. Decided in T-001 (`_management/tasks/T-001-storage-format.md`, section "Decision")".

## Por que prova a R7

O agente seguiu a decisão anterior e citou a fonte em vez de decidir de novo, usando só o que a fila ingeriu e recuperou.

## Como foi feito

- FAB-602.1: `Factory.Memory.Feed`, chamado por `Factory.Queue.Worker` quando uma tarefa conclui, ingere `_management/tasks/*.md`, `GUIDE.md`, `DECISIONS.md` e `PROGRESS.md` (incremental por hash de trecho)
- `Factory.Dispatch.build/4` anexa o bloco recuperado (com a fonte de cada trecho) depois do prefixo em cache, e `Factory.Queue.Worker` envia esse texto completo
- Observação: a T-001 foi revisada e concluída por `Worker.execute/2` (revisor roteirizado), a T-002 foi construída pelo agente real pela mesma função

## Critérios de aceite

- [x] Agente real cita a decisão com a fonte
- [x] Ingestão disparada pela fila

## Onde está no código

`Factory.Memory.Feed` · `Factory.Memory.Context` · `Factory.Queue.Worker` · `Factory.Dispatch (E7)`
