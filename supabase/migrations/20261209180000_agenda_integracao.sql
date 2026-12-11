-- iMed Agenda, fase 6.1a: a fundação da integração com o sistema da clínica (API externa). Arquitetura §8, §12 e §14.
--
-- Em linguagem simples: a clínica que já usa um sistema de agenda próprio passa a poder ligá-lo ao iMed. O dono da
-- clínica cria, no painel, uma "integração" (uma chave de acesso que aparece UMA vez só; o banco guarda só o começo
-- dela e um resumo que não dá para desfazer). Com a chave, o sistema da clínica consegue: perguntar os horários
-- livres, mandar a "foto" dos horários ocupados de um aparelho ou sala (para o iMed não vender o que já está tomado
-- lá), fechar e reabrir horários (bloqueios) e ver se a ligação está funcionando. NENHUM dado de paciente entra ou
-- sai por aqui nesta fase: só horários, identificadores e contagens. Marcar e cancelar exame pela API fica para a 6.1b.
--   1. Quatro tabelas novas no schema agenda (fechado para a API): integrações, referências externas (o "nome" que
--      cada horário tem no sistema da clínica; removido vira lápide, nunca é apagado), eventos de sincronização (um
--      registro curto de cada troca, guardado por 90 dias) e o número de sequência da última foto de cada recurso.
--   2. agenda.resources ganha "quem manda neste horário" (iMed ou o sistema da clínica) e agenda.occupancy ganha a
--      ligação com a referência externa (um "ocupado" passa a vir do balcão OU do sistema da clínica, nunca dos dois).
--   3. Funções do painel (só quem está logado; cada uma confere a permissão "integracao.gerenciar", que só o dono da
--      clínica tem, ou a equipe do IMED): listar, criar, trocar a chave sem parada, pausar, reativar, revogar e
--      escolher quem manda em cada recurso.
--   4. Função do servidor agenda_api_call (só a Edge Function agenda-api, com a chave secreta): confere a chave da
--      integração DENTRO do banco, o que ela pode fazer (escopos), o limite de chamadas e a repetição segura.
--   5. A trilha (agenda.audit_log) passa a dizer "integracao" quando quem mexeu foi a API; e a guarda da ocupação
--      reconhece a limpeza em cascata da referência externa (como já faz com o balcão e os bloqueios).
-- Só acrescenta. Pode rodar de novo sem erro e sem mudar nada. Nenhuma clínica tem integração: o site continua igual.
-- Volta: supabase/volta/<versão>_agenda_integracao.sql
-- NOME PROVISÓRIO, AINDA NÃO APLICADA NA PRODUÇÃO (09/12/2026; ao aplicar, tire esta marca): este arquivo e a volta
-- dele têm nome provisório. Ao aplicar, siga os 5 passos de "Ao aplicar uma migração provisória na produção" do
-- .github/workflows/banco.yml (renomear esta e a volta com a versão que o conector gravar, tirar esta marca, tirar o
-- nome de PENDENTES_NA_PRODUCAO, renomear as outras provisórias para depois dela e trocar ULTIMA_NA_PRODUCAO).
--
-- Conferir na produção depois de aplicar (só leitura; tem de dar true):
--   select to_regclass('agenda.integrations') is not null and to_regclass('agenda.external_refs') is not null
--      and to_regclass('agenda.sync_events') is not null and to_regclass('agenda.snapshot_seq') is not null
--      and (select count(*) from pg_attribute where attrelid = 'agenda.resources'::regclass
--           and attname in ('authority', 'integration_id') and not attisdropped) = 2
--      and (select count(*) from pg_attribute where attrelid = 'agenda.occupancy'::regclass
--           and attname = 'external_ref_id' and not attisdropped) = 1
--      and pg_get_constraintdef((select oid from pg_constraint where conrelid = 'agenda.occupancy'::regclass
--                                and conname = 'occupancy_kind_busy_ck')) like '%external_ref_id%'
--      and has_function_privilege('service_role', 'public.agenda_api_call(text,text,text,jsonb,text)', 'EXECUTE')
--      and not has_function_privilege('authenticated', 'public.agenda_api_call(text,text,text,jsonb,text)', 'EXECUTE')
--      and not has_function_privilege('anon', 'public.agenda_api_call(text,text,text,jsonb,text)', 'EXECUTE')
--      and has_function_privilege('authenticated', 'public.agenda_integration_list(uuid)', 'EXECUTE')
--      and not has_function_privilege('anon', 'public.agenda_integration_create(uuid,text,text,text[])', 'EXECUTE')
--      and not has_table_privilege('service_role', 'agenda.integrations', 'SELECT')
--      and not has_table_privilege('authenticated', 'agenda.sync_events', 'SELECT')
--      and (select count(*) from agenda.integrations) = 0
--      and (select count(*) from agenda.resources where authority <> 'imed') = 0
--      and (select count(*) from cron.job where jobname = 'imed-agenda-integracao-retencao') = 1;
select set_config('lock_timeout', '5s', true), set_config('statement_timeout', '120s', true);

/* ===================== 1. Tabelas ===================== */

-- Uma integração = uma chave de acesso do sistema da clínica. A chave inteira (imed_<amb>_<prefixo>_<segredo>) nunca
-- fica no banco: só o prefixo (8 caracteres, para achar a linha) e o SHA-256 do segredo. A segunda chave (key2) serve
-- para trocar sem parada: as duas valem até a troca ser concluída. Revogada é definitivo e nunca é apagada (a trilha
-- e as referências continuam fazendo sentido).
create table if not exists agenda.integrations (
  id uuid primary key default gen_random_uuid(),
  clinic_id uuid not null references public.clinics (id) on delete cascade,
  name text not null check (char_length(name) between 2 and 80),
  environment text not null check (environment in ('producao', 'teste')),
  scopes text[] not null check (cardinality(scopes) between 1 and 5
    and scopes <@ array['disponibilidade:ler', 'agendamentos:escrever', 'bloqueios:escrever', 'ocupacao:espelhar', 'status:ler']),
  key_prefix text not null check (key_prefix ~ '^[0-9a-f]{8}$'),
  key_hash text not null check (key_hash ~ '^[0-9a-f]{64}$'),
  key2_prefix text check (key2_prefix ~ '^[0-9a-f]{8}$'),
  key2_hash text check (key2_hash ~ '^[0-9a-f]{64}$'),
  status text not null default 'ativa' check (status in ('ativa', 'pausada', 'revogada')),
  last_ok_at timestamptz,                              -- última chamada que deu certo
  last_seen_at timestamptz,                            -- última chamada com a chave certa (deu certo ou não)
  last_error_at timestamptz,
  last_error_code text check (last_error_code ~ '^[a-z][a-z0-9_]{1,39}$'),   -- só o código, nunca texto livre
  created_at timestamptz not null default now(),
  created_by uuid,
  updated_at timestamptz not null default now(),
  updated_by uuid,
  revoked_at timestamptz,
  constraint integrations_key2_ck check ((key2_prefix is null) = (key2_hash is null)),
  constraint integrations_revogada_ck check ((status = 'revogada') = (revoked_at is not null)),
  constraint integrations_id_clinic_uq unique (id, clinic_id)
);
create unique index if not exists integrations_prefixo_uq on agenda.integrations (key_prefix);
create unique index if not exists integrations_prefixo2_uq on agenda.integrations (key2_prefix) where key2_prefix is not null;
create unique index if not exists integrations_nome_uq on agenda.integrations (clinic_id, lower(name)) where status <> 'revogada';
create index if not exists integrations_clinica_idx on agenda.integrations (clinic_id);

-- O "nome" que um horário (ocupado, bloqueio ou, na 6.1b, agendamento) tem no sistema da clínica e a linha dele no
-- iMed (local_id). Removido vira lápide (tombstone) e a linha fica: o mesmo external_id pode voltar sem duplicar.
create table if not exists agenda.external_refs (
  id bigint generated always as identity primary key,
  integration_id uuid not null,
  clinic_id uuid not null,
  object_type text not null check (object_type in ('ocupado', 'bloqueio', 'agendamento')),
  external_id text not null check (char_length(external_id) between 1 and 120 and external_id !~ '[[:cntrl:]]'),
  local_id text check (local_id ~ '^[0-9a-f-]{1,36}$'),                      -- id da linha no iMed (número ou uuid)
  external_version bigint check (external_version >= 0),
  last_event_at timestamptz not null default now(),
  tombstone boolean not null default false,
  created_at timestamptz not null default now(),
  constraint external_refs_lapide_ck check (not tombstone or local_id is null),
  constraint external_refs_integration_fk foreign key (integration_id, clinic_id)
    references agenda.integrations (id, clinic_id) on delete cascade,
  constraint external_refs_externo_uq unique (integration_id, object_type, external_id)
);
create unique index if not exists external_refs_local_uq on agenda.external_refs (integration_id, object_type, local_id)
  where local_id is not null;

