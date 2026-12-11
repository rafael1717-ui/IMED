-- Integração com o sistema da clínica (iMed Agenda, fase 6.1a; arquitetura §8, §12 e §13, teste 10):
--   - estrutura e permissões: tabelas fechadas, a porta da API só para o servidor, o painel só para quem está logado;
--   - criar a integração: a chave aparece UMA vez e o banco guarda só o prefixo e o SHA-256 do segredo;
--   - chave errada, prefixo desconhecido e revogada dão a MESMA resposta e nada é gravado; pausada, "forbidden";
--   - escopos, ação desconhecida, ação da 6.1b (not_implemented), limite por minuto;
--   - troca da chave sem parada (as duas valem; depois só a nova);
--   - foto de ocupação: caminho feliz, sequência (foto velha recusada), repetição com a mesma chave, colisão com
--     agendamento do iMed (vira conflito, o resto entra, o agendamento fica intacto), o que sumiu é liberado e vira
--     lápide, a lápide que volta ocupa de novo sem duplicar, o que mudou de horário é movido;
--   - o paciente não consegue marcar em horário espelhado (agenda_book → slot_taken);
--   - bloqueios pela API (mesmo caminho do painel; nunca por cima de agendamento) e a remoção;
--   - quem manda no recurso: só sem agendamento por vir; a volta ao iMed transforma o espelhado em "só ocupar";
--   - isolamento entre clínicas; trilha com actor_kind 'integracao'; retenção de 90 dias.
-- Nenhum dado de paciente passa pela API nem fica nas tabelas da integração.
-- Tudo é desfeito no fim (rollback). E-mails no domínio reservado .test.
begin;
select plan(134);
delete from agenda.holidays where scope = 'nacional';  -- sem os da migração feriados_nacionais: o teste lança os dele (dias relativos a hoje)

create function pg_temp.entrar(p_papel text, p_usuario uuid default null, p_email text default null)
returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    case when p_papel = 'postgres' then ''
         else jsonb_strip_nulls(jsonb_build_object(
                'role', p_papel, 'sub', p_usuario, 'email', p_email,
                'aud', case when p_usuario is not null then 'authenticated' end,
                'amr', case when p_usuario is not null then '[{"method": "otp", "timestamp": 1}]'::jsonb end))::text
    end, true);
  perform set_config('role', p_papel, true);
end $$;
create function pg_temp.dona() returns void language sql as $$
  select pg_temp.entrar('authenticated', 'a6000000-0000-4000-8000-000000000001', 'dona.integracao@exemplo.test') $$;
create function pg_temp.recepcao() returns void language sql as $$
  select pg_temp.entrar('authenticated', 'a6000000-0000-4000-8000-000000000002', 'recepcao.integracao@exemplo.test') $$;
create function pg_temp.outra() returns void language sql as $$
  select pg_temp.entrar('authenticated', 'a6000000-0000-4000-8000-000000000003', 'outra.integracao@exemplo.test') $$;
create function pg_temp.dia() returns date language sql stable as $$
  select (now() at time zone 'America/Sao_Paulo')::date + 30 $$;
create function pg_temp.t(p_hhmm text) returns timestamptz language sql stable as $$
  select (pg_temp.dia() + p_hhmm::time) at time zone 'America/Sao_Paulo' $$;
