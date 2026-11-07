# Quadro de tarefas

[English](../en/README.md) · **Português (BR)**

Cada tarefa corresponde a um pacote do plano de desenvolvimento. Abaixo, o resumo de todas; clique na chave para ver os detalhes.

## Visão geral

| Etapa | Proposta da etapa | Progresso |
|---|---|---|
| **E1** Planejamento e arquitetura | Requisitos, arquitetura, tarefas, critérios e projetos de teste aprovados. | 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 4/5 |
| **E2** Fundação do sistema | Os testes rodam sem internet e sem consumir o serviço do modelo. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 5/5 |
| **E3** O agente e as ferramentas | Um agente resolve uma tarefa real com o custo gravado, e trocar de fornecedor não mexe no núcleo. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6 |
| **E4** Linha de produção de tarefas | Uma tarefa percorre os seis estados, é reprovada de propósito, é refeita e conclui. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 8/8 |
| **E5** Paralelismo e tolerância a falhas | Três tarefas em paralelo; encerrar uma no meio não afeta as outras, e ela volta à fila. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6 |
| **E6** Memória do projeto | O agente cita a decisão anterior, com a fonte certa, em vez de decidir de novo. | 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 5/6 |
| **E7** Painel e automação | Um projeto inteiro acompanhado na tela, do pedido à entrega, com o custo em tempo real. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩⬜ 7/8 |

## E1 — Planejamento e arquitetura

**Proposta da etapa:** Requisitos, arquitetura, tarefas, critérios e projetos de teste aprovados.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 4/5

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-101](E1-planejamento-e-arquitetura/FAB-101-levantar-os-requisitos-r1r15.md) | **Levantar os requisitos R1–R15** | Definir o que o sistema precisa fazer (R1–R8) e sob quais restrições (R9–R15), cada um com etapa e forma de verificar. | ✅ Concluída |
| [FAB-102](E1-planejamento-e-arquitetura/FAB-102-estudar-o-estado-da-arte.md) | **Estudar o estado da arte** | Comparar os sistemas multi-agente existentes e mostrar onde a governança por estrutura é original. | ✅ Concluída |
| [FAB-103](E1-planejamento-e-arquitetura/FAB-103-desenhar-a-arquitetura.md) | **Desenhar a arquitetura** | Quatro camadas, os seis estados da tarefa, os dois portões e a escada de resposta à falha; escolher a pilha (Elixir/OTP). | ✅ Concluída |
| [FAB-104](E1-planejamento-e-arquitetura/FAB-104-dividir-o-trabalho-e-definir-os-criterios-de-desem.md) | **Dividir o trabalho e definir os critérios de desempenho** | Quebrar E2–E7 em tarefas com critérios de aceite executáveis e fixar os 8 critérios de desempenho da validação. | ✅ Concluída |
| [FAB-105](E1-planejamento-e-arquitetura/FAB-105-definir-os-cinco-projetos-de-teste.md) | **Definir os cinco projetos de teste** | Escolher cinco pedidos reais, de tamanhos e domínios diferentes, que a validação (E8–E10) vai executar sem intervenção. | 🔄 Em andamento |
| [FAB-105.1](E1-planejamento-e-arquitetura/FAB-105.1-app-realista-como-sexto-projeto-de-teste.md) | **↳ App realista de agendamento como sexto projeto de teste** | Plus de FAB-105: Plus: além dos cinco projetos de teste, um app de agendamento (web + celular) de porte profissional, com login, dados e pagamento simulado, roda na validação. | ✅ Concluída |

## E2 — Fundação do sistema

**Proposta da etapa:** Os testes rodam sem internet e sem consumir o serviço do modelo.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 5/5

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-201](E2-fundacao-do-sistema/FAB-201-montar-o-ambiente-e-a-verificacao-em-um-comando.md) | **Montar o ambiente e a verificação em um comando** | Projeto Phoenix com formatação, compilação sem avisos, Credo estrito, testes e Dialyzer encadeados em `mix factory.ci`. | ✅ Concluída |
| [FAB-201.1](E2-fundacao-do-sistema/FAB-201.1-um-comando-para-subir-o-banco-local.md) | **↳ Um comando para subir o banco local** | Subtarefa de FAB-201: `mix factory.db` cria, sobe, derruba e consulta o cluster PostgreSQL local, para o sistema rodar só a partir deste repositório. | ✅ Concluída |
| [FAB-202](E2-fundacao-do-sistema/FAB-202-criar-o-banco-de-dados-e-a-contagem-de-custo.md) | **Criar o banco de dados e a contagem de custo** | Esquema de projetos, tarefas, ciclos, despachos e consumos; custo contado em duas unidades (cota e dólar). | ✅ Concluída |
| [FAB-203](E2-fundacao-do-sistema/FAB-203-criar-as-fronteiras-do-modelo-e-da-busca-com-subst.md) | **Criar as fronteiras do modelo e da busca, com substitutos de teste** | Behaviours para o executor de agentes e para o gerador de embeddings, cada um com um adaptador falso usado nos testes. | ✅ Concluída |
| [FAB-204](E2-fundacao-do-sistema/FAB-204-copia-de-seguranca-do-banco.md) | **Cópia de segurança do banco** | `mix factory.backup` e `mix factory.restore`, com ida e volta provada num estágio próprio da verificação. | ✅ Concluída |
| [FAB-205](E2-fundacao-do-sistema/FAB-205-marco-e2-a-suite-roda-sem-internet-e-sem-cota.md) | **MARCO E2 — a suíte roda sem internet e sem cota** | Teste permanente que falha se houver tráfego de rede, cliente HTTP carregado ou chave de acesso no ambiente. | ✅ Concluída |