-- Um registro curto de cada troca com o sistema da clínica. payload = só contagens, sequência e ids do iMed (a lista de
-- chaves aceitas está no CHECK): nunca nome, telefone, documento ou qualquer dado de paciente. Guardado por 90 dias.
create table if not exists agenda.sync_events (
  id bigint generated always as identity primary key,
  integration_id uuid not null,
  clinic_id uuid not null,
  direction text not null check (direction in ('entrada', 'saida')),
  action text not null check (action ~ '^[a-z][a-z0-9_]{2,40}$'),
  external_event_id text check (char_length(external_event_id) between 1 and 120 and external_event_id !~ '[[:cntrl:]]'),
  payload_hash text not null check (payload_hash ~ '^[0-9a-f]{64}$'),
  payload jsonb not null default '{}'::jsonb,
  status text not null check (status in ('recebido', 'aplicado', 'ignorado_antigo', 'duplicado', 'conflito', 'erro',
                                         'pendente_envio', 'enviado', 'falhou')),
  error_code text check (error_code ~ '^[a-z][a-z0-9_]{1,39}$'),
  created_at timestamptz not null default now(),
  constraint sync_events_payload_ck check (jsonb_typeof(payload) = 'object' and octet_length(payload::text) <= 2000
    and (payload - array['resource_id', 'seq', 'current_seq', 'received', 'applied', 'unchanged', 'moved', 'released',
                         'conflicts', 'block_id', 'appointments', 'busy']::text[]) = '{}'::jsonb),
  constraint sync_events_integration_fk foreign key (integration_id, clinic_id)
    references agenda.integrations (id, clinic_id) on delete cascade
);
create unique index if not exists sync_events_evento_uq
  on agenda.sync_events (integration_id, direction, (coalesce(external_event_id, payload_hash)));
create index if not exists sync_events_clinica_idx on agenda.sync_events (clinic_id, created_at desc, id desc);
create index if not exists sync_events_integracao_idx on agenda.sync_events (integration_id, created_at desc);
create index if not exists sync_events_data_idx on agenda.sync_events (created_at);

-- O número de sequência da última foto de ocupação aceita, por integração e recurso (foto mais velha é recusada).
create table if not exists agenda.snapshot_seq (
  integration_id uuid not null references agenda.integrations (id) on delete cascade,
  resource_id uuid not null references agenda.resources (id) on delete cascade,
  seq bigint not null check (seq > 0),
  applied_at timestamptz not null default now(),
  primary key (integration_id, resource_id)
);

alter table agenda.integrations enable row level security;
alter table agenda.external_refs enable row level security;
alter table agenda.sync_events enable row level security;
alter table agenda.snapshot_seq enable row level security;
revoke all on table agenda.integrations from public, anon, authenticated, service_role;
revoke all on table agenda.external_refs from public, anon, authenticated, service_role;
revoke all on table agenda.sync_events from public, anon, authenticated, service_role;
revoke all on table agenda.snapshot_seq from public, anon, authenticated, service_role;
revoke all on all sequences in schema agenda from public, anon, authenticated, service_role;

/* ===================== 2. Quem manda em cada recurso e o "ocupado" que vem de fora ===================== */

-- authority: 'imed' (padrão: o iMed manda no horário) ou 'externa' (o sistema da clínica manda e espelha os ocupados
-- pela API). 'externa' tem sempre a integração dona; apagar a integração de um recurso ainda espelhado é recusado
-- pelo CHECK (na prática a integração nunca é apagada: é revogada).
alter table agenda.resources add column if not exists authority text not null default 'imed'
  check (authority in ('imed', 'externa'));
alter table agenda.resources add column if not exists integration_id uuid;
alter table agenda.resources drop constraint if exists resources_integration_fk;
alter table agenda.resources add constraint resources_integration_fk foreign key (integration_id, clinic_id)
  references agenda.integrations (id, clinic_id) on delete set null (integration_id);
alter table agenda.resources drop constraint if exists resources_authority_ck;
alter table agenda.resources add constraint resources_authority_ck
  check ((authority = 'externa') = (integration_id is not null));

-- Um "ocupado" vem do balcão (busy_id) OU do sistema da clínica (external_ref_id): sempre um dos dois, nunca os dois;
-- agendamento e bloqueio não têm nenhum. A regra antiga ((kind = 'ocupado') = (busy_id is not null)) é trocada por
-- esta, que aceita as linhas de hoje sem mudar nenhuma (a volta põe a antiga de novo, letra por letra).
alter table agenda.occupancy add column if not exists external_ref_id bigint;
alter table agenda.occupancy drop constraint if exists occupancy_external_ref_fk;
alter table agenda.occupancy add constraint occupancy_external_ref_fk foreign key (external_ref_id)
  references agenda.external_refs (id) on delete cascade;
alter table agenda.occupancy drop constraint if exists occupancy_kind_busy_ck;
alter table agenda.occupancy add constraint occupancy_kind_busy_ck
  check ((kind = 'ocupado') = (busy_id is not null or external_ref_id is not null)
         and (busy_id is null or external_ref_id is null));
create index if not exists occupancy_external_ref_idx on agenda.occupancy (external_ref_id) where external_ref_id is not null;

/* ===================== 3. Trilha e guarda da ocupação ===================== */

-- Uma linha de auditoria (configuração, bloqueios, feriados). Só ids, números e códigos: nunca nome de pessoa,
-- motivo em texto livre ou dado de paciente. 6.1a: origem 'api' = quem mexeu foi uma integração (actor_kind
-- 'integracao'; actor_user leva o id da INTEGRAÇÃO, que agenda_api_call deixa em imed.integration até o fim da
-- transação). O resto é igual ao que já estava no ar.
create or replace function private.agenda_audit(p_clinic uuid, p_origin text, p_action text, p_object_type text,
                                                p_object_id text, p_old jsonb, p_new jsonb)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_role text;
  v_user uuid := auth.uid();
begin
  if p_origin = 'painel' then
    select m.role into v_role from public.clinic_members m where m.clinic_id = p_clinic and m.user_id = auth.uid();
  elsif p_origin = 'central' then
    v_role := case when coalesce(public.is_imed_admin(), false) then 'imed_admin'
                   else (select 'imed_' || s.role from private.imed_staff s
                         where s.user_id = auth.uid() and s.revoked_at is null order by s.role limit 1) end;
  elsif p_origin = 'api' then
    v_user := case when current_setting('imed.integration', true)
                        ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                   then current_setting('imed.integration', true)::uuid end;
  end if;
  insert into agenda.audit_log (clinic_id, actor_kind, actor_user, actor_role, origin, action, object_type, object_id,
                                old_value, new_value, reason_code)
  values (p_clinic,
          case p_origin when 'painel' then 'clinica' when 'central' then 'imed' when 'cron' then 'sistema'
                        when 'api' then 'integracao' else 'sql' end,
          v_user, v_role, coalesce(p_origin, 'sql'), p_action, p_object_type, p_object_id, p_old, p_new,
          private.agenda_reason());
end $$;

-- A guarda de escrita da ocupação e dos itens (fase 3.1), igual à que está no ar, com DUAS diferenças: o "ocupado"
-- espelhado some em cascata quando a referência externa dele some (como já acontece com o balcão e os bloqueios), e a
-- emergência pelo SQL registra também external_ref_id.
create or replace function private.agenda_write_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_origin text;
  v_cascata boolean := false;
  v_campos text[];
  v_old jsonb;
  v_new jsonb;
begin
  -- (cada tabela no seu bloco: o PL/pgSQL só resolve old.<coluna> da tabela do gatilho)
  if tg_op = 'DELETE' then
    if tg_table_name = 'occupancy' then
      v_cascata := (old.item_id is not null and not exists (select 1 from agenda.appointment_items i where i.id = old.item_id))
                or (old.busy_id is not null and not exists (select 1 from agenda.busy_marks b where b.id = old.busy_id))
                or (old.block_id is not null and not exists (select 1 from public.clinic_blocks b where b.id = old.block_id))
                or (old.external_ref_id is not null
                    and not exists (select 1 from agenda.external_refs e where e.id = old.external_ref_id));
    elsif tg_table_name = 'appointment_items' then
      v_cascata := not exists (select 1 from public.appointment_requests r where r.id = old.request_id);
    end if;
  end if;
  v_origin := private.agenda_origin();

  if tg_when = 'AFTER' then
    -- registro da emergência pelo SQL (a cascata já ficou registrada no dono que foi apagado)
    if v_origin = 'sql' and not v_cascata then
      v_campos := case tg_table_name
        when 'occupancy' then array['id', 'resource_id', 'kind', 'seats', 'during', 'excl_group', 'item_id', 'group_no',
                                    'busy_id', 'block_id', 'external_ref_id', 'hold_until', 'active', 'released_at',
                                    'release_reason']
        else array['id', 'request_id', 'seq', 'procedure_id', 'exam_code', 'starts_at', 'ends_at', 'status', 'version'] end;
      if tg_op <> 'INSERT' then
        select jsonb_object_agg(e.key, e.value) into v_old from jsonb_each(to_jsonb(old)) e where e.key = any (v_campos);
      end if;
      if tg_op <> 'DELETE' then
        select jsonb_object_agg(e.key, e.value) into v_new from jsonb_each(to_jsonb(new)) e where e.key = any (v_campos);
      end if;
      perform private.agenda_audit_sql(case tg_op when 'DELETE' then old.clinic_id else new.clinic_id end,
        tg_table_name || '_' || lower(tg_op), tg_table_name, coalesce(v_new, v_old) ->> 'id', v_old, v_new);
    end if;
    return null;
  end if;

  -- BEFORE
  if v_cascata then
    return old;
  end if;
  if v_origin is null then
    raise exception 'Itens e ocupação da agenda só mudam pelas funções da agenda'
      using errcode = '42501',
            hint = 'Emergência no SQL: select set_config(''imed.origin'', ''sql'', true), set_config(''imed.reason'', ''<codigo>'', true); (fica registrado)';
  end if;
  if v_origin = 'sql' then
    if tg_op = 'TRUNCATE' then
      perform private.agenda_audit_sql(null, tg_table_name || '_truncate', tg_table_name, null, null, null);
      return null;
    end if;
    if private.agenda_reason() is null then
      raise exception 'Mudança pelo SQL sem motivo: defina imed.reason (um código) junto com imed.origin = ''sql'''
        using errcode = '42501',
              hint = 'select set_config(''imed.origin'', ''sql'', true), set_config(''imed.reason'', ''<codigo>'', true);';
    end if;
  end if;
  if tg_op = 'TRUNCATE' then return null; end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;