-- a hora como a API recebe: ISO 8601 com fuso (aqui, em UTC)
create function pg_temp.iso(p_hhmm text) returns text language sql stable as $$
  select to_char(pg_temp.t(p_hhmm) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') $$;
create function pg_temp.id(p text) returns uuid language sql stable as $$ select current_setting('teste.' || p)::uuid $$;
create function pg_temp.u(p_n integer) returns text language sql immutable as $$
  select '60000000-0000-4000-8000-' || lpad(p_n::text, 12, '0') $$;
create function pg_temp.horas(p_proc text) returns text[] language sql stable as $$
  select coalesce(array_agg(to_char(s.slot_start at time zone 'America/Sao_Paulo', 'HH24:MI') order by s.slot_start), '{}')
  from private.agenda_free_starts('c6000000-0000-4000-8000-000000000001', pg_temp.id(p_proc), pg_temp.dia(), pg_temp.dia(), now()) s $$;
create function pg_temp.proc(p_clinica text, p_nome text, p_recurso uuid) returns jsonb language sql as $$
  select public.agenda_procedure_save(p_clinica::uuid, jsonb_build_object(
    'exam_code', 'rm', 'name', p_nome, 'duration_min', 30, 'step_min', 30,
    'requirements', jsonb_build_array(jsonb_build_object('resource_kind', 'equipamento',
      'options', jsonb_build_array(jsonb_build_object('resource_id', p_recurso)))))) $$;
-- guarda o prefixo, o segredo e o resumo (SHA-256) de uma chave "imed_<amb>_<prefixo>_<segredo>"
create function pg_temp.guardar(p_k text, p_chave text) returns void language plpgsql as $$
begin
  perform set_config('teste.' || p_k || '_p', split_part(p_chave, '_', 3), true),
          set_config('teste.' || p_k || '_s', split_part(p_chave, '_', 4), true),
          set_config('teste.' || p_k || '_h', encode(extensions.digest(split_part(p_chave, '_', 4), 'sha256'), 'hex'), true);
end $$;
-- a chamada como a Edge Function faz: papel service_role, prefixo e resumo do segredo
create function pg_temp.api(p_k text, p_acao text, p_corpo jsonb default '{}', p_idem text default null)
returns jsonb language plpgsql as $$
declare
  v jsonb;
begin
  perform pg_temp.entrar('service_role');
  v := public.agenda_api_call(current_setting('teste.' || p_k || '_p'), current_setting('teste.' || p_k || '_h'), p_acao, p_corpo, p_idem);
  perform pg_temp.entrar('postgres');
  return v;
end $$;
-- a foto de um recurso no dia do teste: trios "id externo", "HH:MM início", "HH:MM fim"
create function pg_temp.foto(p_recurso text, p_seq bigint, variadic p text[] default '{}') returns jsonb language sql stable as $$
  select jsonb_build_object('resource_id', pg_temp.id(p_recurso), 'seq', p_seq, 'from', pg_temp.iso('06:00'), 'to', pg_temp.iso('20:00'),
    'busy', coalesce((select jsonb_agg(jsonb_build_object('external_id', p[i], 'starts_at', pg_temp.iso(p[i + 1]),
                                                          'ends_at', pg_temp.iso(p[i + 2])) order by i)
                      from generate_series(1, cardinality(p), 3) i), '[]'::jsonb)) $$;
create function pg_temp.espelhados(p_recurso text) returns text[] language sql stable as $$
  select coalesce(array_agg(e.external_id || ' ' || to_char(lower(o.during) at time zone 'America/Sao_Paulo', 'HH24:MI')
                            || '-' || to_char(upper(o.during) at time zone 'America/Sao_Paulo', 'HH24:MI') order by lower(o.during)), '{}')
  from agenda.occupancy o join agenda.external_refs e on e.id = o.external_ref_id
  where o.resource_id = pg_temp.id(p_recurso) and o.active $$;
create function pg_temp.chamadas(p_k text) returns integer language sql stable as $$
  select coalesce(sum(c.n), 0)::integer from agenda.rate_counters c where c.key = 'agenda_api:' || current_setting('teste.' || p_k) $$;
create function pg_temp.marcar(p_n integer, p_proc text, p_hhmm text) returns jsonb language sql as $$
  select public.agenda_book('c6000000-0000-4000-8000-000000000001',
           jsonb_build_array(jsonb_build_object('procedure_id', pg_temp.id(p_proc), 'starts_at', pg_temp.t(p_hhmm))),
           jsonb_build_object('name', 'Paciente ' || p_n, 'phone', '1199999' || lpad(p_n::text, 4, '0'), 'consent', true),
           ('b6000000-0000-4000-8000-' || lpad(p_n::text, 12, '0'))::uuid, 'codigo-secreto-' || lpad(p_n::text, 4, '0')) $$;

/* ===================== Dados ===================== */
insert into auth.users (instance_id, id, aud, role, email, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
select '00000000-0000-0000-0000-000000000000', u.id, 'authenticated', 'authenticated', u.email, now(),
       '{"provider": "email", "providers": ["email"]}', '{}', now(), now()
from (values ('a6000000-0000-4000-8000-000000000001'::uuid, 'dona.integracao@exemplo.test'),
             ('a6000000-0000-4000-8000-000000000002'::uuid, 'recepcao.integracao@exemplo.test'),
             ('a6000000-0000-4000-8000-000000000003'::uuid, 'outra.integracao@exemplo.test')) u (id, email);
insert into public.clinics (id, name, kind, address_line, city, state, location, status, accepts_online_booking, is_demo)
select c.id, c.nome, 'imagem', 'Rua da Integração, ' || c.n, 'São Paulo', 'SP',
       extensions.st_setsrid(extensions.st_makepoint(-46.63, -23.55), 4326)::extensions.geography, 'published', true, false
from (values ('c6000000-0000-4000-8000-000000000001'::uuid, 'Clínica da Integração', 1),
             ('c6000000-0000-4000-8000-000000000002'::uuid, 'Outra Clínica da Integração', 2)) c (id, nome, n);
insert into public.clinic_members (clinic_id, user_id, role) values
  ('c6000000-0000-4000-8000-000000000001', 'a6000000-0000-4000-8000-000000000001', 'owner'),
  ('c6000000-0000-4000-8000-000000000001', 'a6000000-0000-4000-8000-000000000002', 'reception'),
  ('c6000000-0000-4000-8000-000000000002', 'a6000000-0000-4000-8000-000000000003', 'owner');
insert into agenda.holidays (scope, day, name, source)
values ('nacional', make_date(extract(year from pg_temp.dia())::integer + 1, 1, 1), 'Confraternização Universal', 'Lei 662/1949');

select pg_temp.dona();
select public.agenda_unit_save('c6000000-0000-4000-8000-000000000001',
         jsonb_build_object('holidays_checked_until', pg_temp.dia() + 200, 'min_notice_min', 0));
select set_config('teste.rm1', public.agenda_resource_save('c6000000-0000-4000-8000-000000000001', '{"kind": "equipamento", "name": "RM-1"}') ->> 'id', true);
select set_config('teste.rm2', public.agenda_resource_save('c6000000-0000-4000-8000-000000000001', '{"kind": "equipamento", "name": "RM-2"}') ->> 'id', true);
select set_config('teste.sala', public.agenda_resource_save('c6000000-0000-4000-8000-000000000001', '{"kind": "sala", "name": "Coleta", "capacity": 2}') ->> 'id', true);
select set_config('teste.pa', pg_temp.proc('c6000000-0000-4000-8000-000000000001', 'Ressonância na RM-1', pg_temp.id('rm1')) ->> 'id', true);
select set_config('teste.pb', pg_temp.proc('c6000000-0000-4000-8000-000000000001', 'Ressonância na RM-2', pg_temp.id('rm2')) ->> 'id', true);
select public.agenda_rules_set('c6000000-0000-4000-8000-000000000001', null,
         jsonb_build_array(jsonb_build_object('weekday', extract(dow from pg_temp.dia())::integer, 'start', '08:00', 'end', '12:00')));
select pg_temp.outra();
select public.agenda_unit_save('c6000000-0000-4000-8000-000000000002',
         jsonb_build_object('holidays_checked_until', pg_temp.dia() + 200, 'min_notice_min', 0));
select set_config('teste.rmx', public.agenda_resource_save('c6000000-0000-4000-8000-000000000002', '{"kind": "equipamento", "name": "RM-X"}') ->> 'id', true);
select pg_temp.entrar('postgres');
select set_config('imed.origin', 'sql', true), set_config('imed.reason', 'teste_integracao', true);
update public.clinics set agenda_mode = 'nativa', timezone_confirmed_at = now(), agenda_online_since = now()
where id = 'c6000000-0000-4000-8000-000000000001';
select set_config('imed.origin', '', true), set_config('imed.reason', '', true);
select is(pg_temp.horas('pa'), array['08:00', '08:30', '09:00', '09:30', '10:00', '10:30', '11:00', '11:30'],
          'antes: 8 horários na RM-1 (08:00 a 11:30)');

/* ===================== Estrutura e permissões ===================== */
select is((select count(*)::integer from pg_class c
           where c.relnamespace = 'agenda'::regnamespace and c.relkind = 'r' and c.relrowsecurity
             and c.relname in ('integrations', 'external_refs', 'sync_events', 'snapshot_seq')
             and not exists (select 1 from pg_policy p where p.polrelid = c.oid)
             and not exists (select 1 from unnest(array['anon', 'authenticated', 'service_role']) r
                             where has_table_privilege(r, c.oid, 'SELECT, INSERT, UPDATE, DELETE'))), 4,
          'as 4 tabelas da integração: RLS ligada, sem policy e sem permissão para anon, authenticated e service_role');
select ok(has_function_privilege('service_role', 'public.agenda_api_call(text,text,text,jsonb,text)', 'EXECUTE')
          and not has_function_privilege('authenticated', 'public.agenda_api_call(text,text,text,jsonb,text)', 'EXECUTE')
          and not has_function_privilege('anon', 'public.agenda_api_call(text,text,text,jsonb,text)', 'EXECUTE'),
          'agenda_api_call: só o servidor (service_role) executa');
select is(array(select p.proname::text from pg_proc p
                where p.pronamespace = 'public'::regnamespace
                  and p.proname in ('agenda_integration_list', 'agenda_integration_create', 'agenda_integration_rotate',
                                    'agenda_integration_rotate_finish', 'agenda_integration_set_status', 'agenda_resource_authority_set')
                  and (has_function_privilege('anon', p.oid, 'EXECUTE') or not has_function_privilege('authenticated', p.oid, 'EXECUTE')
                       or not p.prosecdef)
                order by 1), '{}'::text[], 'as 6 funções do painel: só quem está logado, todas SECURITY DEFINER');
select is(array(select p.proname::text from pg_proc p
                where p.pronamespace = 'private'::regnamespace
                  and (p.proname like 'agenda\_api\_%' or p.proname like 'agenda\_integration\_%' or p.proname = 'agenda_sync_retencao')
                  and (has_function_privilege('anon', p.oid, 'EXECUTE') or has_function_privilege('authenticated', p.oid, 'EXECUTE')
                       or has_function_privilege('service_role', p.oid, 'EXECUTE'))
                order by 1), '{}'::text[], 'as funções private da integração: ninguém da API executa');
select is((select count(*)::integer from agenda.resources r
           where r.clinic_id = 'c6000000-0000-4000-8000-000000000001' and r.authority = 'imed' and r.integration_id is null), 3,
          'todo recurso começa com o iMed mandando no horário');
select pg_temp.entrar('anon');
select throws_ok($$select public.agenda_integration_list('c6000000-0000-4000-8000-000000000001')$$, '42501', null,
                 'visitante não executa a lista de integrações');
select throws_ok($$select public.agenda_api_call('00000000', repeat('0', 64), 'status', '{}', null)$$, '42501', null,
                 'visitante não executa a porta da API');
select pg_temp.dona();
select throws_ok($$select public.agenda_api_call('00000000', repeat('0', 64), 'status', '{}', null)$$, '42501', null,
                 'nem a dona da clínica executa a porta da API');
select pg_temp.entrar('postgres');
select is(public.agenda_api_call('00000000', repeat('0', 64), 'status', '{}', null), '{"status": "forbidden"}'::jsonb,
          'por dentro, a função recusa quem não é service_role (aqui, o SQL direto)');

/* ===================== Criar a integração ===================== */
select pg_temp.recepcao();
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sistema X', 'producao', array['status:ler']) ->> 'status',
          'forbidden', 'a recepção não cria integração (só a dona)');
select is(public.agenda_integration_list('c6000000-0000-4000-8000-000000000001') ->> 'status', 'forbidden', 'nem vê a lista');
select pg_temp.outra();
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sistema X', 'producao', array['status:ler']) ->> 'status',
          'forbidden', 'a dona de outra clínica também não');