## E3 — O agente e as ferramentas

**Proposta da etapa:** Um agente resolve uma tarefa real com o custo gravado, e trocar de fornecedor não mexe no núcleo.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-301](E3-o-agente-e-as-ferramentas/FAB-301-ferramentas-de-arquivo-e-de-comando.md) | **Ferramentas de arquivo e de comando** | Ler, listar, buscar, escrever e editar arquivos; rodar comando com prazo, matando a árvore de processos inteira. | ✅ Concluída |
| [FAB-302](E3-o-agente-e-as-ferramentas/FAB-302-confinamento-nenhum-agente-escreve-fora-do-projeto.md) | **Confinamento: nenhum agente escreve fora do projeto** | Toda ferramenta resolve o caminho real e recusa absoluto, `..`, link, junção, UNC e dispositivo; o shell do agente roda em sandbox. | ✅ Concluída |
| [FAB-303](E3-o-agente-e-as-ferramentas/FAB-303-resumo-do-projeto-para-orientar-o-agente.md) | **Resumo do projeto para orientar o agente** | Índice denso gerado do código (árvore + assinaturas) e prefixo estável do prompt, com pontos de cache. | ✅ Concluída |
| [FAB-304](E3-o-agente-e-as-ferramentas/FAB-304-o-agente-como-processo-supervisionado-com-limite-d.md) | **O agente como processo supervisionado, com limite de chamadas** | Laço de uso de ferramentas como processo OTP; teto de chamadas por papel imposto pelo sistema, não pedido no prompt. | ✅ Concluída |
| [FAB-305](E3-o-agente-e-as-ferramentas/FAB-305-adaptadores-do-fornecedor-com-o-controle-medido-an.md) | **Adaptadores do fornecedor, com o controle medido antes** | Dois adaptadores atrás da mesma fronteira: o CLI do fornecedor (assinatura) e a API por token. A governança do CLI foi medida antes de decidir. | ✅ Concluída |
| [FAB-305.1](E3-o-agente-e-as-ferramentas/FAB-305.1-ferramentas-da-fabrica-servidas-ao-cli-julgadas-antes-de-rodar.md) | **↳ Ferramentas da fábrica servidas ao CLI, julgadas antes de rodar** | Plus de FAB-305: Plus: no adaptador do CLI, ler, escrever, editar e relatar passam pelas ferramentas da própria fábrica (via MCP); a recusa chega ao agente como erro e o teto de ações vale dentro da sessão. | ✅ Concluída |
| [FAB-305.2](E3-o-agente-e-as-ferramentas/FAB-305.2-raiz-com-nome-longo-e-teto-de-acoes-medido.md) | **↳ Raiz com nome longo e teto de ações medido** | Subtarefa de FAB-305: O CLI abre na pasta do projeto com o nome longo do Windows (raiz curta impossível de expandir é recusada antes), e o teto de 60 ações foi conferido contra 605 despachos reais. | ✅ Concluída |
| [FAB-305.3](E3-o-agente-e-as-ferramentas/FAB-305.3-shell-servido-pela-fabrica-no-windows.md) | **↳ Shell servido pela fábrica no Windows, julgado pela lista de prefixos** | Subtarefa de FAB-305: No Windows nativo, o comando do agente passa pelo servidor de ferramentas da fábrica, julgado pela mesma lista de prefixos e contado no teto de ações; o `Bash` do CLI sai da linha de comando. | ✅ Concluída |
| [FAB-305.4](E3-o-agente-e-as-ferramentas/FAB-305.4-construtor-ensaia-os-comandos-dos-criterios.md) | **↳ O construtor pode ensaiar no Windows os comandos simples dos próprios critérios** | Subtarefa de FAB-305: A ferramenta `run` também aprova os comandos dos critérios da tarefa, e a tarefa de fundação consegue rodar os próprios testes antes de existir a lista de comandos do projeto. | ✅ Concluída |
| [FAB-306](E3-o-agente-e-as-ferramentas/FAB-306-marco-e3-um-agente-real-resolve-uma-tarefa-real-co.md) | **MARCO E3 — um agente real resolve uma tarefa real, com o custo gravado** | Probe contra o modelo real: o agente escreve o arquivo pedido, há uma linha de consumo por volta e a soma bate com o banco. | ✅ Concluída |

## E4 — Linha de produção de tarefas