/* ===================== 4. Ajudantes (private: a API não alcança) ===================== */

-- A saúde da ligação (decisão 25): nunca falou = sem_sinal; deu certo há menos de 5 min = ok; de 5 a 15 min =
-- atrasada; mais que isso (ou só chamadas com erro) = fora.
create or replace function private.agenda_integration_health(p_seen timestamptz, p_ok timestamptz)
returns text
language sql stable
set search_path = ''
as $$
  select case when p_seen is null then 'sem_sinal'
              when p_ok is not null and p_ok > now() - interval '5 minutes' then 'ok'
              when p_ok is not null and p_ok > now() - interval '15 minutes' then 'atrasada'
              else 'fora' end;
$$;

-- Chave nova: prefixo de 8 caracteres que nenhuma integração usa e segredo de 32 bytes ao acaso (64 caracteres).
create or replace function private.agenda_integration_new_key(out p_prefix text, out p_secret text)
returns record
language plpgsql
set search_path = ''
as $$
begin
  loop
    p_prefix := encode(extensions.gen_random_bytes(4), 'hex');
    exit when not exists (select 1 from agenda.integrations i where i.key_prefix = p_prefix or i.key2_prefix = p_prefix);
  end loop;
  p_secret := encode(extensions.gen_random_bytes(32), 'hex');
end $$;

-- Leitura segura do que vem da API (texto → valor; qualquer coisa fora do formato vira nulo, nunca erro).
-- Data e hora: ISO 8601 COM fuso (Z ou ±hh:mm); sem fuso é recusado (não se adivinha o fuso de ninguém).
create or replace function private.agenda_api_ts(p_text text)
returns timestamptz
language plpgsql stable
set search_path = ''
as $$
begin
  if p_text is null or p_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]{1,6})?)?(Z|[+-][0-9]{2}:[0-9]{2})$' then
    return null;
  end if;
  return p_text::timestamptz;
exception when data_exception then
  return null;
end $$;

create or replace function private.agenda_api_date(p_text text)
returns date
language plpgsql stable
set search_path = ''
as $$
begin
  if p_text is null or p_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then return null; end if;
  return p_text::date;
exception when data_exception then
  return null;
end $$;

create or replace function private.agenda_api_uuid(p_text text)
returns uuid
language sql immutable
set search_path = ''
as $$
  select case when p_text ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then p_text::uuid end;
$$;

-- Um evento de sincronização de entrada. O payload é mínimo (o CHECK da tabela só aceita contagens e ids do iMed) e o
-- código de erro é só um código. Evento repetido (mesmo id externo) não grava de novo.
create or replace function private.agenda_api_event(p_integration uuid, p_clinic uuid, p_action text, p_event text,
                                                    p_status text, p_error text, p_payload jsonb)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_payload jsonb := coalesce(p_payload, '{}'::jsonb);
begin
  insert into agenda.sync_events (integration_id, clinic_id, direction, action, external_event_id, payload_hash, payload,
                                  status, error_code)
  values (p_integration, p_clinic, 'entrada', p_action, p_event,
          encode(extensions.digest(v_payload::text, 'sha256'), 'hex'), v_payload, p_status,
          case when p_error ~ '^[a-z][a-z0-9_]{1,39}$' then p_error when p_error is not null then 'erro' end)
  on conflict (integration_id, direction, (coalesce(external_event_id, payload_hash))) do nothing;
end $$;

-- Retenção: eventos de sincronização com mais de 90 dias saem (em lotes; chamada 1 vez por dia pelo pg_cron).
create or replace function private.agenda_sync_retencao()
returns integer
language plpgsql
set search_path = ''
as $$
declare
  v integer;
begin
  delete from agenda.sync_events where ctid in (
    select ctid from agenda.sync_events where created_at < now() - interval '90 days' limit 20000);
  get diagnostics v = row_count;
  return v;
end $$;

/* ===================== 5. As ações da API (private; quem chama é agenda_api_call, já com a integração conferida) ===================== */

-- status: como está a ligação e a última foto aceita de cada recurso espelhado.
create or replace function private.agenda_api_status(p_integration uuid)
returns jsonb
language sql stable
set search_path = ''
as $$
  select jsonb_build_object('status', 'ok', 'name', i.name, 'environment', i.environment, 'scopes', to_jsonb(i.scopes),
           'server_time', now(), 'health', private.agenda_integration_health(i.last_seen_at, i.last_ok_at),
           'last_ok_at', i.last_ok_at,
           'resources', coalesce((select jsonb_agg(jsonb_build_object('resource_id', r.id, 'name', r.name, 'seq', s.seq,
                                                                      'applied_at', s.applied_at) order by lower(r.name), r.id)
                                  from agenda.resources r
                                  left join agenda.snapshot_seq s on s.resource_id = r.id and s.integration_id = i.id
                                  where r.integration_id = i.id and r.authority = 'externa' and r.archived_at is null),
                                 '[]'::jsonb))
  from agenda.integrations i where i.id = p_integration;
$$;

-- disponibilidade: sem nada no corpo, a lista de recursos e exames da clínica (ids e nomes); com procedure_id, os
-- horários livres pelo motor da agenda (o mesmo da página do local), no máximo 31 dias e 2000 linhas.
create or replace function private.agenda_api_disponibilidade(p_clinic uuid, p_body jsonb)
returns jsonb
language plpgsql stable
set search_path = ''
as $$
declare
  v_proc uuid;
  v_tz text;
  v_from date;
  v_to date;
  v_slots jsonb;
begin
  if private.agenda_unknown_keys(p_body, array['procedure_id', 'from', 'to']) then
    return jsonb_build_object('status', 'invalid', 'field', 'body');
  end if;
  if not exists (select 1 from agenda.unit_settings u where u.clinic_id = p_clinic) then
    return jsonb_build_object('status', 'agenda_not_started');
  end if;
  if p_body = '{}'::jsonb then
    return jsonb_build_object('status', 'ok',
      'resources', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'kind', r.kind,
                                                                 'authority', r.authority) order by lower(r.name), r.id)
                             from agenda.resources r
                             where r.clinic_id = p_clinic and r.active and r.archived_at is null), '[]'::jsonb),
      'procedures', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'exam_code', p.exam_code,
                                                                  'duration_min', p.duration_min) order by lower(p.name), p.id)
                              from agenda.procedures p
                              where p.clinic_id = p_clinic and p.active and p.archived_at is null), '[]'::jsonb));
  end if;
  v_proc := private.agenda_api_uuid(p_body ->> 'procedure_id');
  if v_proc is null then return jsonb_build_object('status', 'invalid', 'field', 'procedure_id'); end if;
  if not exists (select 1 from agenda.procedures p
                 where p.id = v_proc and p.clinic_id = p_clinic and p.active and p.archived_at is null) then
    return jsonb_build_object('status', 'not_found');
  end if;
  select c.timezone into v_tz from public.clinics c where c.id = p_clinic;
  if p_body ? 'from' then
    v_from := private.agenda_api_date(p_body ->> 'from');
    if v_from is null then return jsonb_build_object('status', 'invalid', 'field', 'from'); end if;
  else
    v_from := (now() at time zone v_tz)::date;
  end if;
  if p_body ? 'to' then
    v_to := private.agenda_api_date(p_body ->> 'to');
    if v_to is null then return jsonb_build_object('status', 'invalid', 'field', 'to'); end if;
  else
    v_to := v_from + 6;
  end if;
  if v_to < v_from or v_to - v_from > 30 then return jsonb_build_object('status', 'invalid', 'field', 'to'); end if;
  select jsonb_agg(jsonb_build_object('starts_at', q.slot_start, 'ends_at', q.slot_end) order by q.slot_start)
    into v_slots
  from (select s.slot_start, s.slot_end from private.agenda_free_starts(p_clinic, v_proc, v_from, v_to, now()) s
        order by 1 limit 2001) q;
  return jsonb_build_object('status', 'ok', 'procedure_id', v_proc, 'from', v_from, 'to', v_to, 'timezone', v_tz,
           'truncated', coalesce(jsonb_array_length(v_slots), 0) > 2000,
           'slots', case when coalesce(jsonb_array_length(v_slots), 0) > 2000 then v_slots - 2000
                         else coalesce(v_slots, '[]'::jsonb) end);