select pg_temp.dona();
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'X', 'producao', array['status:ler']) ->> 'field',
          'name', 'nome curto demais: recusado');
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sistema X', 'homologacao', array['status:ler']) ->> 'field',
          'environment', 'ambiente desconhecido: recusado');
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sistema X', 'producao', array['tudo:mandar']) ->> 'field',
          'scopes', 'escopo desconhecido: recusado');
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sistema X', 'producao', '{}'::text[]) ->> 'field',
          'scopes', 'sem escopo nenhum: recusado');
select set_config('teste.r1', public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sistema X', 'producao',
         array['status:ler', 'disponibilidade:ler', 'ocupacao:espelhar', 'bloqueios:escrever'])::text, true);
select is(current_setting('teste.r1')::jsonb ->> 'status', 'ok', 'a dona cria a integração');
select ok((current_setting('teste.r1')::jsonb ->> 'key') ~ '^imed_prod_[0-9a-f]{8}_[0-9a-f]{64}$',
          'a chave vem inteira na resposta, no formato imed_prod_<prefixo>_<segredo>');
select set_config('teste.k1', current_setting('teste.r1')::jsonb ->> 'id', true);
select pg_temp.entrar('postgres');
select pg_temp.guardar('k1', current_setting('teste.r1')::jsonb ->> 'key');
select is((select i.key_prefix || ' ' || i.key_hash from agenda.integrations i where i.id = pg_temp.id('k1')),
          current_setting('teste.k1_p') || ' ' || current_setting('teste.k1_h'), 'o banco guarda o prefixo e o SHA-256 do segredo');
select is((select count(*)::integer from agenda.integrations i where to_jsonb(i)::text like '%' || current_setting('teste.k1_s') || '%')
          + (select count(*)::integer from agenda.audit_log a
             where coalesce(a.new_value::text, '') || coalesce(a.old_value::text, '') like '%' || current_setting('teste.k1_s') || '%'), 0,
          'o segredo não fica em lugar nenhum (nem na tabela, nem na trilha)');