**Proposta da etapa:** Uma tarefa percorre os seis estados, é reprovada de propósito, é refeita e conclui.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 8/8

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-401](E4-linha-de-producao-de-tarefas/FAB-401-os-seis-estados-com-a-mudanca-gravada-de-uma-vez-s.md) | **Os seis estados, com a mudança gravada de uma vez só** | Máquina de estados pura e transição transacional: estado, relatório e custo na mesma transação. | ✅ Concluída |
| [FAB-402](E4-linha-de-producao-de-tarefas/FAB-402-fila-por-dependencias-e-equipe-especializada.md) | **Fila por dependências e equipe especializada** | Promover tarefas cujas dependências concluíram e ordenar a fila; resolver o especialista que constrói cada tarefa. | ✅ Concluída |
| [FAB-403](E4-linha-de-producao-de-tarefas/FAB-403-criterios-de-aceite-executados-sozinhos.md) | **Critérios de aceite executados sozinhos** | Ler os comandos `verify:` da tarefa, rodar só os permitidos e separar comando quebrado de entrega errada. | ✅ Concluída |
| [FAB-403.1](E4-linha-de-producao-de-tarefas/FAB-403.1-teste-de-prazo-independe-da-velocidade-da-maquina.md) | **↳ Teste de prazo esgotado independe da velocidade da máquina** | Subtarefa de FAB-403: O teste da repetição após prazo esgotado usa um comando que nunca termina, em vez de depender de a máquina ser lenta. | ✅ Concluída |
| [FAB-403.2](E4-linha-de-producao-de-tarefas/FAB-403.2-criterio-com-saida-perdida-e-reexecutado.md) | **↳ Critério que falha sem saída é reexecutado** | Subtarefa de FAB-403: O critério que falha com código diferente de zero e saída vazia é reexecutado até 2 vezes, porque a saída se perdeu no caminho. | ✅ Concluída |
| [FAB-403.3](E4-linha-de-producao-de-tarefas/FAB-403.3-suite-implicita-nao-roda-duas-vezes.md) | **↳ Suíte implícita não roda duas vezes** | Subtarefa de FAB-403: Quando a tarefa já declara um comando que roda a suíte (`mix factory.ci`), a suíte implícita não é acrescentada. | ✅ Concluída |
| [FAB-403.4](E4-linha-de-producao-de-tarefas/FAB-403.4-uv-em-comando-de-criterio.md) | **↳ `uv` pode rodar e sincronizar o projeto num comando de critério** | Subtarefa de FAB-403: Projetos Python que usam `uv run pytest` como comando de prova deixam de ter o critério recusado. | ✅ Concluída |
| [FAB-403.5](E4-linha-de-producao-de-tarefas/FAB-403.5-verificador-roda-a-suite-do-projeto.md) | **↳ O verificador roda a suíte declarada do projeto** | Subtarefa de FAB-403: Além dos critérios da tarefa, o verificador roda a suíte de testes declarada do projeto, e uma regressão em outra parte reprova a tarefa. | ✅ Concluída |
| [FAB-404](E4-linha-de-producao-de-tarefas/FAB-404-os-dois-portoes.md) | **Os dois portões** | Verificador (funciona?) e revisor (é o que foi pedido? está correto?). O revisor não recebe ferramenta de escrita. | ✅ Concluída |
| [FAB-404.1](E4-linha-de-producao-de-tarefas/FAB-404.1-achado-low-e-aviso-nao-reprovacao.md) | **↳ Um achado `low` é aviso, não reprovação** | Subtarefa de FAB-404: O revisor reprova só com achado `critical`, `high` ou `medium`; o `low` vira aviso no relatório e a tarefa conclui. | ✅ Concluída |
| [FAB-404.2](E4-linha-de-producao-de-tarefas/FAB-404.2-criterio-que-nao-roda-bloqueia.md) | **↳ Critério cujo comando não roda bloqueia a tarefa** | Subtarefa de FAB-404: O portão nunca aprova enquanto um critério de comando não puder rodar; a tarefa vai a `blocked` com o motivo. | ✅ Concluída |
| [FAB-404.3](E4-linha-de-producao-de-tarefas/FAB-404.3-criterio-que-nao-roda-e-replanejado.md) | **↳ Critério que não roda é replanejado uma vez em vez de bloquear de imediato** | Subtarefa de FAB-404: Um critério que não pode rodar segue a saída única de fim de linha: replanejar uma vez, e bloquear só se a tarefa já veio de um replanejamento. | ✅ Concluída |
| [FAB-405](E4-linha-de-producao-de-tarefas/FAB-405-diagnostico-da-reprovacao-e-escada-de-resposta.md) | **Diagnóstico da reprovação e escada de resposta** | Decidir COMO refazer: modelo mais forte, outro especialista, replanejar e, se a substituta também esgotar os ciclos, passar ao humano. | ✅ Concluída |
| [FAB-405.1](E4-linha-de-producao-de-tarefas/FAB-405.1-limite-de-ciclos-em-todas-as-saidas-do-worker.md) | **↳ Limite de ciclos em todas as saídas do worker** | Subtarefa de FAB-405: Verificador ou revisor reprovado bloqueia a tarefa ao atingir o máximo da escada; exceção antes da resposta do agente libera a tarefa. | ✅ Concluída |
| [FAB-405.2](E4-linha-de-producao-de-tarefas/FAB-405.2-retrabalho-sobe-de-modelo-pela-escada.md) | **↳ Retrabalho sobe de modelo pela escada, com o diagnóstico na fila** | Subtarefa de FAB-405: O construtor de um retrabalho pergunta à escada: sobe para o modelo reforçado, troca o especialista pelo genérico quando é o caso, e recebe o escopo e as voltas do diagnóstico da última reprovação. | ✅ Concluída |
| [FAB-405.3](E4-linha-de-producao-de-tarefas/FAB-405.3-replanejamento-uma-vez-por-linhagem.md) | **↳ Replanejar uma vez por linhagem quando os ciclos acabam ou o gasto passa do teto** | Subtarefa de FAB-405: Uma tarefa que esgota os ciclos, ou que gasta acima do teto de redespacho, é dividida em substitutas pelo planejador uma vez; a substituta que falhar de novo vai a `blocked`. | ✅ Concluída |
| [FAB-405.4](E4-linha-de-producao-de-tarefas/FAB-405.4-fim-do-replanejamento-solta-o-freio.md) | **↳ O fim do replanejamento solta o freio do piloto e promove as substitutas** | Subtarefa de FAB-405: Depois de um replanejamento, as substitutas sem dependência ficam prontas e o piloto retoma sozinho, com o mesmo teto e as mesmas rodadas. | ✅ Concluída |
| [FAB-406](E4-linha-de-producao-de-tarefas/FAB-406-teto-de-gasto-por-rodada-e-por-tarefa.md) | **Teto de gasto por rodada e por tarefa** | O sistema não deixa começar o trabalho que não cabe no teto — e nunca corta no meio. | ✅ Concluída |
| [FAB-406.1](E4-linha-de-producao-de-tarefas/FAB-406.1-estimativa-padrao-por-tarefa-recalibrada.md) | **↳ Estimativa padrão por tarefa recalibrada** | Subtarefa de FAB-406: O valor de partida da estimativa por tarefa concluída foi recalibrado. | ✅ Concluída |
| [FAB-406.2](E4-linha-de-producao-de-tarefas/FAB-406.2-teto-conferido-antes-de-cada-rodada.md) | **↳ Teto conferido antes de cada rodada, com estimativa pela história do projeto** | Subtarefa de FAB-406: O piloto pergunta ao teto se a próxima tarefa cabe ANTES de lançar a rodada, e não redespacha uma tarefa que já gastou demais. | ✅ Concluída |
| [FAB-406.3](E4-linha-de-producao-de-tarefas/FAB-406.3-estimativa-da-primeira-tarefa-de-projeto-novo.md) | **↳ Estimativa da primeira tarefa de um projeto sem histórico** | Subtarefa de FAB-406: Um projeto novo, sem tarefa concluída, estima a primeira tarefa pelo custo medido de projetos gerados, e não pelo das tarefas da própria fábrica. | ✅ Concluída |
| [FAB-407](E4-linha-de-producao-de-tarefas/FAB-407-do-pedido-as-tarefas-o-planejador.md) | **Do pedido às tarefas: o planejador** | Traduzir um pedido em linguagem natural num grafo de 8 a 12 tarefas validado, gravado numa transação, e publicar tarefas em markdown. | ✅ Concluída |
| [FAB-407.1](E4-linha-de-producao-de-tarefas/FAB-407.1-doutrina-do-planejador-exige-ci-json-e-contrato-de-saida.md) | **↳ Doutrina do planejador: ci.json na fundação e contrato do código de saída** | Subtarefa de FAB-407: A doutrina manda a primeira tarefa criar `_management/ci.json` e diz que um comando de critério passa com código de saída 0. | ✅ Concluída |
| [FAB-407.2](E4-linha-de-producao-de-tarefas/FAB-407.2-mix-factory-plan-cria-o-projeto-como-repositorio-git-proprio.md) | **↳ `mix factory.plan` cria o projeto como repositório git próprio, com opção `--domain`** | Subtarefa de FAB-407: O projeto novo nasce em `generated-projects/<nome>` como repositório git próprio; `--domain` escolhe o domínio. | ✅ Concluída |
| [FAB-407.3](E4-linha-de-producao-de-tarefas/FAB-407.3-de-1-a-12-tarefas-em-projeto-com-trabalho-concluido.md) | **↳ De 1 a 12 tarefas em projeto que já tem trabalho concluído** | Subtarefa de FAB-407: O planejador aceita de 1 a 12 tarefas quando o projeto já tem pelo menos uma concluída; o intervalo de 8 a 12 continua valendo para projeto novo. | ✅ Concluída |
| [FAB-407.7](E4-linha-de-producao-de-tarefas/FAB-407.7-manifesto-nas-areas-traz-o-lockfile.md) | **↳ Um manifesto nas áreas traz o lockfile dele** | Subtarefa de FAB-407: O lockfile que os testes reescrevem entra no commit da tarefa quando o manifesto dele está nas áreas. | ✅ Concluída |
| [FAB-407.8](E4-linha-de-producao-de-tarefas/FAB-407.8-custo-do-planejamento-gravado.md) | **↳ O custo do planejamento é gravado e conta para o teto do piloto** | Subtarefa de FAB-407: A chamada ao planejador grava o seu uso, e o piloto já começa contando esse gasto. | ✅ Concluída |
| [FAB-407.9](E4-linha-de-producao-de-tarefas/FAB-407.9-planejar-de-novo-e-recusado.md) | **↳ Planejar de novo um projeto já planejado é recusado antes de gastar** | Subtarefa de FAB-407: `mix factory.plan` sobre um projeto que já tem fases devolve "project already exists" sem chamar o planejador. | ✅ Concluída |
| [FAB-407.10](E4-linha-de-producao-de-tarefas/FAB-407.10-criterios-validados-antes-de-gravar-o-plano.md) | **↳ Critérios de comando são validados contra a lista de permitidos antes de gravar o plano** | Subtarefa de FAB-407: Um plano com critério de comando que o verificador não poderia rodar volta ao planejador uma vez, com as recusas, antes de ser gravado. | ✅ Concluída |
| [FAB-408](E4-linha-de-producao-de-tarefas/FAB-408-marco-e4-reprovada-de-proposito-refeita-e-concluid.md) | **MARCO E4 — reprovada de propósito, refeita e concluída** | Teste permanente: uma tarefa percorre a linha de pronta a concluída, é reprovada por entrega errada, sobe de modelo e conclui. | ✅ Concluída |