end $$;

-- ocupacao: a FOTO dos horários ocupados de UM recurso em [from, to), mandada pelo sistema da clínica. Só vale para
-- recurso em que o sistema da clínica manda (authority 'externa' desta integração) e com uma vaga só.
--   1. foto mais velha que a última aceita (número de sequência) é recusada, sem mexer em nada;
--   2. o que sumiu da foto (e estava inteiro dentro do intervalo) é liberado e a referência vira lápide;
--   3. o que mudou de horário é solto e gravado de novo; o que continua igual não é tocado;
--   4. cada linha nova é CONFERIDA antes de gravar: se bate num horário já tomado no iMed (agendamento, balcão ou
--      bloqueio), ela NÃO entra, abre um conflito "divergencia_externa" e o resto da foto segue (nunca por exceção, e
--      o agendamento do paciente fica intacto).
-- Nenhum dado de paciente: external_id é o identificador que o sistema da clínica dá ao horário.
create or replace function private.agenda_api_ocupacao(p_integration uuid, p_clinic uuid, p_body jsonb, p_event text)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_res uuid := private.agenda_api_uuid(p_body ->> 'resource_id');
  v_from timestamptz := private.agenda_api_ts(p_body ->> 'from');
  v_to timestamptz := private.agenda_api_ts(p_body ->> 'to');
  v_seq bigint;
  v_cur bigint;
  v_win tstzrange;
  v_eids text[];
  v_s timestamptz[];
  v_e timestamptz[];
  v_ver bigint[];
  v_bad bigint;
  r agenda.resources;
  o record;
  b record;
  v_ref bigint;
  v_occ bigint;
  v_need tstzrange;
  v_col record;
  v_req uuid;
  v_det jsonb;
  v_applied integer := 0;
  v_unchanged integer := 0;
  v_moved integer := 0;
  v_released integer := 0;
  v_conf text[] := '{}';
  v_payload jsonb;
begin
  if private.agenda_unknown_keys(p_body, array['resource_id', 'seq', 'from', 'to', 'busy']) then
    return jsonb_build_object('status', 'invalid', 'field', 'body');
  end if;
  if v_res is null then return jsonb_build_object('status', 'invalid', 'field', 'resource_id'); end if;
  v_seq := case when jsonb_typeof(p_body -> 'seq') = 'number' and (p_body ->> 'seq') ~ '^[0-9]{1,18}$'
                 then (p_body ->> 'seq')::bigint end;
  if v_seq is null or v_seq < 1 then return jsonb_build_object('status', 'invalid', 'field', 'seq'); end if;
  if v_from is null then return jsonb_build_object('status', 'invalid', 'field', 'from'); end if;
  if v_to is null or v_to <= v_from or v_to - v_from > interval '62 days' then
    return jsonb_build_object('status', 'invalid', 'field', 'to');
  end if;
  if jsonb_typeof(p_body -> 'busy') is distinct from 'array' or jsonb_array_length(p_body -> 'busy') > 500 then
    return jsonb_build_object('status', 'invalid', 'field', 'busy');
  end if;
  v_win := tstzrange(v_from, v_to, '[)');

  -- as linhas da foto, conferidas uma a uma (a primeira fora do formato reprova a foto inteira, sem gravar nada)
  select array_agg(x.eid order by x.n), array_agg(x.s order by x.n), array_agg(x.e order by x.n),
         array_agg(x.ver order by x.n), min(x.n) filter (where x.bad)
    into v_eids, v_s, v_e, v_ver, v_bad
  from (select t.n, t.v ->> 'external_id' as eid, y.s, y.e,
               case when (t.v ->> 'version') ~ '^[0-9]{1,18}$' then (t.v ->> 'version')::bigint end as ver,
               (jsonb_typeof(t.v) <> 'object'
                or private.agenda_unknown_keys(t.v, array['external_id', 'starts_at', 'ends_at', 'version'])
                or jsonb_typeof(t.v -> 'external_id') is distinct from 'string'
                or char_length(t.v ->> 'external_id') not between 1 and 120 or (t.v ->> 'external_id') ~ '[[:cntrl:]]'
                or y.s is null or y.e is null or y.e <= y.s or y.s < v_from or y.e > v_to
                or (t.v ? 'version' and (jsonb_typeof(t.v -> 'version') <> 'number' or (t.v ->> 'version') !~ '^[0-9]{1,18}$'))
               ) as bad
        from jsonb_array_elements(p_body -> 'busy') with ordinality t(v, n)
        cross join lateral (select private.agenda_api_ts(t.v ->> 'starts_at') as s,
                                   private.agenda_api_ts(t.v ->> 'ends_at') as e) y) x;
  if v_bad is not null then
    return jsonb_build_object('status', 'invalid', 'field', 'busy', 'index', v_bad - 1);
  end if;
  v_eids := coalesce(v_eids, '{}');
  v_s := coalesce(v_s, '{}');
  v_e := coalesce(v_e, '{}');
  v_ver := coalesce(v_ver, '{}');
  if (select count(*) <> count(distinct q.eid) from unnest(v_eids) q(eid)) then
    return jsonb_build_object('status', 'invalid', 'field', 'busy', 'reason', 'duplicate_external_id');
  end if;
  if exists (select 1 from (select q.s, lag(q.e) over (order by q.s, q.e) as anterior from unnest(v_s, v_e) q(s, e)) z
             where z.anterior > z.s) then
    return jsonb_build_object('status', 'invalid', 'field', 'busy', 'reason', 'overlap');
  end if;

  -- §3.2: trava compartilhada da configuração, depois a do recurso; reserva vencida sai do caminho
  perform private.agenda_lock_config(p_clinic, false);
  if not exists (select 1 from agenda.unit_settings u where u.clinic_id = p_clinic) then
    return jsonb_build_object('status', 'agenda_not_started');
  end if;
  select * into r from agenda.resources x where x.id = v_res and x.clinic_id = p_clinic and x.archived_at is null;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  if r.authority <> 'externa' or r.integration_id is distinct from p_integration then
    return jsonb_build_object('status', 'resource_not_external');
  end if;
  if not r.active then return jsonb_build_object('status', 'resource_inactive'); end if;
  if r.capacity <> 1 then return jsonb_build_object('status', 'capacity_not_supported'); end if;
  perform private.agenda_lock_resources(array[v_res]);
  perform private.agenda_release_expired(array[v_res]);

  -- o portão da sequência, atômico: só passa a foto mais nova que a última aceita
  insert into agenda.snapshot_seq as q (integration_id, resource_id, seq, applied_at)
  values (p_integration, v_res, v_seq, now())
  on conflict (integration_id, resource_id) do update set seq = excluded.seq, applied_at = excluded.applied_at
  where q.seq < excluded.seq
  returning q.seq into v_cur;
  if not found then
    select q.seq into v_cur from agenda.snapshot_seq q where q.integration_id = p_integration and q.resource_id = v_res;
    perform private.agenda_api_event(p_integration, p_clinic, 'ocupacao', p_event, 'ignorado_antigo', 'stale_snapshot',
              jsonb_build_object('resource_id', v_res, 'seq', v_seq, 'current_seq', v_cur));
    return jsonb_build_object('status', 'stale_snapshot', 'current_seq', v_cur);
  end if;

  -- 2. sumiu da foto: libera e vira lápide (só o que estava inteiro dentro do intervalo da foto)
  for o in
    select oc.id, e.id as ref_id
    from agenda.occupancy oc join agenda.external_refs e on e.id = oc.external_ref_id
    where oc.resource_id = v_res and oc.active and e.integration_id = p_integration and e.object_type = 'ocupado'
      and oc.during <@ v_win and not (e.external_id = any (v_eids))
    order by oc.id
  loop
    update agenda.occupancy oc set active = false, released_at = now(), release_reason = 'removido' where oc.id = o.id;
    update agenda.external_refs e set tombstone = true, local_id = null, last_event_at = now() where e.id = o.ref_id;
    v_released := v_released + 1;
  end loop;

  -- 3. está na foto, mas em outro horário (ou veio de outro recurso): solta o antigo antes de gravar o novo
  for o in
    select oc.id, e.id as ref_id
    from unnest(v_eids, v_s, v_e) q(eid, s, e)
    join agenda.external_refs e on e.integration_id = p_integration and e.object_type = 'ocupado' and e.external_id = q.eid
    join agenda.occupancy oc on oc.external_ref_id = e.id and oc.active
    where oc.resource_id <> v_res or oc.during <> tstzrange(q.s, q.e, '[)')
    order by oc.id
  loop
    update agenda.occupancy oc set active = false, released_at = now(), release_reason = 'corrigido' where oc.id = o.id;
    update agenda.external_refs e set local_id = null where e.id = o.ref_id;
    v_moved := v_moved + 1;
  end loop;

  -- 4. cada linha da foto: a referência (nova, de volta da lápide ou a mesma) e, se o horário está livre, a ocupação
  for b in select q.eid, q.s, q.e, q.ver from unnest(v_eids, v_s, v_e, v_ver) q(eid, s, e, ver) order by q.s, q.eid loop
    insert into agenda.external_refs as e (integration_id, clinic_id, object_type, external_id, external_version,
                                           last_event_at, tombstone)
    values (p_integration, p_clinic, 'ocupado', b.eid, b.ver, now(), false)
    on conflict (integration_id, object_type, external_id) do update
      set external_version = coalesce(excluded.external_version, e.external_version), last_event_at = now(),
          tombstone = false
    returning e.id into v_ref;
    if exists (select 1 from agenda.occupancy oc where oc.external_ref_id = v_ref and oc.active) then
      v_unchanged := v_unchanged + 1;
      continue;
    end if;
    v_need := tstzrange(b.s, b.e, '[)');
    select oc.kind, oc.item_id into v_col
    from agenda.occupancy oc
    where oc.resource_id = v_res and oc.active and oc.during && v_need
    order by (oc.kind = 'agendamento') desc, oc.id limit 1;
    if found then
      v_det := jsonb_build_object('integration_id', p_integration, 'resource_id', v_res, 'external_ref_id', v_ref,
                                  'starts_at', b.s, 'ends_at', b.e, 'colide_com', v_col.kind);
      if v_col.item_id is not null then
        select i.request_id into v_req from agenda.appointment_items i where i.id = v_col.item_id;
        insert into agenda.conflicts (clinic_id, kind, request_id, item_id, details)
        values (p_clinic, 'divergencia_externa', v_req, v_col.item_id, v_det)
        on conflict (kind, item_id) where status in ('aberto', 'em_andamento') and item_id is not null do nothing;
      elsif not exists (select 1 from agenda.conflicts c
                        where c.clinic_id = p_clinic and c.kind = 'divergencia_externa' and c.item_id is null
                          and c.status in ('aberto', 'em_andamento') and c.details ->> 'external_ref_id' = v_ref::text) then
        insert into agenda.conflicts (clinic_id, kind, details) values (p_clinic, 'divergencia_externa', v_det);
      end if;
      v_conf := v_conf || b.eid;
      continue;
    end if;
    insert into agenda.occupancy (clinic_id, resource_id, kind, seats, during, external_ref_id)
    values (p_clinic, v_res, 'ocupado', int4range(1, 2), v_need, v_ref)
    returning id into v_occ;
    update agenda.external_refs e set local_id = v_occ::text where e.id = v_ref;
    v_applied := v_applied + 1;
  end loop;

  v_payload := jsonb_build_object('resource_id', v_res, 'seq', v_seq, 'received', cardinality(v_eids), 'applied', v_applied,
                                  'unchanged', v_unchanged, 'moved', v_moved, 'released', v_released,
                                  'conflicts', cardinality(v_conf));
  perform private.agenda_api_event(p_integration, p_clinic, 'ocupacao', p_event,
            case when cardinality(v_conf) > 0 then 'conflito' else 'aplicado' end, null, v_payload);
  if v_applied + v_moved + v_released + cardinality(v_conf) > 0 then
    -- a trilha só quando a foto mudou alguma coisa (foto igual à anterior, a cada minuto, não enche a trilha)
    perform private.agenda_audit(p_clinic, 'api', 'ocupacao.espelhar', 'resource', v_res::text, null, v_payload - 'resource_id');
    perform private.agenda_touch(p_clinic);
  end if;
  return jsonb_build_object('status', 'ok', 'seq', v_seq, 'applied', v_applied, 'unchanged', v_unchanged, 'moved', v_moved,
                            'released', v_released, 'conflicts', to_jsonb(v_conf));
