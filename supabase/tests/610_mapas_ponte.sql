-- Ponte dos mapas (migração mapas_ponte): o importador pede ao banco, o banco pede ao Nominatim (pg_net) e a resposta
-- é lida uma vez e apagada.
--   A. estrutura: tabelas fechadas, uma linha de ritmo, só o servidor executa;
--   B. pedir: só o servidor; só os dois tipos; ponto arredondado a 3 casas, só no Brasil e no nível da cidade;
--      endereço do serviço fixo; um pedido a cada 1,1 s; teto por dia;
--   C. responder: só os pedidos da ponte; lida uma vez e apagada; erro do serviço vira código, sem detalhe.
-- NENHUM pedido sai de verdade: tudo roda numa transação desfeita no fim (o pg_net só envia depois do COMMIT) e as
-- respostas usadas aqui são escritas à mão.
begin;
select plan(31);

create function pg_temp.entrar(p_papel text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', case when p_papel = 'postgres' then '' else jsonb_build_object('role', p_papel)::text end, true);
  perform set_config('role', p_papel, true);
end $$;
create function pg_temp.servidor() returns void language sql as $$ select pg_temp.entrar('service_role') $$;
create function pg_temp.dono() returns void language sql as $$ select pg_temp.entrar('postgres') $$;
create function pg_temp.agente() returns text language sql immutable as $$ select 'IMED-teste/1.0 (+https://exemplo.test/; contato@exemplo.test)'::text $$;
-- deixa o próximo pedido sair já (o teste não espera 1,1 s de verdade)
create function pg_temp.liberar() returns void language sql as $$ update private.mapas_ponte set proximo = clock_timestamp() - interval '1 second' where id $$;
create temp table t_ids (nome text primary key, id bigint) on commit drop;
grant all on t_ids to service_role;

/* ===================== A. Estrutura ===================== */
select is((select count(*)::integer from private.mapas_ponte), 1, 'o ritmo é uma linha só');
select is(array(select r || ':' || t from unnest(array['anon', 'authenticated', 'service_role']) r, unnest(array['private.mapas_ponte', 'private.mapas_pedidos']) t
                where has_table_privilege(r, t, 'SELECT') or has_table_privilege(r, t, 'INSERT') or has_table_privilege(r, t, 'UPDATE') or has_table_privilege(r, t, 'DELETE') order by 1),
          '{}'::text[], 'ninguém da API lê nem escreve nas tabelas da ponte (nem o service_role: só as funções)');
select is(array(select c.relname::text from pg_class c where c.oid in ('private.mapas_ponte'::regclass, 'private.mapas_pedidos'::regclass)
                  and c.relrowsecurity and not exists (select 1 from pg_policy p where p.polrelid = c.oid) order by 1),
          array['mapas_pedidos', 'mapas_ponte'], 'RLS ligada e nenhuma policy nas duas');
select is(array(select p.proname || ':' || r from pg_proc p, unnest(array['anon', 'authenticated', 'service_role']) r
                where p.oid in ('public.mapas_pedir(text, jsonb, text)'::regprocedure, 'public.mapas_resposta(bigint)'::regprocedure)
                  and has_function_privilege(r, p.oid, 'EXECUTE') order by 1),
          array['mapas_pedir:service_role', 'mapas_resposta:service_role'], 'só o service_role executa as duas');
select is(array(select column_name::text from information_schema.columns where table_schema = 'private' and table_name = 'mapas_pedidos' order by ordinal_position),
          array['id', 'tipo', 'criado_em'], 'o pedido em aberto guarda só o número, o tipo e a hora (nem ponto nem endereço)');

/* ===================== B. Pedir ===================== */
-- quem não é o servidor não pede (por dentro também: a função confere de novo)
select pg_temp.dono();
select is(public.mapas_pedir('cidade_do_ponto', '{"lat": -23.5505, "lng": -46.6333}', pg_temp.agente()) ->> 'status', 'forbidden', 'sem o papel do servidor: recusado');
select is(public.mapas_resposta(1) ->> 'status', 'forbidden', 'ler a resposta sem o papel do servidor: recusado');

select pg_temp.servidor();
select is(public.mapas_pedir('outro', '{"q": "Rua A, 1"}', pg_temp.agente()), '{"status": "invalid", "field": "tipo"}'::jsonb, 'tipo que não existe: recusado');
select is(public.mapas_pedir('cidade_do_ponto', '{"lat": "-23.5", "lng": -46.6}', pg_temp.agente()), '{"status": "invalid", "field": "ponto"}'::jsonb, 'ponto que não é número: recusado');
select is(public.mapas_pedir('cidade_do_ponto', '{"lat": 48.8566, "lng": 2.3522}', pg_temp.agente()), '{"status": "invalid", "field": "ponto"}'::jsonb, 'ponto fora do Brasil: recusado');
select is(public.mapas_pedir('endereco', '{"q": "ab"}', pg_temp.agente()), '{"status": "invalid", "field": "q"}'::jsonb, 'endereço curto demais: recusado');
select is(public.mapas_pedir('endereco', jsonb_build_object('q', 'Rua A' || chr(10) || 'Host: outro'), pg_temp.agente()), '{"status": "invalid", "field": "q"}'::jsonb, 'endereço com quebra de linha: recusado');
select is(public.mapas_pedir('endereco', '{"q": "Rua A, 100, Campinas, SP"}', 'x' || chr(13) || chr(10) || 'Outro: 1'), '{"status": "invalid", "field": "agente"}'::jsonb, 'identificação com quebra de linha: recusada');
select is(public.mapas_pedir('endereco', '[1]', pg_temp.agente()), '{"status": "invalid", "field": "dados"}'::jsonb, 'dados que não são um objeto: recusados');
select pg_temp.dono();
select is((select pedidos from private.mapas_ponte), 0, 'pedido recusado não conta no dia');

-- a cidade de um ponto: arredonda a 3 casas, pede no nível da cidade, endereço fixo
select pg_temp.liberar();
select pg_temp.servidor();
insert into t_ids select 'ponto', (public.mapas_pedir('cidade_do_ponto', '{"lat": -23.5505199, "lng": -46.6333094}', pg_temp.agente()) ->> 'id')::bigint;
select pg_temp.dono();
select ok((select id from t_ids where nome = 'ponto') is not null, 'ponto válido: pedido aceito, com número');
select ok((select q.url ~ '^https://nominatim\.openstreetmap\.org/reverse\?' and q.url ~ '(\?|&)zoom=10(&|$)' and q.url ~ '(\?|&)lat=-23\.551(&|$)' and q.url ~ '(\?|&)lon=-46\.633(&|$)'
                  and q.method = 'GET' and q.headers ->> 'User-Agent' = pg_temp.agente()
           from net.http_request_queue q where q.id = (select id from t_ids where nome = 'ponto')),
          'o pedido vai ao Nominatim, no nível da cidade (zoom 10), com o ponto arredondado a 3 casas e a identificação');
select is((select count(*)::integer from net.http_request_queue q where q.id = (select id from t_ids where nome = 'ponto') and q.url ~ '(5505199|6333094)'), 0, 'o ponto exato não vai no pedido');
select is((select tipo || '|' || (select pedidos from private.mapas_ponte) from private.mapas_pedidos where id = (select id from t_ids where nome = 'ponto')), 'cidade_do_ponto|1', 'o pedido em aberto ficou anotado e contou 1 no dia');

-- o ritmo: o segundo pedido em seguida espera
select pg_temp.servidor();
select is(public.mapas_pedir('endereco', '{"q": "Rua A, 100, Campinas, SP"}', pg_temp.agente()) ->> 'status', 'busy', 'outro pedido em menos de 1,1 s: espera');
select ok((public.mapas_pedir('endereco', '{"q": "Rua A, 100, Campinas, SP"}', pg_temp.agente()) ->> 'retry_ms')::integer between 50 and 1100, 'e diz quanto falta (até 1,1 s)');

-- o endereço: só no Brasil, texto codificado pelo banco (o pg_net escreve o código em minúsculas: %c3%a9;
-- as duas formas valem o mesmo, por isso a comparação não olha maiúscula/minúscula)
select pg_temp.dono();
select pg_temp.liberar();
select pg_temp.servidor();
insert into t_ids select 'endereco', (public.mapas_pedir('endereco', '{"q": "Rua José Paulino, 1234, Centro, Campinas, SP"}', pg_temp.agente()) ->> 'id')::bigint;
select pg_temp.dono();
select ok((select q.url ~ '^https://nominatim\.openstreetmap\.org/search\?' and q.url ~ '(\?|&)countrycodes=br(&|$)' and q.url ~* '(\?|&)q=Rua(%20|\+)Jos%C3%A9(%20|\+)Paulino' and q.url !~ '[ \n]'
           from net.http_request_queue q where q.id = (select id from t_ids where nome = 'endereco')),
          'o endereço vai ao Nominatim, só no Brasil, com o texto codificado');

-- o teto do dia
update private.mapas_ponte set pedidos = 3000, proximo = clock_timestamp() - interval '1 second' where id;
select pg_temp.servidor();
select is(public.mapas_pedir('endereco', '{"q": "Rua A, 100, Campinas, SP"}', pg_temp.agente()) ->> 'status', 'limit', 'passou de 3.000 no dia: para até amanhã');
select pg_temp.dono();
update private.mapas_ponte set dia = dia - 1 where id;
select pg_temp.servidor();
select is(public.mapas_pedir('endereco', '{"q": "Rua A, 100, Campinas, SP"}', pg_temp.agente()) ->> 'status', 'pending', 'no dia seguinte a conta recomeça');
select pg_temp.dono();
select is((select pedidos from private.mapas_ponte), 1, 'e o contador do dia volta a 1');

/* ===================== C. Responder ===================== */
select pg_temp.servidor();
select is(public.mapas_resposta((select id from t_ids where nome = 'ponto')) ->> 'status', 'pending', 'resposta que ainda não chegou: aguardando');
select is(public.mapas_resposta(-1) ->> 'status', 'not_found', 'número que não é da ponte: não encontrado');
-- uma resposta de outro uso do pg_net (não pedida pela ponte) não sai por aqui
select pg_temp.dono();
insert into net._http_response (id, status_code, content_type, content, timed_out) values (-77, 200, 'application/json', '{"segredo": true}', false);
select pg_temp.servidor();
select is(public.mapas_resposta(-77) ->> 'status', 'not_found', 'resposta de outro pedido do banco: a ponte não enxerga');

-- chegou a resposta do ponto (escrita à mão): sai uma vez e é apagada
select pg_temp.dono();
insert into net._http_response (id, status_code, content_type, content, timed_out)
  select id, 200, 'application/json', '{"address": {"city": "São Paulo", "ISO3166-2-lvl4": "BR-SP"}}', false from t_ids where nome = 'ponto';
select pg_temp.servidor();
select is(public.mapas_resposta((select id from t_ids where nome = 'ponto')),
          '{"status": "ok", "tipo": "cidade_do_ponto", "body": {"address": {"city": "São Paulo", "ISO3166-2-lvl4": "BR-SP"}}}'::jsonb, 'a resposta sai inteira, com o tipo');
select pg_temp.dono();
select is((select count(*)::integer from net._http_response where id = (select id from t_ids where nome = 'ponto'))
          + (select count(*)::integer from private.mapas_pedidos where id = (select id from t_ids where nome = 'ponto')), 0, 'lida uma vez: a resposta e o pedido foram apagados');

-- o serviço recusou (403): vira código, sem o texto
insert into net._http_response (id, status_code, content_type, content, timed_out)
  select id, 403, 'text/html', '<html>Access blocked</html>', false from t_ids where nome = 'endereco';
select pg_temp.servidor();
select is(public.mapas_resposta((select id from t_ids where nome = 'endereco')), '{"status": "error", "reason": "http", "http": 403}'::jsonb, 'recusa do serviço: só o código, sem o texto');

select * from finish();
rollback;