select pg_temp.dona();
select set_config('teste.lista', public.agenda_integration_list('c6000000-0000-4000-8000-000000000001')::text, true);
select is((current_setting('teste.lista')::jsonb #>> '{integrations,0,name}') || ' ' || (current_setting('teste.lista')::jsonb #>> '{integrations,0,health}')
          || ' ' || jsonb_array_length(current_setting('teste.lista')::jsonb -> 'resources'),
          'Sistema X sem_sinal 3', 'a lista mostra a integração (sem sinal ainda) e os 3 recursos');
select ok(current_setting('teste.lista') not like '%' || current_setting('teste.k1_h') || '%'
          and not (current_setting('teste.lista')::jsonb #> '{integrations,0}') ? 'key_hash'
          and (current_setting('teste.lista')::jsonb #>> '{integrations,0,key_prefix}') = current_setting('teste.k1_p'),
          'a lista nunca traz o resumo da chave: só o prefixo');
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'sistema x', 'teste', array['status:ler']) ->> 'status',
          'name_taken', 'mesmo nome (sem diferenciar maiúsculas): recusado');
select set_config('teste.r2', public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Só status', 'teste', array['status:ler'])::text, true);
select ok((current_setting('teste.r2')::jsonb ->> 'key') ~ '^imed_teste_[0-9a-f]{8}_[0-9a-f]{64}$', 'integração de teste: chave imed_teste_…');
select set_config('teste.k2', current_setting('teste.r2')::jsonb ->> 'id', true);
select set_config('teste.r3', public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Para revogar', 'teste', array['status:ler'])::text, true);
select set_config('teste.k3', current_setting('teste.r3')::jsonb ->> 'id', true);
select public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Quarta', 'teste', array['status:ler']);
select public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Quinta', 'teste', array['status:ler']);
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Sexta', 'teste', array['status:ler']) ->> 'status',
          'limit_reached', 'no máximo 5 integrações por clínica');
select pg_temp.outra();
select set_config('teste.rx', public.agenda_integration_create('c6000000-0000-4000-8000-000000000002', 'Sistema da outra', 'producao',
         array['status:ler', 'disponibilidade:ler', 'ocupacao:espelhar', 'bloqueios:escrever'])::text, true);
select set_config('teste.kx', current_setting('teste.rx')::jsonb ->> 'id', true);
select pg_temp.entrar('postgres');
select pg_temp.guardar('k2', current_setting('teste.r2')::jsonb ->> 'key');
select pg_temp.guardar('k3', current_setting('teste.r3')::jsonb ->> 'key');
select pg_temp.guardar('kx', current_setting('teste.rx')::jsonb ->> 'key');

/* ===================== A chave: certa, errada, desconhecida, pausada, revogada ===================== */
select pg_temp.entrar('service_role');
select is(public.agenda_api_call(current_setting('teste.k1_p'), repeat('0', 64), 'status', '{}', null), '{"status": "unauthorized"}'::jsonb,
          'segredo errado: unauthorized');
select is(public.agenda_api_call('00000000', current_setting('teste.k1_h'), 'status', '{}', null), '{"status": "unauthorized"}'::jsonb,
          'prefixo desconhecido: a MESMA resposta');
select is(public.agenda_api_call(current_setting('teste.k1_p'), current_setting('teste.k2_h'), 'status', '{}', null), '{"status": "unauthorized"}'::jsonb,
          'prefixo de uma integração com o segredo de outra: a mesma resposta');
select is(public.agenda_api_call(null, null, 'status', '{}', null), '{"status": "unauthorized"}'::jsonb, 'sem chave: a mesma resposta');
select pg_temp.entrar('postgres');
select is((select count(*)::integer from agenda.integrations i where i.last_seen_at is not null or i.last_error_at is not null)
          + (select count(*)::integer from agenda.rate_counters c where c.key like 'agenda_api:%')
          + (select count(*)::integer from agenda.sync_events), 0, 'chave recusada não grava nada (nem contador, nem evento, nem "última chamada")');
select set_config('teste.s1', pg_temp.api('k1', 'status')::text, true);
select is((current_setting('teste.s1')::jsonb ->> 'status') || ' ' || (current_setting('teste.s1')::jsonb ->> 'name') || ' '
          || (current_setting('teste.s1')::jsonb ->> 'environment') || ' ' || jsonb_array_length(current_setting('teste.s1')::jsonb -> 'scopes'),
          'ok Sistema X producao 4', 'chave certa: status devolve o nome, o ambiente e os escopos');
select is(coalesce(current_setting('imed.origin', true), ''), '', 'a marca de origem volta ao que era depois da chamada');
select is((select private.agenda_integration_health(i.last_seen_at, i.last_ok_at) || ' ' || pg_temp.chamadas('k1')
           from agenda.integrations i where i.id = pg_temp.id('k1')), 'ok 1', 'a chamada certa marca a integração como funcionando e conta 1');
select is(pg_temp.api('k2', 'disponibilidade'), '{"status": "forbidden", "reason": "scope", "scope": "disponibilidade:ler"}'::jsonb,
          'integração só com status:ler não lê a disponibilidade');
select is(pg_temp.api('k2', 'ocupacao', pg_temp.foto('rm1', 1), pg_temp.u(900)) ->> 'reason', 'scope', 'nem manda foto de ocupação');
select is(pg_temp.api('k2', 'bloqueio_criar', '{}', pg_temp.u(901)) ->> 'reason', 'scope', 'nem cria bloqueio');
select is(pg_temp.api('k1', 'apagar_tudo') ->> 'status', 'unknown_action', 'ação desconhecida: unknown_action');
select is((pg_temp.api('k1', 'agendamento_criar') ->> 'status') || ' ' || (pg_temp.api('k1', 'eventos') ->> 'status'),
          'not_implemented not_implemented', 'agendamentos e eventos ficam para a 6.1b: not_implemented');
select is((select i.last_error_code from agenda.integrations i where i.id = pg_temp.id('k1')), 'not_implemented',
          'o último erro fica só como código');

select pg_temp.dona();
select is(public.agenda_integration_set_status(pg_temp.id('k2'), 'pausada') ->> 'status', 'ok', 'a dona pausa a integração');
select pg_temp.entrar('postgres');
select set_config('teste.n2', pg_temp.chamadas('k2')::text, true);
select is(pg_temp.api('k2', 'status'), '{"status": "forbidden", "reason": "paused"}'::jsonb, 'pausada: forbidden');
select is(pg_temp.chamadas('k2')::text, current_setting('teste.n2'), 'e a chamada recusada não conta nem grava nada');
select pg_temp.dona();
select is((public.agenda_integration_set_status(pg_temp.id('k2'), 'ativa') ->> 'status') || ' '
          || (public.agenda_integration_set_status(pg_temp.id('k2'), 'ativa') ->> 'changed'), 'ok false', 'reativa (repetir não muda nada)');
select is(public.agenda_integration_set_status(pg_temp.id('k2'), 'apagada') ->> 'status', 'invalid', 'situação desconhecida: recusada');
select is(public.agenda_integration_set_status(pg_temp.id('k3'), 'revogada') ->> 'status', 'ok', 'a dona revoga uma integração');
select is(public.agenda_integration_set_status(pg_temp.id('k3'), 'ativa') ->> 'status', 'revoked', 'revogada é definitivo');
select is(public.agenda_integration_rotate(pg_temp.id('k3')) ->> 'status', 'revoked', 'nem ganha chave nova');
select pg_temp.entrar('postgres');
select is(pg_temp.api('k2', 'status') ->> 'status', 'ok', 'a reativada volta a funcionar');
select is(pg_temp.api('k3', 'status'), '{"status": "unauthorized"}'::jsonb, 'a revogada responde como chave desconhecida');
select pg_temp.dona();
select is(public.agenda_integration_create('c6000000-0000-4000-8000-000000000001', 'Para revogar', 'teste', array['status:ler']) ->> 'status',
          'ok', 'revogar libera a vaga (e o nome) para uma integração nova');

/* ===================== Troca da chave sem parada ===================== */
select is(public.agenda_integration_rotate_finish(pg_temp.id('k1')) ->> 'status', 'no_rotation', 'concluir a troca sem ter começado: recusado');
select set_config('teste.r1b', public.agenda_integration_rotate(pg_temp.id('k1'))::text, true);
select ok((current_setting('teste.r1b')::jsonb ->> 'key') ~ '^imed_prod_[0-9a-f]{8}_[0-9a-f]{64}$'
          and (current_setting('teste.r1b')::jsonb ->> 'key_prefix') <> current_setting('teste.k1_p'),
          'a troca cria a segunda chave (aparece uma vez), com outro prefixo');
select pg_temp.entrar('postgres');
select set_config('teste.k1n', current_setting('teste.k1'), true);
select pg_temp.guardar('k1n', current_setting('teste.r1b')::jsonb ->> 'key');
select is((pg_temp.api('k1', 'status') ->> 'status') || ' ' || (pg_temp.api('k1n', 'status') ->> 'status'), 'ok ok',
          'durante a troca, a chave antiga e a nova valem');
select pg_temp.dona();
select is(public.agenda_integration_rotate_finish(pg_temp.id('k1')) ->> 'key_prefix', current_setting('teste.k1n_p'),
          'a dona conclui a troca: a nova vira a principal');
select pg_temp.entrar('postgres');
select is((pg_temp.api('k1', 'status') ->> 'status') || ' ' || (pg_temp.api('k1n', 'status') ->> 'status'), 'unauthorized ok',
          'depois da troca, só a chave nova vale');
select is((select (i.key2_prefix is null)::text || ' ' || i.key_prefix from agenda.integrations i where i.id = pg_temp.id('k1')),
          'true ' || current_setting('teste.k1n_p'), 'e a segunda chave some do banco');

/* ===================== Disponibilidade ===================== */
select set_config('teste.d0', pg_temp.api('k1n', 'disponibilidade')::text, true);
select is(jsonb_array_length(current_setting('teste.d0')::jsonb -> 'resources') || ' ' || jsonb_array_length(current_setting('teste.d0')::jsonb -> 'procedures'),
          '3 2', 'sem nada no corpo: a lista de recursos e de exames da clínica');
select set_config('teste.d1', pg_temp.api('k1n', 'disponibilidade', jsonb_build_object('procedure_id', pg_temp.id('pa'),
         'from', pg_temp.dia()::text, 'to', pg_temp.dia()::text))::text, true);
select is(jsonb_array_length(current_setting('teste.d1')::jsonb -> 'slots') || ' ' || (current_setting('teste.d1')::jsonb ->> 'truncated')
          || ' ' || ((current_setting('teste.d1')::jsonb #>> '{slots,0,starts_at}')::timestamptz = pg_temp.t('08:00'))::text,
          '8 false true', 'com o exame: os 8 horários livres do dia, pelo motor da agenda');
select is(pg_temp.api('k1n', 'disponibilidade', jsonb_build_object('procedure_id', pg_temp.id('pa'), 'from', pg_temp.dia()::text,
                      'to', (pg_temp.dia() + 31)::text)) ->> 'status', 'invalid', 'mais de 31 dias: recusado');
select is(pg_temp.api('k1n', 'disponibilidade', jsonb_build_object('procedure_id', pg_temp.id('pa'), 'clinic_id', 'c6000000-0000-4000-8000-000000000002')) ->> 'status',
          'invalid', 'campo que não existe (como clinic_id): recusado; a clínica vem da chave');
select is(pg_temp.api('kx', 'disponibilidade', jsonb_build_object('procedure_id', pg_temp.id('pa'))) ->> 'status', 'not_found',
          'a integração de outra clínica não enxerga o exame desta');

/* ===================== Quem manda no recurso ===================== */
select pg_temp.recepcao();
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('k1')) ->> 'status', 'forbidden', 'a recepção não muda quem manda');
select pg_temp.outra();
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('kx')) ->> 'status', 'forbidden', 'nem a dona de outra clínica');
select pg_temp.dona();
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('kx')) ->> 'status', 'not_found', 'integração de outra clínica: não serve');
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('k2')) ->> 'status', 'scope_missing', 'integração sem ocupacao:espelhar: não serve');
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('k3')) ->> 'status', 'revoked', 'integração revogada: não serve');
select is(public.agenda_resource_authority_set(pg_temp.id('sala'), pg_temp.id('k1')) ->> 'status', 'capacity_not_supported', 'recurso com 2 vagas: não espelha');
select pg_temp.entrar('anon');
select is(pg_temp.marcar(1, 'pb', '10:00') ->> 'status', 'ok', 'um paciente marca na RM-2, 10:00');
select pg_temp.dona();
select is(public.agenda_resource_authority_set(pg_temp.id('rm2'), pg_temp.id('k1')), '{"status": "has_appointments", "count": 1}'::jsonb,
          'recurso com agendamento por vir não passa para o sistema da clínica');
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('k1')) ->> 'authority', 'externa',
          'a RM-1 (sem agendamento) passa para o sistema da clínica');
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), pg_temp.id('k1')) ->> 'changed', 'false', 'repetir não muda nada');
select pg_temp.entrar('postgres');
select is((select r.authority || ' ' || (r.integration_id = pg_temp.id('k1'))::text from agenda.resources r where r.id = pg_temp.id('rm1')),
          'externa true', 'gravado no recurso');