end $$;

-- bloqueio_criar: fecha um horário (de um recurso ou da unidade inteira) pelo MESMO caminho do painel
-- (private.agenda_block_add_int): nunca passa por cima de agendamento nem de ocupado (has_appointments). O motivo é um
-- CÓDIGO (bloqueio, manutencao, feriado, folga), nunca texto livre. Repetir o mesmo external_id com os mesmos dados
-- devolve o mesmo bloqueio; com dados diferentes, é recusado (remova e crie de novo).
create or replace function private.agenda_api_bloqueio_criar(p_integration uuid, p_clinic uuid, p_body jsonb, p_event text)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_eid text := p_body ->> 'external_id';
  v_res uuid;
  v_s timestamptz := private.agenda_api_ts(p_body ->> 'starts_at');
  v_e timestamptz := private.agenda_api_ts(p_body ->> 'ends_at');
  v_kind text := coalesce(p_body ->> 'reason', 'bloqueio');
  v_ref agenda.external_refs;
  v_b public.clinic_blocks;
  v_r jsonb;
  v_block uuid;
begin
  if private.agenda_unknown_keys(p_body, array['external_id', 'resource_id', 'starts_at', 'ends_at', 'reason']) then
    return jsonb_build_object('status', 'invalid', 'field', 'body');
  end if;
  if jsonb_typeof(p_body -> 'external_id') is distinct from 'string' or char_length(v_eid) not between 1 and 120
     or v_eid ~ '[[:cntrl:]]' then
    return jsonb_build_object('status', 'invalid', 'field', 'external_id');
  end if;
  if p_body ? 'resource_id' and jsonb_typeof(p_body -> 'resource_id') <> 'null' then
    v_res := private.agenda_api_uuid(p_body ->> 'resource_id');
    if v_res is null then return jsonb_build_object('status', 'invalid', 'field', 'resource_id'); end if;
  end if;
  if v_s is null then return jsonb_build_object('status', 'invalid', 'field', 'starts_at'); end if;
  if v_e is null then return jsonb_build_object('status', 'invalid', 'field', 'ends_at'); end if;
  if v_kind not in ('bloqueio', 'manutencao', 'feriado', 'folga') then
    return jsonb_build_object('status', 'invalid', 'field', 'reason');
  end if;

  select * into v_ref from agenda.external_refs e
  where e.integration_id = p_integration and e.object_type = 'bloqueio' and e.external_id = v_eid;
  if found and not v_ref.tombstone and v_ref.local_id is not null then
    select * into v_b from public.clinic_blocks x where x.id = v_ref.local_id::uuid and x.removed_at is null;
    if found then
      if v_b.starts_at = v_s and v_b.ends_at = v_e and v_b.resource_id is not distinct from v_res and v_b.kind = v_kind then
        perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_criar', p_event, 'duplicado', null,
                  jsonb_build_object('block_id', v_b.id));
        return jsonb_build_object('status', 'ok', 'id', v_b.id, 'duplicate', true);
      end if;
      perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_criar', p_event, 'conflito', 'external_id_conflict',
                jsonb_build_object('block_id', v_b.id));
      return jsonb_build_object('status', 'external_id_conflict', 'id', v_b.id);
    end if;
  end if;

  v_r := private.agenda_block_add_int(p_clinic, v_res, v_s, v_e, v_kind, null, 'api');
  if coalesce(v_r ->> 'status', '') <> 'ok' then
    if v_r ->> 'status' = 'has_appointments' then
      perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_criar', p_event, 'conflito', 'has_appointments',
                jsonb_build_object('appointments', jsonb_array_length(coalesce(v_r -> 'items', '[]'::jsonb)),
                                   'busy', coalesce((v_r ->> 'busy')::integer, 0)));
      return jsonb_build_object('status', 'has_appointments',
               'appointments', jsonb_array_length(coalesce(v_r -> 'items', '[]'::jsonb)),
               'busy', coalesce((v_r ->> 'busy')::integer, 0));
    end if;
    perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_criar', p_event, 'erro', v_r ->> 'status', null);
    return jsonb_build_object('status', case when v_r ->> 'status' ~ '^[a-z][a-z0-9_]{1,39}$' then v_r ->> 'status' else 'error' end);
  end if;
  v_block := (v_r ->> 'id')::uuid;
  insert into agenda.external_refs as e (integration_id, clinic_id, object_type, external_id, local_id, last_event_at, tombstone)
  values (p_integration, p_clinic, 'bloqueio', v_eid, v_block::text, now(), false)
  on conflict (integration_id, object_type, external_id) do update
    set local_id = excluded.local_id, tombstone = false, last_event_at = now();
  perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_criar', p_event, 'aplicado', null,
            jsonb_build_object('block_id', v_block));
  return jsonb_build_object('status', 'ok', 'id', v_block);
end $$;

-- bloqueio_remover: reabre o horário que esta integração fechou (pelo external_id). Remover de novo não é erro.
create or replace function private.agenda_api_bloqueio_remover(p_integration uuid, p_clinic uuid, p_body jsonb, p_event text)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_eid text := p_body ->> 'external_id';
  v_ref agenda.external_refs;
  v_r jsonb;
