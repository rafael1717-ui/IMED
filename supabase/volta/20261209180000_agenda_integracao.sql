-- VOLTA da migração 20261209180000_agenda_integracao (iMed Agenda, fase 6.1a: fundação da integração com o sistema
-- da clínica). Tem o mesmo nome da migração (a volta de uma migração provisória é renomeada junto com ela).
-- Em linguagem simples: desfaz a 6.1a inteira. Somem as integrações, as referências externas, os eventos de
-- sincronização, as sequências das fotos, as funções da API e do painel e o job de retenção; os recursos voltam a
-- não ter "quem manda"; a trilha e a guarda da ocupação voltam ao texto que estava no ar, letra por letra.
-- ATENÇÃO (dados): os horários "ocupados" que um sistema de clínica espelhou pela API são APAGADOS da ocupação (eles
-- não cabem na regra antiga, que só conhece o ocupado do balcão); a origem deles é o sistema da clínica, que manda a
-- foto de novo quando a 6.1a voltar. Fica registrado na trilha (imed.origin = 'sql', motivo 'volta_integracao').
-- Agendamentos, bloqueios e ocupados do balcão não são tocados. Antes de rodar na produção com alguma integração em
-- uso, devolva cada recurso ao iMed pelo painel (os espelhados viram "só ocupar" do balcão e nada é apagado).
-- Pode rodar de novo sem erro.
select set_config('lock_timeout', '5s', true), set_config('statement_timeout', '60s', true);

select cron.unschedule(jobid) from cron.job where jobname = 'imed-agenda-integracao-retencao';

drop function if exists public.agenda_resource_authority_set(uuid, uuid);
drop function if exists public.agenda_integration_set_status(uuid, text);
drop function if exists public.agenda_integration_rotate_finish(uuid);
drop function if exists public.agenda_integration_rotate(uuid);
drop function if exists public.agenda_integration_create(uuid, text, text, text[]);
drop function if exists public.agenda_integration_list(uuid);
drop function if exists public.agenda_api_call(text, text, text, jsonb, text);
drop function if exists private.agenda_api_bloqueio_remover(uuid, uuid, jsonb, text);
drop function if exists private.agenda_api_bloqueio_criar(uuid, uuid, jsonb, text);
drop function if exists private.agenda_api_ocupacao(uuid, uuid, jsonb, text);
drop function if exists private.agenda_api_disponibilidade(uuid, jsonb);
drop function if exists private.agenda_api_status(uuid);
drop function if exists private.agenda_sync_retencao();
drop function if exists private.agenda_api_event(uuid, uuid, text, text, text, text, jsonb);
drop function if exists private.agenda_api_uuid(text);
drop function if exists private.agenda_api_date(text);
drop function if exists private.agenda_api_ts(text);
drop function if exists private.agenda_integration_new_key();
drop function if exists private.agenda_integration_health(timestamptz, timestamptz);

-- A trilha e a guarda da ocupação como estavam no ar (20261103005641_agenda_motor_parte_1 e
-- 20261102200810_agenda_base_parte_4), letra por letra. As permissões delas não mudaram (create or replace mantém).
create or replace function private.agenda_audit(p_clinic uuid, p_origin text, p_action text, p_object_type text,
                                                p_object_id text, p_old jsonb, p_new jsonb)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_role text;
begin
  if p_origin = 'painel' then
    select m.role into v_role from public.clinic_members m where m.clinic_id = p_clinic and m.user_id = auth.uid();
  elsif p_origin = 'central' then
    v_role := case when coalesce(public.is_imed_admin(), false) then 'imed_admin'
                   else (select 'imed_' || s.role from private.imed_staff s
                         where s.user_id = auth.uid() and s.revoked_at is null order by s.role limit 1) end;
  end if;
  insert into agenda.audit_log (clinic_id, actor_kind, actor_user, actor_role, origin, action, object_type, object_id,
                                old_value, new_value, reason_code)
  values (p_clinic,
          case p_origin when 'painel' then 'clinica' when 'central' then 'imed' when 'cron' then 'sistema' else 'sql' end,
          auth.uid(), v_role, coalesce(p_origin, 'sql'), p_action, p_object_type, p_object_id, p_old, p_new,
          private.agenda_reason());
end $$;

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
                or (old.block_id is not null and not exists (select 1 from public.clinic_blocks b where b.id = old.block_id));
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
                                    'busy_id', 'block_id', 'hold_until', 'active', 'released_at', 'release_reason']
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

-- Os ocupados espelhados saem (ver ATENÇÃO no começo): com a 6.1a no banco, "ocupado" sem a marca do balcão (busy_id)
-- é exatamente o que veio do sistema da clínica; sem ela, não existe nenhum (rodar de novo não apaga nada).
select set_config('imed.origin', 'sql', true), set_config('imed.reason', 'volta_integracao', true);
delete from agenda.occupancy where kind = 'ocupado' and busy_id is null;
select set_config('imed.origin', '', true), set_config('imed.reason', '', true);
drop index if exists agenda.occupancy_external_ref_idx;
alter table agenda.occupancy drop constraint if exists occupancy_kind_busy_ck;
alter table agenda.occupancy drop constraint if exists occupancy_external_ref_fk;
alter table agenda.occupancy drop column if exists external_ref_id;
alter table agenda.occupancy add constraint occupancy_kind_busy_ck check ((kind = 'ocupado') = (busy_id is not null));

alter table agenda.resources drop constraint if exists resources_authority_ck;
alter table agenda.resources drop constraint if exists resources_integration_fk;
alter table agenda.resources drop column if exists integration_id;
alter table agenda.resources drop column if exists authority;

drop table if exists agenda.snapshot_seq;
drop table if exists agenda.sync_events;
drop table if exists agenda.external_refs;
drop table if exists agenda.integrations;
