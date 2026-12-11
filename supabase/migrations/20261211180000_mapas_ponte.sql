-- Ponte dos mapas (rota gratuita do importador pelo banco), 11/12/2026. Decisão do dono em 11/12/2026: "Sim, rota
-- gratuita". Detalhes: memory/context/arquitetura.md ("Ponte dos mapas"). Volta: supabase/volta/<mesmo nome>.sql.
-- NOME PROVISÓRIO, AINDA NÃO APLICADA NA PRODUÇÃO (11/12/2026; ao aplicar, tire esta marca): só entra com a
-- aprovação do dono. Ao aplicar, siga os 5 passos de "Ao aplicar uma migração provisória na produção" do
-- .github/workflows/banco.yml (renomear esta e a volta com a versão que o conector gravar, tirar esta marca, tirar o
-- nome de PENDENTES_NA_PRODUCAO, renomear as outras provisórias para depois dela e trocar ULTIMA_NA_PRODUCAO).
--
-- Em linguagem simples: os dois serviços gratuitos de mapas (Photon e Nominatim, do OpenStreetMap) passaram a recusar
-- os servidores das funções do Supabase, e o importador ficou sem descobrir a cidade de um ponto novo e sem achar o
-- lugar de um endereço do cadastro oficial (CNES). O banco do IMED sai para a internet por outro endereço, que os
-- serviços aceitam (conferido em 11/12/2026). Esta migração cria uma "ponte": a função do importador pede ao banco, o
-- banco faz o pedido ao Nominatim (pela extensão pg_net, que o projeto já usa) e a função lê a resposta em seguida.
--   1. private.mapas_ponte           uma linha só: quando o próximo pedido pode sair e quantos saíram hoje;
--   2. private.mapas_pedidos         os pedidos em aberto (só o número e a hora; nunca o ponto nem o endereço);
--   3. mapas_pedir(tipo, dados, agente)   só o servidor. Dois tipos, e mais nenhum:
--        'cidade_do_ponto'  {lat, lng}: em que cidade fica o ponto. O banco ARREDONDA o ponto a 3 casas (~110 m) e
--                           pede a resposta no nível da CIDADE (zoom 10): a resposta não tem rua nem número;
--        'endereco'         {q}: o lugar de um endereço do cadastro oficial (dado público do CNES), só no Brasil.
--      O endereço do serviço é fixo aqui (https://nominatim.openstreetmap.org): quem chama não escolhe para onde o
--      banco liga. Um pedido a cada 1,1 s no máximo (a regra do serviço é 1 por segundo) e 3.000 por dia;
--   4. mapas_resposta(id)            só o servidor. Devolve a resposta e a APAGA do banco na mesma hora.
-- Privacidade: o ponto do paciente não é gravado em tabela nenhuma do IMED. O pedido fica na fila do pg_net só até
-- sair (frações de segundo) e a resposta (o nome da cidade) é apagada quando é lida; a que ninguém leu some sozinha
-- (o pg_net apaga depois de 6 horas). Nada aqui é chamado pelo site: só pela função importar-clinicas.
-- Só acrescenta. Pode rodar de novo sem erro e sem mudar nada. Enquanto a função importar-clinicas nova não for
-- publicada, ninguém chama a ponte e nada muda.
--
-- Conferir na produção depois de aplicar (só leitura; tem de dar true):
--   select to_regclass('private.mapas_ponte') is not null and to_regclass('private.mapas_pedidos') is not null
--      and (select count(*) from private.mapas_ponte) = 1
--      and has_function_privilege('service_role', 'public.mapas_pedir(text, jsonb, text)', 'EXECUTE')
--      and has_function_privilege('service_role', 'public.mapas_resposta(bigint)', 'EXECUTE')
--      and not has_function_privilege('anon', 'public.mapas_pedir(text, jsonb, text)', 'EXECUTE')
--      and not has_function_privilege('authenticated', 'public.mapas_pedir(text, jsonb, text)', 'EXECUTE')
--      and not has_function_privilege('anon', 'public.mapas_resposta(bigint)', 'EXECUTE')
--      and not has_function_privilege('authenticated', 'public.mapas_resposta(bigint)', 'EXECUTE');
select set_config('lock_timeout', '5s', true), set_config('statement_timeout', '60s', true);

-- 1. O ritmo: uma linha só.
create table if not exists private.mapas_ponte (
  id boolean primary key default true check (id),
  proximo timestamptz not null default now(),
  dia date not null default ((now() at time zone 'America/Sao_Paulo')::date),
  pedidos integer not null default 0 check (pedidos >= 0)
);
comment on table private.mapas_ponte is 'Ponte dos mapas: quando o próximo pedido ao Nominatim pode sair (1 a cada 1,1 s) e quantos saíram hoje (teto de 3.000). Uma linha só.';
insert into private.mapas_ponte (id) values (true) on conflict (id) do nothing;
alter table private.mapas_ponte enable row level security;
revoke all on table private.mapas_ponte from public, anon, authenticated, service_role;

-- 2. Os pedidos em aberto: só o número (o do pg_net), o tipo e a hora. Nunca o ponto nem o endereço.
create table if not exists private.mapas_pedidos (
  id bigint primary key,
  tipo text not null check (tipo in ('cidade_do_ponto', 'endereco')),
  criado_em timestamptz not null default now()
);
comment on table private.mapas_pedidos is 'Ponte dos mapas: pedidos ao Nominatim ainda sem resposta lida (número do pg_net, tipo e hora). Sem ponto, sem endereço. A linha some quando a resposta é lida ou depois de 1 hora.';
alter table private.mapas_pedidos enable row level security;
revoke all on table private.mapas_pedidos from public, anon, authenticated, service_role;

-- 3. Pedir. Só o servidor (a função importar-clinicas, com a chave secreta).
create or replace function public.mapas_pedir(p_tipo text, p_dados jsonb, p_agente text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lat numeric;
  v_lng numeric;
  v_q text;
  v_caminho text;
  v_params jsonb;
  v_estado private.mapas_ponte%rowtype;
  v_agora timestamptz := clock_timestamp();
  v_id bigint;
begin
  if coalesce(auth.role(), '') <> 'service_role' then return jsonb_build_object('status', 'forbidden'); end if;
  -- quem pede se identifica ao serviço (regra de uso do Nominatim): texto simples, sem quebra de linha
  if p_agente is null or p_agente !~ '^[\x20-\x7E]{8,200}$' then return jsonb_build_object('status', 'invalid', 'field', 'agente'); end if;
  if p_dados is null or jsonb_typeof(p_dados) <> 'object' then return jsonb_build_object('status', 'invalid', 'field', 'dados'); end if;

  if p_tipo = 'cidade_do_ponto' then
    if jsonb_typeof(p_dados -> 'lat') is distinct from 'number' or jsonb_typeof(p_dados -> 'lng') is distinct from 'number' then
      return jsonb_build_object('status', 'invalid', 'field', 'ponto');
    end if;
    -- arredonda a 3 casas (~110 m): o serviço nunca recebe daqui um ponto mais exato que isso
    v_lat := round((p_dados ->> 'lat')::numeric, 3);
    v_lng := round((p_dados ->> 'lng')::numeric, 3);
    -- só o Brasil (com as ilhas)
    if v_lat < -35 or v_lat > 6 or v_lng < -75 or v_lng > -28 then return jsonb_build_object('status', 'invalid', 'field', 'ponto'); end if;
    v_caminho := 'reverse';
    -- zoom 10 = resposta no nível da cidade (sem rua, sem número)
    v_params := jsonb_build_object('format', 'jsonv2', 'zoom', '10', 'addressdetails', '1', 'accept-language', 'pt-BR',
                                   'lat', v_lat::text, 'lon', v_lng::text);
  elsif p_tipo = 'endereco' then
    v_q := btrim(coalesce(p_dados ->> 'q', ''));
    if jsonb_typeof(p_dados -> 'q') is distinct from 'string' or length(v_q) < 3 or length(v_q) > 300 or v_q ~ '[\x01-\x1F\x7F]' then
      return jsonb_build_object('status', 'invalid', 'field', 'q');
    end if;
    v_caminho := 'search';
    v_params := jsonb_build_object('format', 'jsonv2', 'countrycodes', 'br', 'addressdetails', '1', 'limit', '5',
                                   'accept-language', 'pt-BR', 'q', v_q);
  else
    return jsonb_build_object('status', 'invalid', 'field', 'tipo');
  end if;

  -- o ritmo: um pedido de cada vez (a linha fica travada até o fim desta chamada)
  select * into v_estado from private.mapas_ponte where id for update;
  if not found then return jsonb_build_object('status', 'error'); end if;
  if v_estado.dia <> (v_agora at time zone 'America/Sao_Paulo')::date then
    v_estado.dia := (v_agora at time zone 'America/Sao_Paulo')::date;
    v_estado.pedidos := 0;
  end if;
  if v_estado.pedidos >= 3000 then return jsonb_build_object('status', 'limit'); end if;
  if v_agora < v_estado.proximo then
    return jsonb_build_object('status', 'busy', 'retry_ms', greatest(50, ceil(extract(epoch from (v_estado.proximo - v_agora)) * 1000)::integer));
  end if;
  update private.mapas_ponte set proximo = v_agora + interval '1100 milliseconds', dia = v_estado.dia, pedidos = v_estado.pedidos + 1 where id;

  -- pedidos que ninguém veio ler (a função caiu no meio): somem depois de 1 hora, com a resposta deles
  delete from net._http_response r using private.mapas_pedidos p where p.criado_em < v_agora - interval '1 hour' and r.id = p.id;
  delete from private.mapas_pedidos where criado_em < v_agora - interval '1 hour';

  -- o endereço do serviço é fixo: quem chama não escolhe para onde o banco liga
  v_id := net.http_get(
    url := 'https://nominatim.openstreetmap.org/' || v_caminho,
    params := v_params,
    headers := jsonb_build_object('User-Agent', p_agente, 'Accept', 'application/json'),
    timeout_milliseconds := 8000
  );
  insert into private.mapas_pedidos (id, tipo, criado_em) values (v_id, p_tipo, v_agora);
  return jsonb_build_object('status', 'pending', 'id', v_id);
end $$;
comment on function public.mapas_pedir(text, jsonb, text) is 'Ponte dos mapas (só o servidor): pede ao Nominatim a cidade de um ponto (arredondado a ~110 m, resposta no nível da cidade) ou o lugar de um endereço do cadastro oficial. Endereço do serviço fixo; 1 pedido a cada 1,1 s; 3.000 por dia. Devolve o número do pedido.';
revoke all on function public.mapas_pedir(text, jsonb, text) from public, anon, authenticated;
grant execute on function public.mapas_pedir(text, jsonb, text) to service_role;

-- 4. Ler a resposta (e apagá-la). Só o servidor.
create or replace function public.mapas_resposta(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pedido private.mapas_pedidos%rowtype;
  v_r record;
  v_corpo jsonb;
begin
  if coalesce(auth.role(), '') <> 'service_role' then return jsonb_build_object('status', 'forbidden'); end if;
  -- só os pedidos feitos pela ponte: nenhuma outra resposta guardada pelo pg_net sai por aqui
  select * into v_pedido from private.mapas_pedidos where id = p_id for update;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  select r.status_code, r.content, r.timed_out, r.error_msg into v_r from net._http_response r where r.id = p_id;
  if not found then
    if v_pedido.criado_em < clock_timestamp() - interval '30 seconds' then
      delete from private.mapas_pedidos where id = p_id;
      return jsonb_build_object('status', 'error', 'reason', 'no_answer');
    end if;
    return jsonb_build_object('status', 'pending');
  end if;
  -- lida uma vez, apagada na hora
  delete from net._http_response where id = p_id;
  delete from private.mapas_pedidos where id = p_id;
  if coalesce(v_r.timed_out, false) or v_r.status_code is null then return jsonb_build_object('status', 'error', 'reason', 'no_answer'); end if;
  if v_r.status_code <> 200 then return jsonb_build_object('status', 'error', 'reason', 'http', 'http', v_r.status_code); end if;
  begin
    v_corpo := v_r.content::jsonb;
  exception when others then
    return jsonb_build_object('status', 'error', 'reason', 'body');
  end;
  return jsonb_build_object('status', 'ok', 'tipo', v_pedido.tipo, 'body', v_corpo);
end $$;
comment on function public.mapas_resposta(bigint) is 'Ponte dos mapas (só o servidor): devolve a resposta de um pedido feito por mapas_pedir e a apaga do banco na mesma hora. Só enxerga os pedidos da ponte.';
revoke all on function public.mapas_resposta(bigint) from public, anon, authenticated;
grant execute on function public.mapas_resposta(bigint) to service_role;
