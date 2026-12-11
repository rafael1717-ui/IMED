# iMed Agenda: pacote LGPD para o advogado (rascunho técnico)

> Fase 7 da arquitetura (`imed-agenda-arquitetura.md`, §12 e §14). **Não é parecer jurídico.** É o levantamento técnico
> do que o sistema faz hoje (09/12/2026), para o advogado conferir, corrigir e transformar nos documentos oficiais
> (RIPD, contrato com as clínicas, termos e política de privacidade). Tudo o que é escolha jurídica está marcado como
> **proposta**. Só trata da agenda (marcação de exames e consultas em clínicas); teleconsulta e prontuário têm
> documento próprio (`imed-workspace-arquitetura.md`). Nenhum dado real de paciente foi usado para escrever isto.

## 1. O que a agenda faz, em poucas linhas
O paciente escolhe um exame numa clínica e pede ou marca um horário. A clínica vê o agendamento no painel dela,
confirma a chegada, remarca ou cancela. A equipe do IMED acompanha só números e problemas (sem dado de paciente), e só
abre o dado de um paciente escolhendo um motivo, que fica registrado.

Situação hoje: a agenda está no ar, mas **nenhuma clínica está com a marcação direta ligada**. Pagamento online, avisos
automáticos ao paciente e integração com o sistema da clínica **ainda não estão no ar**.

## 2. Inventário dos dados (o que é guardado, para quê, quem vê)

| Dado | De quem | Para quê | Quem vê | Onde fica |
|---|---|---|---|---|
| Nome, celular, e-mail (opcional) | Paciente | A clínica identificar e falar com o paciente | Recepção, gestor e dono da clínica; o profissional vê só os dele, sem telefone; o financeiro não vê nome | Banco do IMED (Supabase, São Paulo) |
| "É para outra pessoa": nome, parentesco, se é menor, quem autoriza | Paciente e familiar | Saber quem fará o exame | Os mesmos acima | Idem |
| Exame, clínica, dia e hora, situação (confirmado, presente, faltou, cancelado…) | Paciente | Marcar e atender | Equipe da clínica conforme o papel | Idem |
| Observação curta do pedido / nota da recepção | Paciente | Recado prático (a tela avisa: "não escreva dados de saúde") | Equipe da clínica com acesso ao paciente | Idem; apagável |
| Aceite do termo (sim/não, data) | Paciente | Prova do consentimento/ciência | Sistema | Idem |
| Código de acompanhamento do pedido | Paciente | O paciente ver e cancelar o próprio pedido sem conta | Só quem tem o código (guardado em forma embaralhada, "hash") | Idem |
| Conta (e-mail, senha embaralhada) | Paciente com conta, equipe da clínica, equipe do IMED | Entrar no site | Só a própria pessoa | Supabase Auth |
| Histórico do agendamento (quem mudou a situação, quando, por qual caminho) | Paciente e equipe | Rastrear e resolver reclamação | Equipe da clínica com permissão; equipe do IMED só em números | Banco; só códigos, sem texto livre |
| Registro de leitura (quem abriu dado de paciente, quantas vezes por dia, com que motivo) | Equipe da clínica e do IMED | Fiscalizar acesso | Dono/gestor da clínica; auditoria do IMED (sem dizer qual paciente) | Banco |
| Contadores contra abuso (por aparelho e por telefone, embaralhados) | Quem usa o site | Impedir marcações em massa | Ninguém (só o sistema) | Banco; nunca telefone, e-mail ou IP em claro |
| Localização aproximada (arredondada a cerca de 110 m) | Quem busca "perto de mim" | Mostrar clínicas próximas | Ninguém: **não é gravada** | Só na memória, durante a busca |

**Dado sensível (art. 5º, II, e art. 11 da LGPD):** o nome do exame junto com o nome da pessoa revela informação de
saúde. O sistema trata todo agendamento como dado sensível.

**O que o sistema não guarda na agenda:** CPF, documento, convênio/carteirinha, laudo, resultado, diagnóstico, cartão.

## 3. Papéis no tratamento (**proposta para o advogado**)
- Agendamento feito pelo **paciente no site do IMED**: IMED e clínica como controladores independentes, cada um na sua
  finalidade (IMED: intermediar a marcação; clínica: atender).