## E5 — Paralelismo e tolerância a falhas

**Proposta da etapa:** Três tarefas em paralelo; encerrar uma no meio não afeta as outras, e ela volta à fila.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-501](E5-paralelismo-e-tolerancia-a-falhas/FAB-501-um-processo-supervisionado-por-tarefa.md) | **Um processo supervisionado por tarefa** | Árvore de supervisão e registro dos agentes em voo; a queda de um não afeta os outros. | ✅ Concluída |
| [FAB-502](E5-paralelismo-e-tolerancia-a-falhas/FAB-502-fila-duravel-no-banco.md) | **Fila durável no banco** | Enfileirar o trabalho e mudar o estado da tarefa na mesma transação (Oban). | ✅ Concluída |
| [FAB-502.1](E5-paralelismo-e-tolerancia-a-falhas/FAB-502.1-teste-de-queda-sem-espera-de-desligamento.md) | **↳ Teste de queda sem espera de desligamento** | Subtarefa de FAB-502: As duas instâncias do Oban do teste de queda param sem o prazo de desligamento educado de 15 s. | ✅ Concluída |
| [FAB-503](E5-paralelismo-e-tolerancia-a-falhas/FAB-503-tarefas-em-paralelo-sem-disputar-arquivo.md) | **Tarefas em paralelo sem disputar arquivo** | As áreas declaradas de cada tarefa funcionam como exclusão mútua; o número em voo respeita o perfil de 8 GB. | ✅ Concluída |
| [FAB-504](E5-paralelismo-e-tolerancia-a-falhas/FAB-504-reconhecer-o-limite-de-uso-do-fornecedor-e-retomar.md) | **Reconhecer o limite de uso do fornecedor e retomar** | Ao bater na cota, pausar sem perder nada, dormir até a reabertura anunciada e rearmar sozinho. | ✅ Concluída |
| [FAB-505](E5-paralelismo-e-tolerancia-a-falhas/FAB-505-recuperar-trabalho-interrompido.md) | **Recuperar trabalho interrompido** | Depois de uma queda, achar as tarefas órfãs, devolver o estado delas e commitar o trabalho parcial em nome da tarefa. | ✅ Concluída |
| [FAB-506](E5-paralelismo-e-tolerancia-a-falhas/FAB-506-marco-e5-tres-em-paralelo-e-matar-uma-nao-derruba-.md) | **MARCO E5 — três em paralelo, e matar uma não derruba as outras** | Teste permanente com processos reais: três agentes em voo, um é morto, os outros seguem e o morto volta à fila. | ✅ Concluída |