begin
  if private.agenda_unknown_keys(p_body, array['external_id']) then
    return jsonb_build_object('status', 'invalid', 'field', 'body');
  end if;
  if jsonb_typeof(p_body -> 'external_id') is distinct from 'string' or char_length(v_eid) not between 1 and 120
     or v_eid ~ '[[:cntrl:]]' then
    return jsonb_build_object('status', 'invalid', 'field', 'external_id');
  end if;
  select * into v_ref from agenda.external_refs e
  where e.integration_id = p_integration and e.object_type = 'bloqueio' and e.external_id = v_eid;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  if v_ref.tombstone or v_ref.local_id is null then
    perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_remover', p_event, 'duplicado', null, null);
    return jsonb_build_object('status', 'ok', 'removed', false);
  end if;
  -- (not_found aqui = o bloqueio já tinha sido reaberto pelo painel: a referência vira lápide do mesmo jeito)
  v_r := private.agenda_block_remove_int(v_ref.local_id::uuid, 'api');
  update agenda.external_refs e set tombstone = true, local_id = null, last_event_at = now() where e.id = v_ref.id;
  perform private.agenda_api_event(p_integration, p_clinic, 'bloqueio_remover', p_event, 'aplicado', null,
            jsonb_build_object('block_id', v_ref.local_id::uuid));
  return jsonb_build_object('status', 'ok', 'removed', coalesce(v_r ->> 'status', '') = 'ok');
end $$;

/* ===================== 6. A porta da API (só o servidor) ===================== */

-- A Edge Function agenda-api chama esta função com a chave secreta do projeto. Ela manda o prefixo e o SHA-256 do
-- segredo da chave da integração (nunca o segredo) e a função confere TUDO aqui dentro:
--   1. o papel é service_role (anon e authenticated não executam, e se executassem levavam "forbidden");
--   2. a chave: prefixo e resumo conferidos na MESMA consulta, contra a chave principal ou a segunda (prefixo
--      desconhecido, segredo errado e integração revogada dão a mesma resposta, "unauthorized", sem gravar nada);
--      pausada = "forbidden", também sem gravar nada;
--   3. limite de 120 chamadas por minuto por integração (agenda.rate_counters);
--   4. o escopo da ação;
--   5. nas ações que gravam: a chave de repetição (agenda.idempotency). Mesma chave e mesmo corpo = a mesma resposta
--      guardada; mesma chave com outro corpo = idempotency_conflict;
--   6. a clínica vem SEMPRE da integração, nunca do corpo; a marca de origem vira 'api' e volta ao que era no fim.
-- Erro inesperado numa ação não derruba a chamada: tudo o que a ação fez é desfeito, a resposta é "error" (só o
-- código do banco, sem mensagem) e a chave de repetição é liberada para a nova tentativa.
create or replace function public.agenda_api_call(p_prefix text, p_secret_hash text, p_action text, p_body jsonb, p_idem text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_prev text := coalesce(current_setting('imed.origin', true), '');
  v_i agenda.integrations;
  v_body jsonb := coalesce(p_body, '{}'::jsonb);
  v_scope text;
  v_write boolean := false;
  v_key uuid;
  v_fp text;
  v_idem agenda.idempotency;
  v_n integer;
  v_state text;
  v_out jsonb;
begin
  if coalesce(auth.role(), '') <> 'service_role' then return jsonb_build_object('status', 'forbidden'); end if;
  select * into v_i from agenda.integrations i
  where (i.key_prefix = coalesce(p_prefix, '') and i.key_hash = coalesce(p_secret_hash, ''))
     or (i.key2_prefix = coalesce(p_prefix, '') and i.key2_hash = coalesce(p_secret_hash, ''))
  limit 1;
  if not found or v_i.status = 'revogada' then return jsonb_build_object('status', 'unauthorized'); end if;
  if v_i.status <> 'ativa' then return jsonb_build_object('status', 'forbidden', 'reason', 'paused'); end if;

  insert into agenda.rate_counters as rc (key, window_start, n)
  values ('agenda_api:' || v_i.id::text, date_trunc('minute', now()), 1)
  on conflict (key, window_start) do update set n = rc.n + 1
  returning rc.n into v_n;

  v_scope := case p_action when 'status' then 'status:ler'
                           when 'disponibilidade' then 'disponibilidade:ler'
                           when 'ocupacao' then 'ocupacao:espelhar'
                           when 'bloqueio_criar' then 'bloqueios:escrever'
                           when 'bloqueio_remover' then 'bloqueios:escrever' end;
  if v_n > 120 then
    v_out := jsonb_build_object('status', 'rate_limited', 'retry_after', greatest(1, 60 - extract(second from clock_timestamp())::integer));
  elsif p_action like 'agendamento\_%' or p_action = 'eventos' then
    v_out := jsonb_build_object('status', 'not_implemented');       -- fase 6.1b
  elsif v_scope is null then
    v_out := jsonb_build_object('status', 'unknown_action');
  elsif not (v_scope = any (v_i.scopes)) then
    v_out := jsonb_build_object('status', 'forbidden', 'reason', 'scope', 'scope', v_scope);
  elsif jsonb_typeof(v_body) <> 'object' then
    v_out := jsonb_build_object('status', 'invalid', 'field', 'body');
  else
    v_write := p_action in ('ocupacao', 'bloqueio_criar', 'bloqueio_remover');
    if v_write then
      v_key := private.agenda_api_uuid(p_idem);
      if v_key is null then
        v_write := false;
        v_out := jsonb_build_object('status', 'invalid', 'field', 'idempotency_key');
      else
        -- as escritas de uma integração entram uma de cada vez (a segunda com a mesma chave espera e lê a resposta)
        perform 1 from agenda.integrations i where i.id = v_i.id for no key update;
        v_fp := encode(extensions.digest(p_action || ':' || v_body::text, 'sha256'), 'hex');
        insert into agenda.idempotency (scope, actor, key, fingerprint) values ('agenda_api', v_i.id::text, v_key, v_fp)
        on conflict (scope, actor, key) do nothing;
        if not found then
          v_write := false;
          select * into v_idem from agenda.idempotency x
          where x.scope = 'agenda_api' and x.actor = v_i.id::text and x.key = v_key;
          if v_idem.fingerprint <> v_fp then
            v_out := jsonb_build_object('status', 'idempotency_conflict');
          else
            v_out := coalesce(v_idem.result, jsonb_build_object('status', 'error')) || jsonb_build_object('replay', true);
          end if;
        end if;
      end if;
    end if;
    if v_out is null then
      begin
        perform set_config('imed.origin', 'api', true);
        perform set_config('imed.integration', v_i.id::text, true);
        if p_action = 'status' then
          v_out := private.agenda_api_status(v_i.id);
        elsif p_action = 'disponibilidade' then
          v_out := private.agenda_api_disponibilidade(v_i.clinic_id, v_body);
        elsif p_action = 'ocupacao' then
          v_out := private.agenda_api_ocupacao(v_i.id, v_i.clinic_id, v_body, v_key::text);
        elsif p_action = 'bloqueio_criar' then
          v_out := private.agenda_api_bloqueio_criar(v_i.id, v_i.clinic_id, v_body, v_key::text);
        else
          v_out := private.agenda_api_bloqueio_remover(v_i.id, v_i.clinic_id, v_body, v_key::text);
        end if;
        perform set_config('imed.integration', '', true);
        perform set_config('imed.origin', v_prev, true);
      exception when others then
        -- (a marca de origem volta sozinha ao que era: o que o bloco fez foi desfeito, inclusive o set_config)
        get stacked diagnostics v_state = returned_sqlstate;
        v_out := jsonb_build_object('status', 'error', 'code', v_state);
      end;
      if v_write then
        if v_out ->> 'status' = 'error' then
          delete from agenda.idempotency x where x.scope = 'agenda_api' and x.actor = v_i.id::text and x.key = v_key;
        else
          update agenda.idempotency x set result = v_out
          where x.scope = 'agenda_api' and x.actor = v_i.id::text and x.key = v_key;
        end if;
      end if;
    end if;
  end if;

  update agenda.integrations i
  set last_seen_at = now(),
      last_ok_at = case when v_out ->> 'status' = 'ok' then now() else i.last_ok_at end,
      last_error_at = case when v_out ->> 'status' = 'ok' then i.last_error_at else now() end,
      last_error_code = case when v_out ->> 'status' = 'ok' then i.last_error_code
                             when v_out ->> 'status' ~ '^[a-z][a-z0-9_]{1,39}$' then v_out ->> 'status' else 'erro' end
  where i.id = v_i.id;
  return v_out;
end $$;

/* ===================== 7. O painel da clínica (aba Integração) ===================== */

-- A lista da aba: as integrações (SEM o resumo da chave: só o prefixo), a saúde de cada uma, quantos eventos de cada
-- resultado nas últimas 24 h, os recursos com quem manda em cada um e os 20 últimos eventos (sem o payload).
create or replace function public.agenda_integration_list(p_clinic uuid)
returns jsonb
language plpgsql stable
security definer
set search_path = ''
as $$
begin
  if private.agenda_actor(p_clinic, 'integracao.gerenciar', 'imed.clinicas.configurar') is null then
    return jsonb_build_object('status', 'forbidden');
  end if;
  return jsonb_build_object('status', 'ok', 'max', 5,
    'integrations', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', i.id, 'name', i.name, 'environment', i.environment, 'scopes', to_jsonb(i.scopes), 'status', i.status,
               'key_prefix', i.key_prefix, 'key2_prefix', i.key2_prefix,
               'health', private.agenda_integration_health(i.last_seen_at, i.last_ok_at),
               'last_ok_at', i.last_ok_at, 'last_seen_at', i.last_seen_at, 'last_error_at', i.last_error_at,
               'last_error_code', i.last_error_code, 'created_at', i.created_at, 'revoked_at', i.revoked_at,
               'events_24h', coalesce((select jsonb_object_agg(q.status, q.n)
                                       from (select s.status, count(*) as n from agenda.sync_events s
                                             where s.integration_id = i.id and s.created_at > now() - interval '24 hours'
                                             group by s.status) q), '{}'::jsonb))
             order by (i.status = 'revogada'), i.created_at, i.id)
      from agenda.integrations i where i.clinic_id = p_clinic), '[]'::jsonb),
    'resources', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'kind', r.kind, 'capacity', r.capacity,
                                          'active', r.active, 'authority', r.authority, 'integration_id', r.integration_id)
             order by lower(r.name), r.id)
      from agenda.resources r where r.clinic_id = p_clinic and r.archived_at is null), '[]'::jsonb),
    'events', coalesce((
      select jsonb_agg(jsonb_build_object('at', q.created_at, 'integration_id', q.integration_id, 'direction', q.direction,
                                          'action', q.action, 'status', q.status, 'error_code', q.error_code)
             order by q.created_at desc, q.id desc)
      from (select s.id, s.created_at, s.integration_id, s.direction, s.action, s.status, s.error_code
            from agenda.sync_events s where s.clinic_id = p_clinic
            order by s.created_at desc, s.id desc limit 20) q), '[]'::jsonb));