- Agendamento lançado pela **clínica** (telefone ou balcão): a clínica é controladora e o IMED é operador → precisa de
  contrato (seção 6).
- Suboperadores hoje: **Supabase** (banco, entrada e funções; região de São Paulo) e **GitHub Pages** (só as páginas, sem
  dado pessoal). Previstos e ainda desligados: serviço de e-mail, WhatsApp e meio de pagamento.
- Serviços de mapa (OpenStreetMap/Nominatim, Photon, OpenFreeMap): recebem o texto da busca ou a posição arredondada,
  nunca dado de agendamento. Constam na política de privacidade.

## 4. Base legal (**proposta para o advogado conferir**)
| Tratamento | Base proposta |
|---|---|
| Marcar e atender (dado comum) | Execução de contrato a pedido do titular (art. 7º, V) |
| Dado de saúde do agendamento | Consentimento específico e destacado (art. 11, I) na hora de marcar; ou tutela da saúde (art. 11, II, "f") quando a clínica é a controladora — **decidir** |
| Histórico, auditoria e registro de leitura | Obrigação legal/regulatória e exercício regular de direitos (art. 7º, II e VI; art. 11, II, "a" e "d") |
| Contadores contra abuso | Legítimo interesse/prevenção à fraude (art. 7º, IX; art. 11, II, "g") — **conferir** |
| Menor de idade | Consentimento de um dos pais ou responsável (art. 14); a tela já pede quem autoriza |

## 5. Rascunho do RIPD (relatório de impacto)

### 5.1 Necessidade e proporcionalidade
- Pede-se só o mínimo para a clínica atender: nome, celular e o exame. E-mail é opcional.
- A grade do painel mostra nome abreviado ("Maria S."); o telefone só aparece ao abrir o detalhe, e a abertura é contada.
- Não existe reserva sem agendamento real por trás; reserva que expira perde os dados pessoais em 7 dias.

### 5.2 Riscos e o que já existe contra cada um
| Risco | O que já existe no sistema | O que falta |
|---|---|---|
| Funcionário da clínica ver o que não precisa | Papéis (dono, gestor, recepção, profissional, financeiro) com permissões diferentes; o financeiro não vê nomes; o profissional só os próprios pacientes | Fechar a leitura direta antiga ("4.2, parte 2", aguardando o dono) |
| Equipe do IMED ver dado de paciente sem motivo | Telas do IMED só com números; abrir um paciente exige permissão e motivo, e fica registrado | Decidir quem da equipe recebe papel (decisão 21) |
| Uma clínica ver paciente de outra | Toda função confere o vínculo da pessoa com a clínica do registro; tabelas da agenda fora do acesso direto | — |
| Vazamento por conta roubada | E-mail confirmado; convite preso à conta que aceitou; membro removido perde o acesso na chamada seguinte | Saída por inatividade e "sair de todos os aparelhos" (previstas, ainda não feitas); verificação em duas etapas para dono/gestor (decisão 17); proteção contra senha vazada (pendência no Supabase) |
| Robô marcando em massa / coleta de horários | Limites por aparelho e por telefone; pedido repetido não duplica | Turnstile antes de vender online (decisão 10) |
| Alteração ou sumiço de registro | Nada é apagado: cancelado e remarcado ficam no histórico; histórico e auditoria só aceitam acréscimo | Cópia de segurança diária (plano Pro do Supabase, tem custo — decisão 9) |
| Dado de saúde em texto livre | Campos fechados; nota curta apagável com aviso para não escrever dado de saúde | — |
| Dado pessoal em registros técnicos | Funções do servidor não registram nome, telefone nem código; dado pessoal nunca vai na URL | — |
| Segredo exposto | Chaves secretas só no servidor; chaves de integração guardadas só embaralhadas | Trocar para as chaves novas do Supabase (pronto no código; prazo 31/12/2026) |
| Dois pacientes no mesmo horário (erro que gera exposição e transtorno) | Trava no próprio banco; testado a cada envio com centenas de tentativas simultâneas | — |
| Incidente sem resposta organizada | Roteiro de operação (`imed-agenda-operacao.md`) | Plano de resposta a incidente com prazos da ANPD (3 dias úteis) e contatos — **escrever com o advogado** |
| Transferência internacional | Banco em São Paulo | Conferir os contratos do Supabase e dos futuros serviços de e-mail/WhatsApp |

