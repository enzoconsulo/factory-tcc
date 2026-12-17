# Os cinco projetos de teste

> **Proposta — a validar com o orientador.**

Escolhidos para variar tamanho, tipo de entrega e risco. Não são usados durante a construção
(E2–E7): só entram na validação, para a régua não ser ajustada ao sistema.

| # | Projeto | Pedido (resumo) | Tamanho | Pronto quando |
|---|---|---|---|---|
| P1 | Lista de tarefas em linha de comando | "Um programa de terminal para adicionar, listar, concluir e remover tarefas, salvas em arquivo." | pequeno | os quatro comandos funcionam e os testes passam |
| P2 | API de biblioteca | "Uma API REST para cadastrar livros e leitores e registrar empréstimos e devoluções, com banco de dados." | médio | CRUD + regra de empréstimo (sem livro emprestado duas vezes) testados |
| P3 | Relatório a partir de planilha | "Ler um CSV de vendas, validar as linhas e gerar um relatório com totais por mês e por produto." | pequeno | linhas inválidas são apontadas; totais conferem com um gabarito |
| P4 | Site de portfólio | "Um site estático de três páginas (início, projetos, contato), responsivo e acessível." | médio | as três páginas existem, passam numa checagem de acessibilidade e têm captura de tela |
| P5 | Apresentação a partir de dados | "Uma apresentação de 8 slides sobre os resultados de P3, com um gráfico por slide de dados." | pequeno (não-código) | os 8 slides existem e cada número confere com o relatório de P3 |

## P6 — App realista (plus, roda na E8)

Os cinco projetos acima seguem como propostos. Um sexto entra além deles, para conferir o sistema
num projeto de porte profissional, construído a partir de uma etapa completa de concepção (mercado,
viabilidade, roteiro) antes de qualquer tarefa ser planejada.

| # | Projeto | Pedido | Tamanho | Pronto quando |
|---|---|---|---|---|
| P6 | App de agendamento para pequenos negócios | "Tenho um salão de beleza pequeno e quero que minhas clientes marquem horário sozinhas, pelo navegador ou pelo celular. Cada cliente entra com login, vê os horários livres de cada profissional, marca, remarca ou cancela, e recebe uma confirmação. Preciso de uma tela para cadastrar profissionais, serviços, preços e horário de funcionamento, e para ver a agenda do dia. O pagamento é feito na marcação, mas por enquanto pode ser simulado." | grande (web + celular) | login, marcação sem horário duplicado, as telas de cadastro e o pagamento simulado funcionam na web e no app do celular, com testes; publicar na loja e fazer o deploy ficam com o usuário |

**O que se mede no P6**, além dos 8 critérios de desempenho: aprovação na primeira tentativa,
número de replanejamentos, nota do revisor visual, taxa de sucesso dos clientes simulados, custo
por tarefa e tempo de relógio do pedido à entrega.
