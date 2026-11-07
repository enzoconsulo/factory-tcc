# FAB-606 · MARCO E6 — o agente cita a decisão anterior

> ⛔ Bloqueada · Etapa **E6 — Memória do projeto** · Pacote Marco · Marco · R7

## A ideia

Ver um agente real citar a decisão anterior com a fonte certa. As peças existem e estão testadas e a memória já chega à mensagem do agente; falta observar um agente real citando a decisão.

## Visão geral

```mermaid
flowchart LR
  H["histórico"] --> I["ingestão"] --> S["busca"] --> K["bloco com fonte"]
  K -. "falta a ligação" .-> A["mensagem do agente real"]
```

## O que foi feito

Marco da etapa 6, AINDA NÃO ATINGIDO (bloqueado): as peças da memória existem e estão testadas e a memória chega à mensagem do agente real, mas nenhum agente real foi observado citando uma decisão anterior.

## Por que existe

Provaria R7 com o modelo real. Segue aberto porque a observação com o modelo real ainda não foi feita.

## Como foi feito

- Na E6, nenhum código do despacho chama a memória, e a ingestão não é disparada sozinha
- Na E7, `Factory.Dispatch.build/4` passou a anexar o bloco ao texto do prefixo (`prefix.text`)
- `Factory.Queue.Worker` agora envia `Dispatch.build(...).text`, o texto completo com a memória (desde a FAB-707.3), e um teste prova que a fonte recuperada chega à mensagem do provedor
- Falta: nada na fila dispara a ingestão sozinho, e um agente real precisa rodar uma tarefa cuja resposta está numa decisão anterior e citá-la com a fonte
- Nenhum arquivo foi entregue para este marco

## Critérios de aceite

- [ ] Agente real cita a decisão com a fonte
- [ ] Pendente: a observação real (um agente real citando a decisão anterior) e a ingestão disparada pela fila

## Onde está no código

`Factory.Memory.Context` · `Factory.Queue.Worker` · `Factory.Dispatch (E7)`