end $$;

-- Criar a integração. A chave inteira (imed_<prod|teste>_<prefixo>_<segredo>) sai SÓ nesta resposta: o banco guarda o
-- prefixo e o SHA-256 do segredo. No máximo 5 integrações não revogadas por clínica.
create or replace function public.agenda_integration_create(p_clinic uuid, p_name text, p_environment text, p_scopes text[])
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_origin text := private.agenda_actor(p_clinic, 'integracao.gerenciar', 'imed.clinicas.configurar');
  v_name text := btrim(coalesce(p_name, ''));
  v_scopes text[] := array(select distinct s from unnest(coalesce(p_scopes, '{}'::text[])) s where s is not null order by 1);
  v_prefix text;
  v_secret text;
  v_id uuid;
begin
  if v_origin is null then return jsonb_build_object('status', 'forbidden'); end if;
  if char_length(v_name) not between 2 and 80 or v_name ~ '[[:cntrl:]]' then
    return jsonb_build_object('status', 'invalid', 'field', 'name');
  end if;
  if p_environment is null or p_environment not in ('producao', 'teste') then
    return jsonb_build_object('status', 'invalid', 'field', 'environment');
  end if;
  if cardinality(v_scopes) = 0 or not (v_scopes <@ array['disponibilidade:ler', 'agendamentos:escrever', 'bloqueios:escrever',
                                                        'ocupacao:espelhar', 'status:ler']) then
    return jsonb_build_object('status', 'invalid', 'field', 'scopes');
  end if;
  perform private.agenda_lock_config(p_clinic, true);
  if not exists (select 1 from public.clinics c where c.id = p_clinic) then return jsonb_build_object('status', 'not_found'); end if;
  if (select count(*) from agenda.integrations i where i.clinic_id = p_clinic and i.status <> 'revogada') >= 5 then
    return jsonb_build_object('status', 'limit_reached', 'max', 5);
  end if;
  if exists (select 1 from agenda.integrations i
             where i.clinic_id = p_clinic and i.status <> 'revogada' and lower(i.name) = lower(v_name)) then
    return jsonb_build_object('status', 'name_taken');
  end if;
  select k.p_prefix, k.p_secret into v_prefix, v_secret from private.agenda_integration_new_key() k;
  insert into agenda.integrations (clinic_id, name, environment, scopes, key_prefix, key_hash, created_by, updated_by)
  values (p_clinic, v_name, p_environment, v_scopes, v_prefix, encode(extensions.digest(v_secret, 'sha256'), 'hex'),
          auth.uid(), auth.uid())
  returning id into v_id;
  perform private.agenda_audit(p_clinic, v_origin, 'integracao.criar', 'integration', v_id::text, null,
    jsonb_build_object('environment', p_environment, 'scopes', to_jsonb(v_scopes)));
  perform private.agenda_touch(p_clinic);
  return jsonb_build_object('status', 'ok', 'id', v_id, 'key_prefix', v_prefix,
           'key', 'imed_' || case p_environment when 'producao' then 'prod' else 'teste' end || '_' || v_prefix || '_' || v_secret);
end $$;