## E6 — Memória do projeto

**Proposta da etapa:** O agente cita a decisão anterior, com a fonte certa, em vez de decidir de novo.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 5/6

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-601](E6-memoria-do-projeto/FAB-601-medir-antes-de-escolher-onde-a-busca-roda.md) | **Medir antes de escolher onde a busca roda** | Medir memória e tempo do embedding local e escolher o adaptador; dimensão do índice conferida contra o modelo. | ✅ Concluída |
| [FAB-602](E6-memoria-do-projeto/FAB-602-guardar-o-historico-em-trechos-consultaveis.md) | **Guardar o histórico em trechos consultáveis** | Quebrar o histórico do projeto em trechos por seção e gravá-los com embedding, reprocessando só o que mudou. | ✅ Concluída |
| [FAB-602.1](E6-memoria-do-projeto/FAB-602.1-ingerir-a-memoria-do-projeto-ao-concluir-uma-tarefa.md) | **↳ Ingerir a memória do projeto ao concluir uma tarefa** | Subtarefa de FAB-602: A fila ingere os arquivos de histórico do projeto quando uma tarefa conclui, para o próximo despacho recuperá-los. | ✅ Concluída |
| [FAB-603](E6-memoria-do-projeto/FAB-603-busca-por-significado-e-por-termo-exato.md) | **Busca por significado e por termo exato** | Busca híbrida com fusão recíproca de postos, filtrada por projeto antes da distância vetorial. | ✅ Concluída |
| [FAB-604](E6-memoria-do-projeto/FAB-604-entregar-o-contexto-com-a-fonte-citada.md) | **Entregar o contexto com a fonte citada** | Montar o bloco de contexto recuperado, com a fonte de cada trecho, pronto para entrar no despacho depois da faixa cacheada. | ✅ Concluída |
| [FAB-604.1](E6-memoria-do-projeto/FAB-604.1-falha-na-busca-de-memoria-despacha-sem-o-bloco.md) | **↳ Falha na busca de memória despacha sem o bloco de contexto** | Subtarefa de FAB-604: Se a busca de memória falha, o despacho segue sem o bloco de contexto e com um aviso no log. | ✅ Concluída |
| [FAB-605](E6-memoria-do-projeto/FAB-605-avaliar-a-qualidade-da-busca.md) | **Avaliar a qualidade da busca** | Conjunto de perguntas com resposta conhecida; recall@8, recall@1 e MRR; busca abaixo da linha de base desliga o bloco. | ✅ Concluída |
| [FAB-605.1](E6-memoria-do-projeto/FAB-605.1-corpus-real-ingerido-uma-vez-nos-testes.md) | **↳ Corpus real ingerido uma vez nos testes de avaliação** | Subtarefa de FAB-605: Os 3 testes contra o corpus real viram 1, com uma única ingestão; o teste do buscador com erro usa um corpus pequeno. | ✅ Concluída |
| [FAB-606](E6-memoria-do-projeto/FAB-606-marco-e6-o-agente-cita-a-decisao-anterior.md) | **MARCO E6 — o agente cita a decisão anterior** | Observar um agente real recebendo o bloco recuperado e citando a decisão anterior com a fonte certa. | ✅ Concluída |