### 5.3 Direitos do titular: como o sistema atende hoje
- **Ver e cancelar o próprio agendamento:** pelo código de acompanhamento ou pela conta.
- **Corrigir dados / apagar / portabilidade / revogar consentimento:** hoje por pedido em "Fale com o IMED"
  (`contato.html`); **falta** um procedimento interno escrito (quem responde, em quanto tempo, como confere a identidade).
- **Saber quem acessou:** o registro de leitura existe; **decidir** se e como é informado ao titular.

## 6. Contrato IMED × clínica: pontos mínimos (**para o advogado redigir**)
1. Objeto e papéis (controladora/operador ou controladores independentes, conforme a origem do agendamento).
2. Instruções: o IMED só trata os dados para a agenda; não usa para publicidade nem repassa.
3. Sigilo de todos os que acessam; a clínica responde pelos papéis que ela mesma distribui à equipe.
4. Segurança: as medidas da seção 5.2 como anexo técnico.
5. Suboperadores: lista (seção 3) e aviso prévio de mudança.
6. Incidente: aviso mútuo em prazo curto, compatível com os 3 dias úteis da Res. CD/ANPD 15/2024.
7. Pedidos de titulares: quem responde o quê e em quanto tempo.
8. Fim do contrato: devolução ou eliminação dos dados e prazo; o que o IMED guarda por obrigação legal.
9. Modalidade "manual" (a clínica mantém agenda própria e promete atualizar a do IMED): compromisso de manter os
   horários em dia e responsabilidade por conflito de horário.
10. Venda online: quem responde por cancelamento, falta e (quando houver) reembolso.

## 7. Prazos de guarda (**proposta; só o primeiro e o último já estão funcionando**)
| Dado | Prazo proposto | Situação |
|---|---|---|
| Reserva expirada | apagar nome, telefone, e-mail, observação e vínculo com a conta em 7 dias | **Funcionando** (automático) |
| Dado pessoal do agendamento | tornar anônimo 5 anos depois do atendimento (CDC, art. 27) | Proposto; não implementado |
| Histórico e auditoria (só códigos) | 5 anos | Proposto; hoje não há apagamento |
| Registro de leitura | 1 ano | Proposto; hoje não há apagamento |
| Contadores contra abuso | 48 horas | Proposto — **conferir com o Marco Civil (item 8)** |
| Notas livres | apagáveis a qualquer momento; no máximo 1 ano | Apagar à mão funciona; prazo máximo não implementado |
| Avisos, eventos de integração, pagamentos | 90 dias / 90 dias / 5 anos | Só quando essas partes entrarem |
| Registro técnico das tarefas automáticas | 7 dias | **Funcionando** |

## 8. Perguntas para o advogado
1. **Marco Civil, art. 15** (guardar registros de acesso a aplicações por 6 meses): o IMED hoje **não grava IP** (a
   busca de clínicas usa o IP só na memória, por cerca de 1 minuto, para limitar abuso; a agenda não usa). É preciso
   guardar? Se sim, onde, por quanto tempo e com que acesso?
2. **Encarregado (DPO):** a dispensa para pequeno porte (Res. CD/ANPD 2/2022) vale com dado de saúde em escala? Quem será?
3. Base legal do dado de saúde quando o paciente marca pelo site: consentimento ou tutela da saúde?
4. Controladores independentes × controladoria conjunta com a clínica: qual descreve melhor o caso?
5. Os prazos da seção 7 estão adequados (CDC, CFM, fisco)? O agendamento tem prazo próprio diferente do prontuário?
6. O texto do aceite na hora de marcar é suficiente como consentimento "específico e destacado"?
7. Menor de idade: o que a tela pede hoje basta?
8. Divulgar ao paciente quem acessou os dados dele: obrigação ou boa prática?
9. Termos e política de privacidade precisam mudar antes de ligar a marcação direta, os avisos e o pagamento?
10. O IMED "não é plano de saúde nem cartão de desconto" (já está nos Termos): há mais algum aviso regulatório para a
    intermediação de agendamento?

## 9. O que o dono precisa trazer
Razão social e CNPJ do IMED; quem é o encarregado; contrato-modelo com as clínicas revisado; decisão sobre cópia de
segurança paga (plano Pro), verificação em duas etapas e Turnstile.