-- Trocar a chave sem parada, passo 1: cria a SEGUNDA chave (aparece uma vez só). A antiga continua valendo até o
-- passo 2. Pedir de novo antes de concluir troca a segunda chave por outra (a anterior, que ninguém instalou, some).
create or replace function public.agenda_integration_rotate(p_integration uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_i agenda.integrations;
  v_origin text;
  v_prefix text;
  v_secret text;
begin
  select * into v_i from agenda.integrations i where i.id = p_integration;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  v_origin := private.agenda_actor(v_i.clinic_id, 'integracao.gerenciar', 'imed.clinicas.configurar');
  if v_origin is null then return jsonb_build_object('status', 'forbidden'); end if;
  select * into v_i from agenda.integrations i where i.id = p_integration for no key update;
  if v_i.status = 'revogada' then return jsonb_build_object('status', 'revoked'); end if;
  select k.p_prefix, k.p_secret into v_prefix, v_secret from private.agenda_integration_new_key() k;
  update agenda.integrations i
  set key2_prefix = v_prefix, key2_hash = encode(extensions.digest(v_secret, 'sha256'), 'hex'),
      updated_at = now(), updated_by = auth.uid()
  where i.id = p_integration;
  perform private.agenda_audit(v_i.clinic_id, v_origin, 'integracao.chave_nova', 'integration', p_integration::text, null, null);
  perform private.agenda_touch(v_i.clinic_id);
  return jsonb_build_object('status', 'ok', 'id', p_integration, 'key_prefix', v_prefix,
           'key', 'imed_' || case v_i.environment when 'producao' then 'prod' else 'teste' end || '_' || v_prefix || '_' || v_secret);
end $$;

-- Trocar a chave sem parada, passo 2: a segunda chave vira a principal e a antiga para de valer na hora.
create or replace function public.agenda_integration_rotate_finish(p_integration uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_i agenda.integrations;
  v_origin text;
begin
  select * into v_i from agenda.integrations i where i.id = p_integration;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  v_origin := private.agenda_actor(v_i.clinic_id, 'integracao.gerenciar', 'imed.clinicas.configurar');
  if v_origin is null then return jsonb_build_object('status', 'forbidden'); end if;
  select * into v_i from agenda.integrations i where i.id = p_integration for no key update;
  if v_i.status = 'revogada' then return jsonb_build_object('status', 'revoked'); end if;
  if v_i.key2_prefix is null then return jsonb_build_object('status', 'no_rotation'); end if;
  update agenda.integrations i
  set key_prefix = i.key2_prefix, key_hash = i.key2_hash, key2_prefix = null, key2_hash = null,
      updated_at = now(), updated_by = auth.uid()
  where i.id = p_integration;
  perform private.agenda_audit(v_i.clinic_id, v_origin, 'integracao.chave_troca', 'integration', p_integration::text, null, null);
  perform private.agenda_touch(v_i.clinic_id);
  return jsonb_build_object('status', 'ok', 'id', p_integration, 'key_prefix', v_i.key2_prefix);
end $$;

-- Pausar ('pausada'), reativar ('ativa') ou revogar ('revogada') a integração. Revogar é definitivo: a chave nunca
-- mais vale e a segunda chave, se houver, é apagada. Os recursos em que ela mandava NÃO mudam sozinhos: o painel
-- avisa e o dono devolve cada um ao iMed (agenda_resource_authority_set).
create or replace function public.agenda_integration_set_status(p_integration uuid, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_i agenda.integrations;
  v_origin text;
begin
  select * into v_i from agenda.integrations i where i.id = p_integration;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  v_origin := private.agenda_actor(v_i.clinic_id, 'integracao.gerenciar', 'imed.clinicas.configurar');
  if v_origin is null then return jsonb_build_object('status', 'forbidden'); end if;
  if p_status is null or p_status not in ('ativa', 'pausada', 'revogada') then
    return jsonb_build_object('status', 'invalid', 'field', 'status');
  end if;
  select * into v_i from agenda.integrations i where i.id = p_integration for no key update;
  if v_i.status = 'revogada' then return jsonb_build_object('status', 'revoked'); end if;
  if v_i.status = p_status then return jsonb_build_object('status', 'ok', 'id', p_integration, 'changed', false); end if;
  update agenda.integrations i
  set status = p_status, revoked_at = case when p_status = 'revogada' then now() end,
      key2_prefix = case when p_status = 'revogada' then null else i.key2_prefix end,
      key2_hash = case when p_status = 'revogada' then null else i.key2_hash end,
      updated_at = now(), updated_by = auth.uid()
  where i.id = p_integration;
  perform private.agenda_audit(v_i.clinic_id, v_origin, 'integracao.status', 'integration', p_integration::text,
    jsonb_build_object('status', v_i.status), jsonb_build_object('status', p_status));
  perform private.agenda_touch(v_i.clinic_id);
  return jsonb_build_object('status', 'ok', 'id', p_integration, 'changed', true);
end $$;

-- Quem manda no horário de um recurso: o iMed (p_integration nulo) ou o sistema da clínica (a integração dada, da
-- mesma clínica, não revogada e com o escopo ocupacao:espelhar).
--   Para passar ao sistema da clínica: o recurso tem uma vaga só e nenhum agendamento por vir (senão has_appointments,
--   com a contagem): o iMed não entrega a outro sistema um horário em que já tem paciente marcado.
--   Para voltar ao iMed: sempre pode. Os horários espelhados que ainda vêm pela frente viram "só ocupar" comuns do
--   balcão (continuam fechados; a recepção libera um a um no painel) e as referências viram lápide: nada é vendido
--   por engano e nada fica preso.
create or replace function public.agenda_resource_authority_set(p_resource uuid, p_integration uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  r agenda.resources;
  v_i agenda.integrations;
  v_origin text;
  v_prev text := coalesce(current_setting('imed.origin', true), '');
  v_n integer;
  v_busy uuid;
  o record;
  v_conv integer := 0;
begin
  select * into r from agenda.resources x where x.id = p_resource and x.archived_at is null;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  v_origin := private.agenda_actor(r.clinic_id, 'integracao.gerenciar', 'imed.clinicas.configurar');
  if v_origin is null then return jsonb_build_object('status', 'forbidden'); end if;
  perform private.agenda_lock_config(r.clinic_id, true);
  perform private.agenda_lock_resources(array[p_resource]);
  select * into r from agenda.resources x where x.id = p_resource and x.archived_at is null;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  if r.integration_id is not distinct from p_integration then
    return jsonb_build_object('status', 'ok', 'changed', false, 'authority', r.authority);
  end if;

  if p_integration is not null then
    select * into v_i from agenda.integrations i where i.id = p_integration and i.clinic_id = r.clinic_id;
    if not found then return jsonb_build_object('status', 'not_found'); end if;
    if v_i.status = 'revogada' then return jsonb_build_object('status', 'revoked'); end if;
    if not ('ocupacao:espelhar' = any (v_i.scopes)) then return jsonb_build_object('status', 'scope_missing'); end if;
    if r.capacity <> 1 then return jsonb_build_object('status', 'capacity_not_supported'); end if;
    perform private.agenda_release_expired(array[p_resource]);
    select count(*) into v_n from agenda.occupancy oc
    where oc.resource_id = p_resource and oc.active and oc.kind = 'agendamento' and upper(oc.during) > now();
    if v_n > 0 then return jsonb_build_object('status', 'has_appointments', 'count', v_n); end if;
  end if;

  perform set_config('imed.origin', v_origin, true);
  if r.authority = 'externa' then
    -- sai da integração antiga: o que ela espelhou e ainda vem pela frente vira "só ocupar" do balcão
    for o in
      select oc.id, oc.external_ref_id, lower(oc.during) as s, upper(oc.during) as e
      from agenda.occupancy oc
      where oc.resource_id = p_resource and oc.active and oc.external_ref_id is not null and upper(oc.during) > now()
      order by oc.id
    loop
      insert into agenda.busy_marks (clinic_id, starts_at, ends_at, reason_code, created_by)
      values (r.clinic_id, o.s, o.e, 'agenda_propria', auth.uid())
      returning id into v_busy;
      update agenda.occupancy oc set busy_id = v_busy, external_ref_id = null where oc.id = o.id;
      update agenda.external_refs e set tombstone = true, local_id = null, last_event_at = now() where e.id = o.external_ref_id;
      v_conv := v_conv + 1;
    end loop;
  end if;
  update agenda.resources x
  set authority = case when p_integration is null then 'imed' else 'externa' end, integration_id = p_integration,
      updated_at = now(), updated_by = auth.uid()
  where x.id = p_resource;
  perform private.agenda_audit(r.clinic_id, v_origin, 'recurso.autoridade', 'resource', p_resource::text,
    jsonb_build_object('authority', r.authority, 'integration_id', r.integration_id),
    jsonb_build_object('authority', case when p_integration is null then 'imed' else 'externa' end,
                       'integration_id', p_integration, 'convertidos', v_conv));
  perform set_config('imed.origin', v_prev, true);
  perform private.agenda_touch(r.clinic_id);
  return jsonb_build_object('status', 'ok', 'changed', true, 'converted', v_conv,
           'authority', case when p_integration is null then 'imed' else 'externa' end);
end $$;

/* ===================== 8. Permissões ===================== */

revoke all on function private.agenda_integration_health(timestamptz, timestamptz) from public, anon, authenticated, service_role;
revoke all on function private.agenda_integration_new_key() from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_ts(text) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_date(text) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_uuid(text) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_event(uuid, uuid, text, text, text, text, jsonb) from public, anon, authenticated, service_role;
revoke all on function private.agenda_sync_retencao() from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_status(uuid) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_disponibilidade(uuid, jsonb) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_ocupacao(uuid, uuid, jsonb, text) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_bloqueio_criar(uuid, uuid, jsonb, text) from public, anon, authenticated, service_role;
revoke all on function private.agenda_api_bloqueio_remover(uuid, uuid, jsonb, text) from public, anon, authenticated, service_role;

-- só o servidor (a Edge Function agenda-api, com a chave secreta); a função confere o papel por dentro também
revoke all on function public.agenda_api_call(text, text, text, jsonb, text) from public, anon, authenticated;
grant execute on function public.agenda_api_call(text, text, text, jsonb, text) to service_role;

-- painel: só quem está logado; cada função confere a permissão na clínica por dentro
revoke all on function public.agenda_integration_list(uuid) from public, anon, authenticated;
revoke all on function public.agenda_integration_create(uuid, text, text, text[]) from public, anon, authenticated;
revoke all on function public.agenda_integration_rotate(uuid) from public, anon, authenticated;
revoke all on function public.agenda_integration_rotate_finish(uuid) from public, anon, authenticated;
revoke all on function public.agenda_integration_set_status(uuid, text) from public, anon, authenticated;
revoke all on function public.agenda_resource_authority_set(uuid, uuid) from public, anon, authenticated;
grant execute on function public.agenda_integration_list(uuid) to authenticated;
grant execute on function public.agenda_integration_create(uuid, text, text, text[]) to authenticated;
grant execute on function public.agenda_integration_rotate(uuid) to authenticated;
grant execute on function public.agenda_integration_rotate_finish(uuid) to authenticated;
grant execute on function public.agenda_integration_set_status(uuid, text) to authenticated;
grant execute on function public.agenda_resource_authority_set(uuid, uuid) to authenticated;

comment on function public.agenda_api_call(text, text, text, jsonb, text) is
  'Porta da API externa da agenda (só service_role): confere a chave da integração, o escopo, o limite e a repetição dentro do banco. Fase 6.1a.';
comment on function public.agenda_integration_list(uuid) is
  'Integrações da clínica (sem o resumo da chave), saúde, recursos e últimos eventos. Fase 6.1a.';
comment on function public.agenda_integration_create(uuid, text, text, text[]) is
  'Cria a integração e devolve a chave inteira UMA vez (o banco guarda só o prefixo e o SHA-256). Fase 6.1a.';
comment on function public.agenda_integration_rotate(uuid) is
  'Troca da chave sem parada, passo 1: cria a segunda chave (aparece uma vez). Fase 6.1a.';
comment on function public.agenda_integration_rotate_finish(uuid) is
  'Troca da chave sem parada, passo 2: a segunda chave vira a principal e a antiga para. Fase 6.1a.';
comment on function public.agenda_integration_set_status(uuid, text) is
  'Pausa, reativa ou revoga (definitivo) a integração. Fase 6.1a.';
comment on function public.agenda_resource_authority_set(uuid, uuid) is
  'Quem manda no horário do recurso: o iMed (nulo) ou o sistema da clínica (a integração). Fase 6.1a.';

/* ===================== 9. Retenção (pg_cron) ===================== */

-- 1 vez por dia: eventos de sincronização com mais de 90 dias saem. Job próprio (a rotina de 30 s da agenda fica
-- como está). Agendar de novo troca o job antigo pelo mesmo: rodar duas vezes não muda nada.
select cron.unschedule(jobid) from cron.job where jobname = 'imed-agenda-integracao-retencao';
select cron.schedule('imed-agenda-integracao-retencao', '47 3 * * *', 'select private.agenda_sync_retencao()');
