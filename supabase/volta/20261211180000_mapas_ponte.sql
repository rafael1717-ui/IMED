-- VOLTA da migração mapas_ponte (ponte dos mapas; só se for preciso desfazer). Tem o mesmo nome da migração: se ela for
-- renomeada, renomeie esta também. Tira as duas funções (mapas_pedir e mapas_resposta) e as duas tabelas
-- (private.mapas_ponte e private.mapas_pedidos: só o ritmo e os números dos pedidos em aberto; nenhum dado de
-- paciente, de clínica ou de local se perde). Antes de desfazer: publicar de novo a função importar-clinicas sem a
-- ponte (a versão anterior), para ela não chamar uma função que não existe mais (se chamar, só volta a não achar a
-- cidade de um ponto novo, como antes). Testada no CI (banco.yml): desfeita, o banco fica igual ao da produção.
select set_config('lock_timeout', '5s', true), set_config('statement_timeout', '60s', true);

drop function if exists public.mapas_resposta(bigint);
drop function if exists public.mapas_pedir(text, jsonb, text);
drop table if exists private.mapas_pedidos;
drop table if exists private.mapas_ponte;