/* ===================== Foto de ocupação ===================== */
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '08:00', '08:30')), '{"status": "invalid", "field": "idempotency_key"}'::jsonb,
          'foto sem a chave de repetição: recusada');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm2', 1, 'A', '08:00', '08:30'), pg_temp.u(1)) ->> 'status', 'resource_not_external',
          'foto de um recurso em que o iMed manda: recusada');
select is(pg_temp.api('kx', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '08:00', '08:30'), pg_temp.u(2)) ->> 'status', 'not_found',
          'a integração de outra clínica não alcança a RM-1');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '08:00', '09:00', 'B', '08:30', '09:30'), pg_temp.u(3)) ->> 'reason', 'overlap',
          'linhas da foto que se sobrepõem: recusada inteira');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '08:00', '08:30', 'A', '09:00', '09:30'), pg_temp.u(4)) ->> 'reason',
          'duplicate_external_id', 'o mesmo id externo duas vezes: recusada');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '05:00', '05:30'), pg_temp.u(5)) ->> 'index', '0',
          'linha fora do intervalo da foto: recusada, com a posição da linha');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1) || jsonb_build_object('from', to_char(pg_temp.dia(), 'YYYY-MM-DD') || 'T06:00:00'),
                      pg_temp.u(6)) ->> 'field', 'from', 'data e hora sem fuso: recusada');
