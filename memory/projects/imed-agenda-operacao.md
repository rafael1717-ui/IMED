# iMed Agenda: roteiro de operação

> Fase 7 da arquitetura (`imed-agenda-arquitetura.md`, §14). Para quem cuida da agenda no dia a dia: a recepção da
> clínica e a equipe do IMED. Só descreve o que **já existe nas telas** (09/12/2026). Sem nenhum dado de paciente aqui.

## 1. Recepção da clínica (Área da clínica → aba Agenda)

### Começo do dia
1. Abra a visão **Hoje**. No alto, o bloco **"Precisa de atenção"** mostra, quando houver:
   - **agendamentos que já passaram da hora** sem registro de chegada ou de falta → marque "Chegou" ou "Não compareceu";
   - **reservas temporárias que vencem nos próximos 15 minutos** → só acompanhar (vencida, o horário volta a ficar livre sozinho);
   - **agendamentos para remarcar** → lista "Para remarcar" (abaixo);
   - **pedidos de agendamento sem resposta** → aba Pedidos.
2. Se aparecer o aviso **"Sem conexão com o IMED agora"**, a agenda pode estar desatualizada (a página tenta de novo
   sozinha): confira a internet e espere o aviso sumir antes de marcar qualquer coisa.

### Lista "Para remarcar"
Um agendamento entra nela quando deixa de caber na agenda. Os três motivos que a tela mostra:

| O que aparece | Por que aconteceu | O que fazer |
|---|---|---|
| **Horário bloqueado pela clínica** | Alguém bloqueou um horário que já tinha paciente e escolheu "bloquear mesmo assim" | Ligar para o paciente e **Remarcar**; se ele desistir, **Cancelar** |
| **O horário não cabe mais na configuração** | Mudaram horários de funcionamento, duração do exame, aparelho, ou foi lançado um feriado | **Remarcar**, **Cancelar** ou, se a clínica vai atender assim mesmo, **Manter este horário** |
| **Capacidade reduzida** | O aparelho ou a sala passou a atender menos gente ao mesmo tempo | **Remarcar** ou **Cancelar** |

- **Ver paciente** abre os dados para ligar (a abertura fica registrada).
- **Tirar da lista** só quando o paciente já foi remarcado ou avisado por outro caminho; pede confirmação.
- Sempre fale com o paciente **antes** de remarcar ou cancelar. O site ainda não avisa o paciente sozinho (os avisos
  são a fase 5.3, que espera aprovação).

### Bloquear horário (manutenção, folga, feriado local)
1. Aba Agenda → visão **Bloqueios**. A tela mostra **antes** quantos agendamentos seriam afetados.
2. Sem afetados: bloquear. Com afetados: prefira remarcar primeiro e bloquear depois. "Bloquear mesmo assim" manda os
   pacientes para a lista "Para remarcar".

### Antes de mudar a configuração
Toda mudança (horário de funcionamento, duração, aparelho) mostra quantos agendamentos futuros seriam afetados. Se o
número não for zero, combine com a recepção quem vai ligar para os pacientes antes de salvar.

### Erros comuns
- **"Esse horário acabou de ser ocupado. Escolha outro."**: outra pessoa (ou o paciente, pelo site) marcou antes. Escolha outro horário;
  nunca há dois pacientes no mesmo horário do mesmo aparelho.
- Aviso para **atualizar a agenda** ao salvar: outra pessoa mexeu no mesmo agendamento. A agenda é relida; confira a situação e repita.
- A falta foi marcada por engano: abra o agendamento e desfaça ("O paciente chegou atrasado" ou "A falta foi marcada por engano").

## 2. Equipe do IMED (Painel de gestão → "Agenda das clínicas")

A tela confere sozinha a cada 30 segundos. **Nenhum dado de paciente aparece aqui.**

### Rotina (uma vez por dia útil enquanto houver clínica com a agenda ativa)
1. **Clínicas**: olhar as colunas com selo amarelo.
   - *Conflitos abertos* maior que zero há mais de 1 dia útil → ligar para a clínica (passo 2).
   - *Fuso* ou *Feriados conferidos* com aviso → pedir à clínica para conferir na aba Agenda dela.
   - *Última atividade* parada há muitos dias numa clínica ativa → perguntar se ainda usam a agenda.
2. **Conflitos**: os mais antigos vêm primeiro. A central **não resolve**: quem resolve é a clínica (ou alguém do IMED
   com papel) na Área da clínica, lista "Para remarcar". O papel do IMED é cobrar e ajudar.