## E7 — Painel e automação

**Proposta da etapa:** Um projeto inteiro acompanhado na tela, do pedido à entrega, com o custo em tempo real.  
**Progresso:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩⬜ 7/8

| Chave | Título | O que fez | Status |
|---|---|---|---|
| [FAB-701](E7-painel-e-automacao/FAB-701-medidas-de-cada-execucao.md) | **Medidas de cada execução** | Barramento de eventos do motor: início e fim de cada despacho, cada volta (tokens e custo), mudança de estado e cota. | ✅ Concluída |
| [FAB-701.1](E7-painel-e-automacao/FAB-701.1-laco-do-agente-emite-o-evento-de-volta.md) | **↳ O laço do agente emite o evento de volta** | Subtarefa de FAB-701: Cada volta do agente emite `[:factory, :dispatch, :turn]`, e o console acompanha o despacho ao vivo. | ✅ Concluída |
| [FAB-701.2](E7-painel-e-automacao/FAB-701.2-transicao-confirmada-emite-mudanca-de-estado.md) | **↳ Toda transição confirmada emite o evento de mudança de estado** | Subtarefa de FAB-701: Toda mudança real de estado de uma tarefa emite `[:factory, :task, :transition]` depois do commit, e o quadro se atualiza sozinho. | ✅ Concluída |
| [FAB-702](E7-painel-e-automacao/FAB-702-quadro-de-tarefas-e-console-ao-vivo-com-custo.md) | **Quadro de tarefas e console ao vivo, com custo** | LiveView com o quadro por estado (com o custo de cada tarefa) e o console com os agentes em execução, o custo e a cota. | ✅ Concluída |
| [FAB-702.1](E7-painel-e-automacao/FAB-702.1-pagina-do-projeto-com-quadro-em-colunas-fila-e-novo-projeto.md) | **↳ Página do projeto: quadro em colunas, pausa da fila, novo projeto e novo layout** | Subtarefa de FAB-702: A página do projeto opera a fábrica: quadro em colunas, pausar e retomar a fila, criação de projeto e novo layout. | ✅ Concluída |
| [FAB-702.2](E7-painel-e-automacao/FAB-702.2-identidade-visual-do-painel-guiada-pelo-catalogo.md) | **↳ Identidade visual do painel guiada pelo catálogo, com checagem de contraste** | Plus de FAB-702: Plus: o painel aplica a si mesmo a entrada `interface` do catálogo; um teste automatizado prova o contraste AA dos tokens de cor nos temas claro e escuro. | ✅ Concluída |
| [FAB-703](E7-painel-e-automacao/FAB-703-parar-e-retomar.md) | **Parar e retomar** | Um botão encerra o processo supervisionado da tarefa, que volta à fila sem perder o trabalho. | ✅ Concluída |
| [FAB-704](E7-painel-e-automacao/FAB-704-rodadas-automaticas-com-teto-de-gasto.md) | **Rodadas automáticas com teto de gasto** | Piloto automático: encadeia rodadas até um critério de parada, com teto de gasto e de rodadas obrigatórios. | ✅ Concluída |
| [FAB-704.1](E7-painel-e-automacao/FAB-704.1-piloto-supervisionado-por-projeto-e-gasto-de-retrabalho-no-teto.md) | **↳ Piloto automático supervisionado por projeto, gasto de retrabalho no teto e motivo de parada legível** | Subtarefa de FAB-704: Cada piloto vive sob um supervisor, o retrabalho conta no teto de gasto e a parada mostra o motivo em texto. | ✅ Concluída |
| [FAB-704.2](E7-painel-e-automacao/FAB-704.2-primeiro-motivo-de-parada-mantido.md) | **↳ O primeiro motivo de parada do piloto é mantido** | Subtarefa de FAB-704: Uma reavaliação tardia de um piloto já parado não troca mais o motivo da parada. | ✅ Concluída |
| [FAB-705](E7-painel-e-automacao/FAB-705-entregas-que-nao-sao-codigo.md) | **Entregas que não são código** | Trilha genérica: o artefato tem gerador e verificador próprios, e todo critério recebe um grau de prova obrigatório. | ✅ Concluída |
| [FAB-705.1](E7-painel-e-automacao/FAB-705.1-verificacao-generica-fecha-pelos-graus-de-prova-do-conferente.md) | **↳ Verificação genérica fecha pelos graus de prova do conferente** | Subtarefa de FAB-705: Na trilha genérica, o portão só aprova se todo critério sem comando for rotulado pelo conferente. | ✅ Concluída |
| [FAB-705.2](E7-painel-e-automacao/FAB-705.2-doutrina-do-planejador-segue-a-trilha-do-projeto.md) | **↳ Doutrina do planejador segue a trilha do projeto** | Subtarefa de FAB-705: O planejador lê a doutrina de software ou a genérica conforme o domínio do projeto. | ✅ Concluída |
| [FAB-706](E7-painel-e-automacao/FAB-706-busca-de-segredos-antes-de-publicar.md) | **Busca de segredos antes de publicar** | Varredura de chaves e credenciais no que vai ser commitado ou publicado. | ✅ Concluída |
| [FAB-706.1](E7-painel-e-automacao/FAB-706.1-varredura-de-segredos-antes-de-todo-commit.md) | **↳ Varredura de segredos antes de todo commit** | Subtarefa de FAB-706: o commit recusa conteúdo com chave e o worker bloqueia a tarefa com arquivo:linha, nunca o valor. | ✅ Concluída |
| [FAB-707](E7-painel-e-automacao/FAB-707-o-agente-real-de-ponta-a-ponta.md) | **O agente real de ponta a ponta** | Despacho montado a partir da tarefa e da doutrina de cada papel; a fila sobe o agente real e fecha o laço com os portões. | ✅ Concluída |
| [FAB-707.1](E7-painel-e-automacao/FAB-707.1-relatorio-do-agente-lido-de-um-bloco-delimitado.md) | **↳ Relatório do agente lido de um bloco delimitado quando falta a ferramenta** | Subtarefa de FAB-707: Sem a ferramenta `report_result`, o relatório vem num bloco delimitado no fim da resposta do agente. | ✅ Concluída |
| [FAB-707.2](E7-painel-e-automacao/FAB-707.2-provedor-entrega-a-doutrina-isola-conectores-e-aprova-o-shell-por-prefixo.md) | **↳ Provedor entrega a doutrina, isola conectores e aprova o shell por prefixo no Windows** | Subtarefa de FAB-707: O adaptador do CLI passa a doutrina do papel por stdin, isola a sessão dos conectores e, no Windows, aprova o shell por lista de prefixos (com sondas). | ✅ Concluída |
| [FAB-707.3](E7-painel-e-automacao/FAB-707.3-cada-papel-da-fila-sob-a-doutrina-da-sua-trilha.md) | **↳ Cada papel da fila sob a doutrina da sua trilha** | Subtarefa de FAB-707: A fila escolhe a doutrina pela trilha, commita as áreas do construtor e promove os dependentes ao concluir. | ✅ Concluída |
| [FAB-707.4](E7-painel-e-automacao/FAB-707.4-lancador-de-um-clique.md) | **↳ Lançador de um clique (`START.bat` / `start.ps1`)** | Plus de FAB-707: Plus: um clique em `START.bat` confere os pré-requisitos, sobe banco e serviços e abre o painel. | ✅ Concluída |
| [FAB-707.5](E7-painel-e-automacao/FAB-707.5-lancador-constroi-os-assets-quando-falta-o-css.md) | **↳ Lançador constrói os assets quando as dependências existem e o CSS nunca foi construído** | Subtarefa de FAB-707: Se `priv/static/assets/css/app.css` não existe, o lançador roda `assets.setup` e `assets.build`. | ✅ Concluída |
| [FAB-707.6](E7-painel-e-automacao/FAB-707.6-catalogo-curado-de-especialistas-e-equipe-composta-pelo-planejador.md) | **↳ Catálogo curado de especialistas e equipe composta pelo planejador** | Plus de FAB-707: Plus: o planejador monta a equipe a partir de um catálogo versionado de especialistas, com origem, licença e critério de remoção. | ✅ Concluída |
| [FAB-707.7](E7-painel-e-automacao/FAB-707.7-desempenho-por-versao-de-especialista-na-pagina-do-projeto.md) | **↳ Desempenho por versão de especialista na página do projeto** | Plus de FAB-707: Plus: a página do projeto mostra, por versão de especialista, as tarefas concluídas, a aprovação na primeira tentativa e a diferença para a versão anterior. | ✅ Concluída |
| [FAB-707.8](E7-painel-e-automacao/FAB-707.8-licoes-do-especialista-promovidas-por-repeticao-ou-aprovacao.md) | **↳ Lições do especialista, promovidas por repetição ou aprovação** | Plus de FAB-707: Plus: os achados dos portões viram propostas de lição de uma linha; a lição entra numa versão nova do especialista quando se repete ou é aprovada. | ✅ Concluída |
| [FAB-707.9](E7-painel-e-automacao/FAB-707.9-auditoria-de-seguranca-no-marco-de-fase.md) | **↳ Auditoria de segurança no marco de fase, com passada que tenta derrubar o achado** | Plus de FAB-707: Plus: quando a última tarefa de uma fase do plano conclui, uma passada procura falhas de segurança e outra tenta derrubar cada achado; o relatório guarda só o que sobreviveu. | ✅ Concluída |
| [FAB-707.11](E7-painel-e-automacao/FAB-707.11-pilha-do-projeto-decidida-por-codigo.md) | **↳ Pilha do projeto decidida por código, gravada e validada no planejamento** | Plus de FAB-707: Plus: a pilha de tecnologia do projeto sai de uma tabela fechada em código, não da escolha do modelo; tecnologia citada no pedido manda, e desvio do padrão exige critério e motivo. | ✅ Concluída |
| [FAB-707.12](E7-painel-e-automacao/FAB-707.12-entradas-do-catalogo-injetadas-no-despacho-por-pilha-e-area.md) | **↳ Entradas do catálogo etiquetadas e injetadas em cada despacho, por pilha e por área** | Plus de FAB-707: Plus: o código escolhe até 2 entradas do catálogo pela pilha do projeto e mais 1 pela área da tarefa, injeta no despacho e registra quais foram em `dispatches.injected_entries`. | ✅ Concluída |
| [FAB-707.13](E7-painel-e-automacao/FAB-707.13-nove-entradas-novas-no-catalogo.md) | **↳ Nove entradas novas no catálogo, todas alcançáveis pela pilha** | Plus de FAB-707: Plus: o catálogo vai de 5 a 14 entradas (Node, pytest, python-pptx, documento, FastAPI, Go, Rust, Playwright e Docker); a tabela da pilha passa a alcançar todas. | ✅ Concluída |
| [FAB-707.14](E7-painel-e-automacao/FAB-707.14-perfil-do-projeto-e-lacuna-de-catalogo-como-tarefa.md) | **↳ Perfil do projeto derivado dos arquivos e lacuna de catálogo que vira tarefa bloqueada** | Plus de FAB-707: Plus: `Factory.Profile` lê pilha, comando de prova e convenções do disco e manda o resultado em todo despacho; rótulo do perfil sem entrada no catálogo vira uma tarefa bloqueada. | ✅ Concluída |
| [FAB-707.15](E7-painel-e-automacao/FAB-707.15-canario-a-b-enxuto-para-medir-uma-entrada-do-catalogo.md) | **↳ Canário A/B enxuto que mede uma entrada do catálogo contra critérios ocultos** | Plus de FAB-707: Plus: `mix factory.canary` faz o mesmo mini-projeto COM e SEM uma entrada, n vezes cada, confere critérios que o agente nunca viu e devolve manter ou aposentar. | ✅ Concluída |
| [FAB-707.19](E7-painel-e-automacao/FAB-707.19-etiqueta-de-linguagem-base-coberta-pela-pilha.md) | **↳ Etiqueta de linguagem base coberta pelas entradas da própria pilha** | Plus de FAB-707: Plus: um projeto Python com FastAPI ou pytest não gera mais a lacuna de catálogo falsa "python". | ✅ Concluída |
| [FAB-707.20](E7-painel-e-automacao/FAB-707.20-run-recusa-escrita-do-git.md) | **↳ A ferramenta run recusa escrita do git; o commit passa pelo caminho restrito às áreas** | Subtarefa de FAB-707: O agente não consegue mais commitar pela ferramenta `run`: só leitura do git passa, e o commit fica com o sistema, restrito às áreas da tarefa. | ✅ Concluída |
| [FAB-707.21](E7-painel-e-automacao/FAB-707.21-gitignore-inicial-cobre-os-caches.md) | **↳ O .gitignore inicial cobre os caches gerados** | Subtarefa de FAB-707: O `.gitignore` de um projeto novo lista os caches e artefatos das pilhas do catálogo, e os arquivos que os testes geram não barram mais o commit. | ✅ Concluída |
| [FAB-707.22](E7-painel-e-automacao/FAB-707.22-commit-recusado-devolve-a-tarefa.md) | **↳ Commit recusado devolve a tarefa em vez de concluí-la** | Subtarefa de FAB-707: Uma tarefa só conclui com o trabalho commitado: commit recusado volta ao construtor com o motivo. | ✅ Concluída |
| [FAB-707.18](E7-painel-e-automacao/FAB-707.18-catalogo-sob-demanda.md) | **↳ Catálogo sob demanda: índice no despacho, corpo da entrada pedido pelo agente** | Plus de FAB-707: Plus: o despacho anuncia um índice do catálogo e o agente pode pedir o corpo de qualquer entrada com a ferramenta somente-leitura `catalog(id)`. | ✅ Concluída |
| [FAB-707.23](E7-painel-e-automacao/FAB-707.23-agente-usa-o-indice-do-catalogo.md) | **↳ O agente usa o índice do catálogo (três alavancas)** | Plus de FAB-707: Plus: o índice vira gatilho, a doutrina manda consultá-lo e a ferramenta de arquivo lembra a entrada certa na hora em que o arquivo é tocado; o agente passa a pedir o corpo da entrada. | ✅ Concluída |
| [FAB-708](E7-painel-e-automacao/FAB-708-marco-e7-um-projeto-inteiro-sem-intervencao-acompa.md) | **MARCO E7 — um projeto inteiro, sem intervenção, acompanhado na tela** | Do pedido à entrega com uma única intervenção humana (o pedido), com teto de gasto e custo ao vivo. | ✅ Concluída |