select is((select count(*)::integer from agenda.snapshot_seq) + (select count(*)::integer from agenda.external_refs)
          + (select count(*)::integer from agenda.occupancy o where o.external_ref_id is not null), 0, 'foto recusada não grava nada (nem gasta a sequência)');

select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '08:00', '08:30', 'B', '10:00', '11:00'), pg_temp.u(10)),
          '{"status": "ok", "seq": 1, "applied": 2, "unchanged": 0, "moved": 0, "released": 0, "conflicts": []}'::jsonb,
          'foto 1: os dois ocupados entram');
select is(pg_temp.espelhados('rm1'), array['A 08:00-08:30', 'B 10:00-11:00'], 'ocupação espelhada na RM-1');
select is((select count(*)::integer from agenda.occupancy o join agenda.external_refs e on e.id = o.external_ref_id
           where o.kind = 'ocupado' and o.busy_id is null and o.active and e.local_id = o.id::text and not e.tombstone
             and e.integration_id = pg_temp.id('k1') and e.object_type = 'ocupado'), 2,
          'cada ocupado espelhado aponta para a referência externa (e ela para ele), sem a marca do balcão');
select is(pg_temp.horas('pa'), array['08:30', '09:00', '09:30', '11:00', '11:30'], 'os horários espelhados somem da venda');
select pg_temp.entrar('anon');
select is(pg_temp.marcar(2, 'pa', '10:00') ->> 'status', 'slot_taken', 'o paciente não consegue marcar em horário espelhado');
select pg_temp.entrar('postgres');
select set_config('teste.ev', (select count(*)::text from agenda.sync_events), true);
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1, 'A', '08:00', '08:30', 'B', '10:00', '11:00'), pg_temp.u(10)),
          '{"status": "ok", "seq": 1, "applied": 2, "unchanged": 0, "moved": 0, "released": 0, "conflicts": [], "replay": true}'::jsonb,
          'a mesma chamada de novo (mesma chave de repetição): a mesma resposta, marcada como repetição');
select is((select count(*)::text from agenda.sync_events) || ' ' || cardinality(pg_temp.espelhados('rm1')), current_setting('teste.ev') || ' 2',
          'e nada é gravado de novo');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 2, 'A', '08:00', '08:30'), pg_temp.u(10)) ->> 'status', 'idempotency_conflict',
          'a mesma chave de repetição com outro corpo: idempotency_conflict');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 1), pg_temp.u(11)), '{"status": "stale_snapshot", "current_seq": 1}'::jsonb,
          'foto com sequência que já passou: recusada (stale_snapshot)');
select is((select s.status || ' ' || s.error_code from agenda.sync_events s where s.external_event_id = pg_temp.u(11)) || ' '
          || cardinality(pg_temp.espelhados('rm1')), 'ignorado_antigo stale_snapshot 2', 'fica registrada como ignorada e nada muda');

-- colisão com agendamento do iMed, o que sumiu, o que é novo
select pg_temp.entrar('anon');
select is(pg_temp.marcar(3, 'pa', '09:00') ->> 'status', 'ok', 'um paciente marca na RM-1, 09:00 (horário livre no iMed)');
select pg_temp.entrar('postgres');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 2, 'A', '08:00', '08:30', 'C', '09:00', '09:30', 'D', '11:00', '11:30'), pg_temp.u(12)),
          '{"status": "ok", "seq": 2, "applied": 1, "unchanged": 1, "moved": 0, "released": 1, "conflicts": ["C"]}'::jsonb,
          'foto 2: D entra, A fica, B (sumiu) é liberado e C, que bate no agendamento, vira conflito');
select is(pg_temp.espelhados('rm1'), array['A 08:00-08:30', 'D 11:00-11:30'], 'o resto da foto foi aplicado');
select is((select a.status || ' ' || (select count(*) from agenda.occupancy o join agenda.appointment_items i on i.id = o.item_id
                                     where i.request_id = a.id and o.active and o.kind = 'agendamento')
           from public.appointment_requests a where a.id = 'b6000000-0000-4000-8000-000000000003'), 'confirmed 1',
          'o agendamento do paciente continua intacto');
select is((select c.status || ' ' || (c.request_id = 'b6000000-0000-4000-8000-000000000003')::text || ' ' || (c.details ->> 'colide_com')
                  || ' ' || (c.details ? 'external_ref_id')::text || ' ' || (c.details ? 'external_id')::text
           from agenda.conflicts c where c.clinic_id = 'c6000000-0000-4000-8000-000000000001' and c.kind = 'divergencia_externa'),
          'aberto true agendamento true false', 'conflito "divergencia_externa" aberto, ligado ao agendamento, só com ids');
select is((select (not o.active)::text || ' ' || o.release_reason || ' ' || e.tombstone::text || ' ' || (e.local_id is null)::text
           from agenda.external_refs e join agenda.occupancy o on o.external_ref_id = e.id
           where e.integration_id = pg_temp.id('k1') and e.external_id = 'B'), 'true removido true true',
          'B: ocupação liberada (nunca apagada) e a referência virou lápide');
