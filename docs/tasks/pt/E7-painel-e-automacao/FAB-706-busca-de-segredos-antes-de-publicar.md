# FAB-706 · Busca de segredos antes de publicar

> ✅ Concluída · Etapa **E7 — Painel e automação** · Pacote 7.5 · História

## A ideia

Um segredo vazado fica no histórico do git para sempre; por isso a varredura recusa, não só avisa, e cada exceção precisa de arquivo, trecho e motivo escritos.

## Visão geral

```mermaid
flowchart LR
  A["arquivos a publicar<br/>caminho + conteúdo"] --> P["7 padrões de conteúdo<br/>+ .env commitado"]
  P --> X["exceções exatas<br/>com motivo"]
  X --> R{"sobrou achado?"}
  R -- "não" --> OK["ok"]
  R -- "sim" --> NO["recusa<br/>lista os achados"]
```

## O que foi feito

Varre o conteúdo que vai ser commitado ou publicado em busca de chaves de API e credenciais, e recusa quando encontra uma. Falsos positivos conhecidos são liberados um a um, com motivo registrado. A regra está pronta e testada; o commit automático a chama (FAB-706.1).

## Por que existe

O sistema commita sozinho; um segredo vazado fica no histórico do git e é praticamente irreversível — por isso aqui a regra recusa, não só avisa.

## Como foi feito

- `Factory.Security.scan/1` recebe a lista `{caminho, conteúdo}` e devolve `:ok` ou `{:refused, achados}` — sem terceira forma
- `patterns/0` lista os padrões: chaves de Anthropic, OpenAI, AWS, Google e GitHub, chave privada, senha em URL de conexão e arquivo `.env` commitado
- `allowed/0` perdoa só o achado exato (arquivo, padrão, trecho, motivo), nunca um padrão inteiro
- O módulo não lê disco nem decide o que será commitado; quem chama passa o conteúdo — `Factory.Publishing.Git.commit/3` passa a ele os arquivos alterados (FAB-706.1)

**Exemplo:** um arquivo com algo no formato `sk-ant-...` volta como `{:refused, [...]}`, enquanto `.env.example` passa por ser modelo.

## Critérios de aceite

- [x] Segredo conhecido no conteúdo a publicar é recusado
- [x] Falso positivo comum não bloqueia

## Como verificar

```bash
mix test test/factory/security_test.exs
```

## Onde está no código

`Factory.Security`

## Commits

- feat(security): scan for secrets and refuse to publish what leaks them (FAB-706)