3. **Feriados**: o aviso no alto de "Clínicas" diz até que dia os feriados nacionais estão lançados. **Depois desse dia
   nenhuma clínica oferece horário.** Lançar os do ano seguinte assim que a portaria federal sair (fonte e conferência
   em `memory/context/feriados-nacionais.md`).
4. **Auditoria** (uma vez por semana): "Quem mexeu em quê" e "Leituras de dado de paciente". Sinal de alerta: uma conta
   com muito mais leituras que as outras, leituras fora do horário da clínica, ou leitura da equipe do IMED sem motivo.
   A conta aparece por um código de 8 caracteres, o mesmo da parte "Equipe do IMED".

### Lançar ou retirar um feriado nacional
A tela mostra antes quantas clínicas e agendamentos seriam afetados. Agendamento que cai num feriado lançado vira
conflito para a clínica resolver; retirar o feriado fecha esses conflitos sozinho ("feriado retirado, o horário voltou a
valer").

### Ver dado de paciente pela equipe do IMED
Só com a permissão própria e escolhendo um motivo (suporte pedido pela clínica, pedido do próprio paciente,
conferência ou auditoria, resolver um problema da agenda). Fica registrado e aparece na Auditoria.

## 3. Sinais de que algo técnico parou (para quem cuida do sistema)

| Sinal | O que conferir | O que fazer |
|---|---|---|
| Reserva temporária vencida continua segurando o horário | O trabalho automático `imed-agenda-manutencao` (roda a cada 30 s) | Ver as últimas execuções em `cron.job_run_details`; se parou, olhar o erro e avisar o responsável técnico. Não liberar horário na mão |
| O painel não atualiza sozinho | Aviso "Sem conexão com o IMED agora" na tela | O painel tem duas vias: o aviso em tempo real e a consulta periódica (15 s). Se as duas falham, é a conexão ou o Supabase fora do ar |
| A busca por cidade ou endereço dá erro | Actions → "Chaves do Supabase" (parte dos mapas) | O site tem reserva própria (`assets/js/geo-reserva.js`); detalhes em `memory/context/arquitetura.md` |
| Testes vermelhos no GitHub (Testes ou Banco) | A anotação do teste que falhou | Não publicar nada até ficar verde |
| Clínica diz que "sumiu" um agendamento | Histórico do agendamento (detalhe) e Auditoria | Nada é apagado: cancelado e remarcado ficam no histórico, com quem fez e quando |

## 4. O que nunca fazer
- **Mexer nas tabelas da agenda direto pelo banco.** Toda mudança passa pelas funções (elas conferem permissão, horário
  livre e registram). Correção por SQL só pelo responsável técnico, com a aprovação do dono; fica marcada no histórico
  como "Correção feita pela equipe técnica do IMED".
- **Consultar dado de paciente pelo banco** para "dar uma olhada". Use a tela, com motivo.
- **Publicar migração ou função** sem o "pode publicar" do dono, com ele na tela.
- **Ligar a venda online de uma clínica** sem a aprovação do dono (decisão 24) e sem a proteção contra robôs decidida (decisão 10).
- Prometer ao paciente aviso automático, preço ou horário que a tela não mostra.

## 5. Antes de ligar a clínica piloto (lista de conferência)
- [ ] Unidade com fuso confirmado e "feriados conferidos até" preenchido.
- [ ] Aparelhos, salas e profissionais cadastrados; cada exame com duração e grupo de recursos.
- [ ] "Conferência de horários livres" (aba Agenda → configuração) batendo com o que a clínica espera.
- [ ] Equipe convidada com o papel certo; pelo menos duas pessoas com papel de dono(a) ou gestor(a).
- [ ] Um agendamento de teste pelo balcão: marcar, remarcar, cancelar; um bloqueio sobre ele para ver a lista "Para remarcar".
- [ ] Recepção leu a seção 1 deste roteiro.
- [ ] Só então, com a aprovação do dono: ligar a venda online (horário direto para o paciente).

## 6. O que ainda falta para este roteiro ficar completo
- Avisos ao paciente (5.3) e integração com o sistema da clínica (6.1/6.2): quando entrarem, ganham seção própria
  (aviso que falhou; integração atrasada ou fora do ar).
- Pagamento online (5.4): fila "pagou depois de expirar".
- Telefones e horários de plantão da equipe: o dono define.