select is((select s.status || ' ' || (s.payload ->> 'conflicts') || ' ' || (s.payload ->> 'released')
           from agenda.sync_events s where s.external_event_id = pg_temp.u(12)), 'conflito 1 1', 'o evento guarda só as contagens');

-- a lápide volta, um horário muda
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 3, 'A', '08:30', '09:00', 'B', '10:00', '10:30', 'D', '11:00', '11:30'), pg_temp.u(13)),
          '{"status": "ok", "seq": 3, "applied": 2, "unchanged": 1, "moved": 1, "released": 0, "conflicts": []}'::jsonb,
          'foto 3: B volta da lápide, A muda de horário, D fica');
select is(pg_temp.espelhados('rm1'), array['A 08:30-09:00', 'B 10:00-10:30', 'D 11:00-11:30'], 'ocupação igual à foto');
select is((select count(*) || ' ' || bool_and(not e.tombstone and e.local_id is not null)::text
           from agenda.external_refs e where e.integration_id = pg_temp.id('k1') and e.external_id = 'B'), '1 true',
          'B continua com UMA referência só (sem duplicar)');
select is((select count(*)::integer from agenda.occupancy o where o.resource_id = pg_temp.id('rm1') and o.external_ref_id is not null and not o.active), 2,
          'as ocupações antigas (B de antes e A no horário antigo) ficam liberadas, como histórico');
select is(pg_temp.horas('pa'), array['08:00', '09:30', '10:30', '11:30'], 'a venda acompanha a foto (09:00 é do paciente do iMed)');
select is((select string_agg(distinct a.actor_kind || ' ' || a.origin || ' ' || (a.actor_user = pg_temp.id('k1'))::text, ', ')
           from agenda.audit_log a where a.action = 'ocupacao.espelhar' and a.clinic_id = 'c6000000-0000-4000-8000-000000000001'),
          'integracao api true', 'na trilha, quem mexeu foi a integração (actor_kind integracao, com o id dela)');
select is((select count(*)::integer from agenda.sync_events s
           where s.payload::text ~* 'paciente|patient|phone|nome|name' or s.external_event_id !~ '^[0-9a-f-]{36}$'), 0,
          'nenhum evento de sincronização leva dado de paciente');
select set_config('imed.origin', 'sql', true), set_config('imed.reason', 'teste_integracao', true);
select throws_ok($$insert into agenda.occupancy (clinic_id, resource_id, kind, seats, during)
                   values ('c6000000-0000-4000-8000-000000000001', pg_temp.id('rm2'), 'ocupado', int4range(1, 2), tstzrange(pg_temp.t('08:00'), pg_temp.t('08:30'), '[)'))$$,
                 '23514', null, 'um "ocupado" sem dono (nem balcão, nem referência externa) é recusado pelo CHECK');
select set_config('imed.origin', '', true), set_config('imed.reason', '', true);

/* ===================== Bloqueios pela API ===================== */
select set_config('teste.b1', pg_temp.api('k1n', 'bloqueio_criar', jsonb_build_object('external_id', 'BL-1', 'resource_id', pg_temp.id('rm2'),
         'starts_at', pg_temp.iso('11:00'), 'ends_at', pg_temp.iso('12:00'), 'reason', 'manutencao'), pg_temp.u(20))::text, true);
select is(current_setting('teste.b1')::jsonb ->> 'status', 'ok', 'a integração fecha a RM-2 das 11:00 às 12:00');
select is((select b.kind || ' ' || (b.created_by is null)::text || ' ' || (b.reason is null)::text || ' '
                  || (select count(*) from agenda.occupancy o where o.block_id = b.id and o.active and o.kind = 'bloqueio')
           from public.clinic_blocks b where b.id = (current_setting('teste.b1')::jsonb ->> 'id')::uuid), 'manutencao true true 1',
          'bloqueio gravado pelo mesmo caminho do painel (sem texto livre)');
select is(pg_temp.api('k1n', 'bloqueio_criar', jsonb_build_object('external_id', 'BL-1', 'resource_id', pg_temp.id('rm2'),
            'starts_at', pg_temp.iso('11:00'), 'ends_at', pg_temp.iso('12:00'), 'reason', 'manutencao'), pg_temp.u(21)),
          jsonb_build_object('status', 'ok', 'id', current_setting('teste.b1')::jsonb ->> 'id', 'duplicate', true),
          'o mesmo external_id com os mesmos dados: o mesmo bloqueio');
select is(pg_temp.api('k1n', 'bloqueio_criar', jsonb_build_object('external_id', 'BL-1', 'resource_id', pg_temp.id('rm2'),
            'starts_at', pg_temp.iso('11:30'), 'ends_at', pg_temp.iso('12:00')), pg_temp.u(22)) ->> 'status', 'external_id_conflict',
          'o mesmo external_id com outros dados: recusado');
select is(pg_temp.api('k1n', 'bloqueio_criar', jsonb_build_object('external_id', 'BL-2', 'resource_id', pg_temp.id('rm2'),
            'starts_at', pg_temp.iso('09:30'), 'ends_at', pg_temp.iso('10:30')), pg_temp.u(23)),
          '{"status": "has_appointments", "appointments": 1, "busy": 0}'::jsonb, 'bloqueio por cima de agendamento: recusado, só com a contagem');
select is(pg_temp.api('k1n', 'bloqueio_criar', jsonb_build_object('external_id', 'BL-3', 'resource_id', pg_temp.id('rm2'),
            'starts_at', pg_temp.iso('08:00'), 'ends_at', pg_temp.iso('08:30'), 'reason', 'Fulano de Tal pediu'), pg_temp.u(24)) ->> 'field', 'reason',
          'o motivo é um código: texto livre é recusado');
select is(pg_temp.api('kx', 'bloqueio_criar', jsonb_build_object('external_id', 'BL-9', 'resource_id', pg_temp.id('rm2'),
            'starts_at', pg_temp.iso('08:00'), 'ends_at', pg_temp.iso('08:30')), pg_temp.u(25)) ->> 'status', 'not_found',
          'a integração de outra clínica não fecha recurso desta');
select is((select count(*)::integer from public.clinic_blocks b where b.clinic_id = 'c6000000-0000-4000-8000-000000000001'), 1,
          'só um bloqueio gravado (o resto foi recusado sem deixar nada)');
select is((select string_agg(distinct a.actor_kind || ' ' || (a.actor_user = pg_temp.id('k1'))::text, ', ')
           from agenda.audit_log a where a.action = 'bloqueio.criar' and a.clinic_id = 'c6000000-0000-4000-8000-000000000001'),
          'integracao true', 'a trilha do bloqueio também diz que foi a integração');
select is(pg_temp.api('kx', 'bloqueio_remover', '{"external_id": "BL-1"}', pg_temp.u(26)) ->> 'status', 'not_found',
          'outra integração não remove o bloqueio desta');
select is(pg_temp.api('k1n', 'bloqueio_remover', '{"external_id": "BL-1"}', pg_temp.u(27)), '{"status": "ok", "removed": true}'::jsonb,
          'a integração reabre o horário');
select is((select (b.removed_at is not null)::text || ' ' || (select count(*) from agenda.occupancy o where o.block_id = b.id and o.active)
                  || ' ' || (select e.tombstone::text from agenda.external_refs e where e.object_type = 'bloqueio' and e.external_id = 'BL-1')
           from public.clinic_blocks b where b.id = (current_setting('teste.b1')::jsonb ->> 'id')::uuid), 'true 0 true',
          'remoção lógica, fechamento liberado e a referência vira lápide');
select is(pg_temp.api('k1n', 'bloqueio_remover', '{"external_id": "BL-1"}', pg_temp.u(28)), '{"status": "ok", "removed": false}'::jsonb,
          'remover de novo não é erro');
select is(pg_temp.api('k1n', 'bloqueio_remover', '{"external_id": "nunca-existiu"}', pg_temp.u(29)) ->> 'status', 'not_found',
          'external_id que nunca existiu: not_found');

/* ===================== Isolamento entre clínicas (painel) ===================== */
select pg_temp.outra();
select is((public.agenda_integration_list('c6000000-0000-4000-8000-000000000001') ->> 'status') || ' '
          || (public.agenda_integration_set_status(pg_temp.id('k1'), 'pausada') ->> 'status') || ' '
          || (public.agenda_integration_rotate(pg_temp.id('k1')) ->> 'status') || ' '
          || (public.agenda_integration_rotate_finish(pg_temp.id('k1')) ->> 'status') || ' '
          || (public.agenda_resource_authority_set(pg_temp.id('rm1'), null) ->> 'status'),
          'forbidden forbidden forbidden forbidden forbidden', 'a dona de outra clínica não vê nem mexe nas integrações desta');
select is(jsonb_array_length(public.agenda_integration_list('c6000000-0000-4000-8000-000000000002') -> 'integrations') || ' '
          || (public.agenda_integration_list('c6000000-0000-4000-8000-000000000002') -> 'events')::text,
          '1 ' || jsonb_build_array(jsonb_build_object('at', now(), 'integration_id', pg_temp.id('kx'), 'direction', 'entrada',
                                                       'action', 'bloqueio_criar', 'status', 'erro', 'error_code', 'not_found'))::text,
          'e na lista dela só aparece o que é dela: a integração e a tentativa recusada (sem payload)');

/* ===================== Limite por minuto ===================== */
select pg_temp.entrar('postgres');
update agenda.rate_counters set n = 120 where key = 'agenda_api:' || current_setting('teste.k2');
select ok((pg_temp.api('k2', 'status') ->> 'status') = 'rate_limited' and (pg_temp.api('k2', 'status') ->> 'retry_after')::integer between 1 and 60,
          'depois de 120 chamadas no minuto: rate_limited, com o tempo de espera');
select is(pg_temp.api('k1n', 'status') ->> 'status', 'ok', 'o limite é por integração (a outra continua)');

/* ===================== A cascata e a volta ao iMed ===================== */
select lives_ok($$delete from agenda.external_refs e where e.integration_id = pg_temp.id('k1') and e.object_type = 'ocupado' and e.external_id = 'D'$$,
                'apagar a referência externa leva a ocupação dela em cascata (a guarda reconhece, como no balcão)');
select is(pg_temp.espelhados('rm1'), array['A 08:30-09:00', 'B 10:00-10:30'], 'D saiu junto');
select pg_temp.dona();
select is(public.agenda_resource_authority_set(pg_temp.id('rm1'), null),
          '{"status": "ok", "changed": true, "converted": 2, "authority": "imed"}'::jsonb,
          'a dona devolve a RM-1 ao iMed mesmo com agendamento por vir: os 2 espelhados viram "só ocupar"');
select pg_temp.entrar('postgres');
select is((select count(*) filter (where o.busy_id is not null and o.external_ref_id is null) || ' ' || count(*) filter (where o.external_ref_id is not null)
           from agenda.occupancy o where o.resource_id = pg_temp.id('rm1') and o.active and o.kind = 'ocupado'), '2 0',
          'os horários continuam fechados, agora como ocupados do balcão (a recepção libera no painel)');
select is(pg_temp.horas('pa'), array['08:00', '09:30', '10:30', '11:00', '11:30'], 'nada foi vendido por engano: só o horário de D (apagado) voltou');
select is((select count(*)::integer from agenda.external_refs e
           where e.integration_id = pg_temp.id('k1') and e.object_type = 'ocupado' and e.external_id in ('A', 'B') and e.tombstone), 2,
          'as referências viram lápide');
select is(pg_temp.api('k1n', 'ocupacao', pg_temp.foto('rm1', 4), pg_temp.u(30)) ->> 'status', 'resource_not_external',
          'e a integração não manda mais foto desse recurso');

/* ===================== Retenção ===================== */
insert into agenda.sync_events (integration_id, clinic_id, direction, action, external_event_id, payload_hash, status, created_at)
values (pg_temp.id('k1'), 'c6000000-0000-4000-8000-000000000001', 'entrada', 'ocupacao', 'evento-antigo', repeat('a', 64), 'aplicado', now() - interval '91 days');
select set_config('teste.antes', (select count(*)::text from agenda.sync_events), true);
select is(private.agenda_sync_retencao(), 1, 'a retenção tira o evento com mais de 90 dias');
select is((select count(*)::integer from agenda.sync_events), current_setting('teste.antes')::integer - 1, 'e só ele (os novos ficam)');
select is((select j.schedule || ' | ' || j.command from cron.job j where j.jobname = 'imed-agenda-integracao-retencao'),
          '47 3 * * * | select private.agenda_sync_retencao()', 'job diário da retenção agendado');

select * from finish();
rollback;
