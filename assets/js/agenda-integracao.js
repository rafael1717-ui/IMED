// Aba "Integração" da Área da clínica (iMed Agenda, fase 6.1a): a ligação com o sistema de agenda que a clínica já
// usa. Aqui o(a) dono(a) cria a integração, recebe a chave (mostrada UMA vez só), troca a chave sem parada, pausa,
// reativa, encerra, diz em que aparelho, sala ou profissional quem manda é o sistema da clínica e vê os últimos
// pedidos que o sistema de lá fez (só a data, a ação e o resultado: nunca o conteúdo).
// Tudo o que vale é conferido de novo no banco (funções agenda_integration_* e agenda_resource_authority_set, que
// exigem a permissão integracao.gerenciar). A chave fica só na memória desta página, até a pessoa dizer que guardou
// ou sair da aba: nada vai para o localStorage, para o endereço nem para o registro do navegador.
// As regras e os textos sem tela estão em agenda-core.js (testadas em tests/agenda-core.test.mjs).
import { auth, $, esc, loading, note, toast, friendlyError, fmtDateTime } from './clinica.js';
import * as A from './agenda-core.js';

const rpc = (fn, args) => auth.rpc(fn, args);
const isMissingFn = (err) => err?.status === 404 || err?.data?.code === 'PGRST202' || err?.data?.code === '42883';
// O aviso rápido é só para os olhos: a mesma frase já é dita pela região viva da aba (igMsg, igCopyMsg).
const aviso = (text) => toast(text, { falar: false });
const busy = (btn, on, label) => { if (!btn) return; btn.disabled = on; if (label) btn.textContent = label; };
const fieldErr = (id, text) => { const el = $(`#${id}`); const er = $(`#${id}Err`); if (er) er.textContent = text || ''; if (el) { if (text) el.setAttribute('aria-invalid', 'true'); else el.removeAttribute('aria-invalid'); } };

// Estado da aba (uma clínica por vez). key: a chave recém-criada, só enquanto está na tela.
let S = null;

export async function renderIntegration(p, ctx) {
  const cid = ctx.clinic.id;
  S = { clinicId: cid, ctx, p, data: null, confirm: null, key: null };
  p.onclick = null; p.onsubmit = null; p.onchange = null; p.oninput = null;
  p.innerHTML = loading('Carregando a integração…');
  try {
    const r = await rpc('agenda_integration_list', { p_clinic: cid });
    if (S?.clinicId !== cid || !p.isConnected) return;
    if (r?.status !== 'ok') { p.innerHTML = `${titleHtml()}${note(esc(A.statusText(r?.status, 'Não foi possível carregar a integração.')), 'err')}`; return; }
    S.data = r;
  } catch (err) {
    if (ctx.lost() || !p.isConnected) return;
    if (isMissingFn(err)) {
      // O banco ainda não tem esta parte (troca de versão): aviso calmo, sem botão que não funciona.
      p.innerHTML = `${titleHtml()}<div id="igSoon">${note('<b>Em breve.</b> A ligação com o sistema da clínica ainda não está disponível. Você não precisa fazer nada agora.', 'info')}</div>`;
      return;
    }
    p.innerHTML = `${titleHtml()}${note(esc(friendlyError(err, 'Não foi possível carregar a integração agora.')), 'err')}<div class="cl-actions"><button class="btn btn-ghost btn-sm" type="button" id="igRetry">Tentar de novo</button></div>`;
    $('#igRetry').onclick = () => renderIntegration(p, ctx);
    return;
  }
  draw();
}

const titleHtml = () => `<h3 class="ac-h" id="igTitle" tabindex="-1">Integração com o sistema da clínica</h3>
    <p class="cl-help">Se a clínica já usa outro sistema de agenda, ele pode conversar com o IMED: avisa os horários que já estão ocupados lá, para o IMED não oferecer esses horários, e lê os horários livres daqui. Para isso o IMED cria uma <b>chave</b>, que você entrega a quem cuida do sistema da clínica. Nenhum dado de paciente passa por esta ligação.</p>`;

const integ = (id) => S.data.integrations.find((i) => i.id === id);
const alive = () => S.data.integrations.filter((i) => i.status !== 'revogada');

// A chave recém-criada: aparece uma vez, com aviso claro, e some quando a pessoa diz que guardou.
function keyBoxHtml() {
  const k = S.key;
  if (!k) return '';
  return `<div class="ac-form ig-key" id="igKeyBox" role="group" aria-labelledby="igKeyT">
      <h4 id="igKeyT" tabindex="-1">${k.second ? 'Chave nova de' : 'Chave de'} “${esc(k.name)}”</h4>
      ${note('<b>Copie a chave agora e guarde em lugar seguro. Ela aparece só desta vez:</b> o IMED não guarda a chave e não consegue mostrar de novo. Quem tem a chave consegue mexer na agenda da clínica: entregue só a quem cuida do sistema da clínica.', 'warn')}
      ${k.second ? '<p class="cl-help">A chave antiga continua valendo até você apertar “Concluir a troca”. Instale a chave nova no sistema da clínica primeiro.</p>' : ''}
      <div class="cl-field"><label class="cl-lbl" for="igKey">Chave</label>
        <input type="text" id="igKey" readonly value="${esc(k.key)}" spellcheck="false" autocomplete="off" autocapitalize="off" aria-describedby="igCopyMsg"></div>
      <div class="cl-actions"><button class="btn btn-coral" type="button" id="igCopy">Copiar</button>
        <button class="btn btn-ghost btn-sm" type="button" id="igKeyDone">Já guardei a chave</button></div>
      <div id="igCopyMsg" aria-live="polite"></div>
    </div>`;
}

function integHtml(i) {
  const h = A.integHealth(i);
  const key = esc(i.id);
  const nome = esc(i.name);
  const off = i.status === 'revogada';
  const dia = A.integDaySummary(i.events_24h);
  const linhas = [
    `Pode: ${esc(A.integScopesText(i.scopes))}.`,
    off ? `Encerrada em ${esc(fmtDateTime(i.revoked_at))}.` : `Chave: ${esc(A.integKeyHint(i))}${i.key2_prefix ? ` · chave nova (troca em andamento): ${esc(A.integKeyHint({ ...i, key_prefix: i.key2_prefix }))}` : ''}`,
    !off && i.last_ok_at ? `Último pedido que deu certo: ${esc(fmtDateTime(i.last_ok_at))}.` : '',
    !off && i.last_error_at ? `Último pedido recusado: ${esc(fmtDateTime(i.last_error_at))}${i.last_error_code ? ` (${esc(A.integErrorText(i.last_error_code))})` : ''}.` : '',
    !off && dia ? esc(dia) : '',
  ].filter(Boolean);
  const c = S.confirm?.id === i.id ? S.confirm.what : null;
  const confirmar = c === 'encerrar'
    ? [`Encerrar não tem volta: a chave de “${nome}” para de valer na hora e o sistema da clínica deixa de falar com o IMED. Os itens em que este sistema manda continuam com ele até você devolver cada um ao IMED, mais abaixo. Confirma?`, 'Sim, encerrar', 'btn-danger']
    : c === 'concluir'
      ? [`A chave antiga de “${nome}” para de valer agora. Só conclua depois de instalar a chave nova no sistema da clínica. Confirma?`, 'Sim, concluir a troca', 'btn-coral']
      : null;
  return `<li id="ig-${key}"><span><b>${nome}</b> <span class="bd ${h.cls}">${esc(h.text)}</span> <span class="bd">${esc(A.integEnvLabel(i.environment))}</span>
      <small>${esc(h.help)}</small>${linhas.map((l) => `<small>${l}</small>`).join('')}</span>
    ${off ? '' : `<span class="ac-mrow">
      ${i.key2_prefix
    ? `<button class="btn btn-ghost btn-sm" type="button" data-ig-finish="${key}">Concluir a troca<span class="sr"> da chave de ${nome}</span></button>`
    : `<button class="btn btn-ghost btn-sm" type="button" data-ig-rotate="${key}">Trocar a chave<span class="sr"> de ${nome}</span></button>`}
      ${i.status === 'pausada'
    ? `<button class="btn btn-ghost btn-sm" type="button" data-ig-status="${key}" data-to="ativa">Reativar<span class="sr"> ${nome}</span></button>`
    : `<button class="btn btn-ghost btn-sm" type="button" data-ig-status="${key}" data-to="pausada">Pausar<span class="sr"> ${nome}</span></button>`}
      <button class="btn btn-danger btn-sm" type="button" data-ig-revoke="${key}">Encerrar<span class="sr"> ${nome}</span></button></span>`}
    ${confirmar ? `<div class="ac-full" id="igConfirm">${note(confirmar[0], 'warn')}
      <div class="cl-actions"><button class="btn ${confirmar[2]} btn-sm" type="button" data-ig-yes="${key}">${confirmar[1]}</button><button class="btn btn-ghost btn-sm" type="button" data-ig-no="${key}">Não</button></div></div>` : ''}
  </li>`;
}

function formHtml() {
  const cheio = alive().length >= (S.data.max || 5);
  if (cheio) return `<p class="cl-hint" id="igFull">Esta clínica já tem ${S.data.max || 5} integrações, que é o máximo. Para criar outra, encerre uma.</p>`;
  return `<form id="igForm" class="ac-form" novalidate aria-labelledby="igNewT"><h4 id="igNewT">Nova integração</h4>
      <div class="cl-grid">
        <div class="cl-field"><label class="cl-lbl" for="igName">Nome (para você reconhecer)</label><input type="text" id="igName" maxlength="80" autocomplete="off" aria-describedby="igNameHint igNameErr">
          <span class="cl-hint" id="igNameHint">Por exemplo, o nome do sistema que a clínica usa.</span><span class="cl-err" id="igNameErr"></span></div>
        <div class="cl-field"><label class="cl-lbl" for="igEnv">Para que serve esta chave</label><select id="igEnv" aria-describedby="igEnvHint igEnvErr"><option value="">Escolha</option>${A.INTEG_ENVS.map(([v, l]) => `<option value="${v}">${esc(l)}</option>`).join('')}</select>
          <span class="cl-hint" id="igEnvHint">As duas mexem na agenda de verdade desta clínica. “Teste” só marca a chave (ela começa com imed_teste_) para você saber qual é.</span><span class="cl-err" id="igEnvErr"></span></div>
      </div>
      <fieldset class="cl-fs ac-mt" id="igScopes" aria-describedby="igScopesErr"><legend>O que o sistema da clínica pode fazer</legend>
        <div class="ig-scopes">${A.INTEG_SCOPES.map(([id, label, help]) => `<label class="cl-check"><input type="checkbox" name="igScope" value="${esc(id)}"><span>${esc(label)}<small>${esc(help)}</small></span></label>`).join('')}</div>
        <span class="cl-err" id="igScopesErr"></span></fieldset>
      <div class="cl-actions"><button class="btn btn-coral" type="submit" id="igSave">Criar integração</button></div>
      <div id="igFormMsg" aria-live="polite"></div>
    </form>`;
}

// Quem manda em cada horário: por aparelho, sala ou profissional. Só entra aqui a integração que pode avisar os
// horários ocupados; o item que atende mais de uma pessoa por vez fica com o IMED (o banco recusa de qualquer jeito).
function resourcesHtml() {
  const res = S.data.resources || [];
  if (!res.length) return '<p class="cl-help" id="igNoRes">Esta clínica ainda não tem aparelho, sala ou profissional cadastrado em “Configurar agenda”.</p>';
  const podem = S.data.integrations.filter(A.integCanMirror);
  return `<ul class="ac-list" id="igRes">${res.map((r) => {
    const key = esc(r.id);
    const nome = esc(r.name);
    const dona = r.integration_id ? integ(r.integration_id) : null;
    const orfa = r.authority === 'externa' && (!dona || dona.status === 'revogada');
    const varios = Number(r.capacity) > 1;
    const lista = dona && !podem.includes(dona) ? [dona, ...podem] : podem;
    const quem = r.authority === 'externa' ? `o sistema da clínica${dona ? ` (${esc(dona.name)})` : ''}` : 'o IMED';
    return `<li id="igr-${key}"><span><b>${nome}</b> <span class="bd">${esc(A.KIND_LABEL[r.kind] || 'Item')}</span>${r.active === false ? ' <span class="bd">Desligado</span>' : ''}
        <small>Hoje quem manda: ${quem}.</small>
        ${orfa ? '<small class="ig-alerta">A integração deste item foi encerrada: os horários que vieram de lá não mudam mais. Devolva o item ao IMED.</small>' : ''}
        ${varios && r.authority !== 'externa' ? '<small>Atende mais de uma pessoa por vez: fica com o IMED.</small>' : ''}</span>
      ${varios && r.authority !== 'externa' ? '' : `<span class="ac-mrow"><label class="sr" for="igAuth-${key}">Quem manda no horário de ${nome}</label>
        <select id="igAuth-${key}" data-auth-of="${key}"><option value=""${r.authority !== 'externa' ? ' selected' : ''}>O IMED</option>${lista.map((i) => `<option value="${esc(i.id)}"${r.integration_id === i.id ? ' selected' : ''}>Sistema da clínica: ${esc(i.name)}${i.status === 'revogada' ? ' (encerrada)' : ''}</option>`).join('')}</select>
        <button class="btn btn-ghost btn-sm" type="button" data-auth-save="${key}">Salvar<span class="sr"> quem manda em ${nome}</span></button></span>`}
    </li>`;
  }).join('')}</ul>`;
}

function eventsHtml() {
  const ev = S.data.events || [];
  if (!ev.length) return '<p class="cl-help" id="igNoEvents">O sistema da clínica ainda não fez nenhum pedido.</p>';
  return `<table class="vs-tb" id="igEvents"><caption class="sr">Últimos pedidos do sistema da clínica</caption>
      <thead><tr><th scope="col">Quando</th><th scope="col">O que o sistema fez</th><th scope="col">Resultado</th></tr></thead>
      <tbody>${ev.map((e) => {
    const r = A.integResult(e.status);
    const motivo = A.integErrorText(e.error_code);
    return `<tr><td>${esc(fmtDateTime(e.at))}</td><td>${esc(A.integActionLabel(e.action))}<small>${esc(integ(e.integration_id)?.name || '')}</small></td>
          <td><span class="bd ${r.cls}">${esc(r.text)}</span>${motivo ? `<small>${esc(motivo)}</small>` : ''}</td></tr>`;
  }).join('')}</tbody></table>`;
}

function draw(focusSel, msg) {
  const { p, data } = S;
  p.innerHTML = `${titleHtml()}
    <div id="igMsg" aria-live="polite"></div>
    ${keyBoxHtml()}
    ${data.integrations.length ? `<ul class="ac-list" id="igList">${data.integrations.map(integHtml).join('')}</ul>` : '<p class="cl-help" id="igNone">Nenhuma integração criada.</p>'}
    ${formHtml()}
    <h3 class="ac-h" id="igResT" tabindex="-1">Quem manda em cada horário</h3>
    <p class="cl-help">Para o sistema da clínica avisar os horários ocupados de um aparelho, sala ou profissional, diga aqui que quem manda nele é o sistema da clínica. O IMED continua oferecendo os horários que sobram livres. Se o item já tem paciente marcado pelo IMED, remarque ou cancele antes de passar.</p>
    ${resourcesHtml()}
    <h3 class="ac-h" id="igEvT" tabindex="-1">Últimos pedidos do sistema da clínica</h3>
    <p class="cl-help">Só a data, a ação e o resultado. O conteúdo dos pedidos não é mostrado.</p>
    ${eventsHtml()}
    <div class="cl-actions"><button class="btn btn-ghost btn-sm" type="button" id="igReload">Atualizar</button></div>`;
  p.onclick = onClick;
  p.onsubmit = onSubmit;
  p.onchange = null; p.oninput = null;
  if (msg) $('#igMsg').innerHTML = note(esc(msg[0]), msg[1] || 'ok');
  if (focusSel) $(focusSel)?.focus();
}

async function reload(focusSel, msg) {
  try {
    const r = await rpc('agenda_integration_list', { p_clinic: S.clinicId });
    if (r?.status === 'ok') S.data = r;
  } catch { /* fica a lista de antes */ }
  if (S.p.isConnected) draw(focusSel, msg);
}

const fail = (err, boxId = 'igMsg') => {
  if (S.ctx.lost()) return;
  const m = $(`#${boxId}`);
  const texto = err.text || (err.result ? A.statusText(err.result) : isMissingFn(err) ? 'Esta parte ainda não está disponível. Tente de novo mais tarde.' : friendlyError(err, 'Não foi possível concluir agora.'));
  if (m) m.innerHTML = note(esc(texto), 'err');
};
const bad = (r) => Object.assign(new Error(r?.status), { result: r?.status || 'erro', data: r });

async function onSubmit(e) {
  e.preventDefault();
  if (e.target.id !== 'igForm') return;
  const name = $('#igName').value.trim();
  const env = $('#igEnv').value;
  const scopes = [...S.p.querySelectorAll('input[name="igScope"]:checked')].map((x) => x.value);
  const er = A.integErrors(name, env, scopes);
  fieldErr('igName', er.name); fieldErr('igEnv', er.environment);
  $('#igScopesErr').textContent = er.scopes;
  if (er.name || er.environment) { $('#igForm [aria-invalid="true"]').focus(); return; }
  if (er.scopes) { S.p.querySelector('input[name="igScope"]').focus(); return; }
  const btn = $('#igSave');
  busy(btn, true, 'Criando…');
  try {
    const r = await rpc('agenda_integration_create', { p_clinic: S.clinicId, p_name: name, p_environment: env, p_scopes: scopes });
    if (r?.status !== 'ok' || typeof r.key !== 'string') throw bad(r);
    S.key = { id: r.id, name, key: r.key, second: false };
    aviso('Integração criada.');
    await reload('#igKeyT', [`Integração “${name}” criada. Copie a chave abaixo: ela aparece só desta vez.`]);
  } catch (err) {
    if (err.data?.status === 'invalid') err.text = 'Algum dado não foi aceito. Confira o nome e as permissões.';
    fail(err, 'igFormMsg');
    busy(btn, false, 'Criar integração');
  }
}

async function copyKey() {
  const m = $('#igCopyMsg');
  const campo = $('#igKey');
  try {
    await navigator.clipboard.writeText(S.key.key);
    if (m) m.innerHTML = note('Chave copiada. Cole no sistema da clínica e depois aperte “Já guardei a chave”.', 'ok');
    aviso('Chave copiada.');
  } catch {
    // Sem permissão para copiar: a chave fica selecionada para a pessoa copiar com o teclado.
    campo?.focus(); campo?.select();
    if (m) m.innerHTML = note('Não foi possível copiar sozinho. A chave está selecionada: copie com Ctrl+C (ou toque e segure).', 'warn');
  }
}

async function onClick(e) {
  const b = e.target.closest('button');
  if (!b || b.disabled) return;
  const d = b.dataset;
  if (b.id === 'igCopy') { await copyKey(); return; }
  if (b.id === 'igKeyDone') { S.key = null; draw('#igTitle', ['A chave saiu da tela. Se ela se perder, use “Trocar a chave” para criar outra.']); return; }
  if (b.id === 'igReload') { busy(b, true); await reload('#igReload'); return; }

  if (d.igRotate) {
    const i = integ(d.igRotate);
    busy(b, true);
    try {
      const r = await rpc('agenda_integration_rotate', { p_integration: i.id });
      if (r?.status !== 'ok' || typeof r.key !== 'string') throw bad(r);
      S.key = { id: i.id, name: i.name, key: r.key, second: true };
      aviso('Chave nova criada.');
      await reload('#igKeyT', [`Chave nova de “${i.name}” criada. A antiga continua valendo até você concluir a troca.`]);
    } catch (err) { busy(b, false); fail(err); }
    return;
  }
  if (d.igFinish) { S.confirm = { id: d.igFinish, what: 'concluir' }; draw(`[data-ig-yes="${CSS.escape(d.igFinish)}"]`); return; }
  if (d.igRevoke) { S.confirm = { id: d.igRevoke, what: 'encerrar' }; draw(`[data-ig-yes="${CSS.escape(d.igRevoke)}"]`); return; }
  if (d.igNo) {
    const what = S.confirm?.what;
    S.confirm = null;
    draw(`[data-ig-${what === 'concluir' ? 'finish' : 'revoke'}="${CSS.escape(d.igNo)}"]`);
    return;
  }
  if (d.igYes) {
    const i = integ(d.igYes);
    const what = S.confirm?.what;
    busy(b, true);
    try {
      if (what === 'concluir') {
        const r = await rpc('agenda_integration_rotate_finish', { p_integration: i.id });
        if (r?.status !== 'ok') throw bad(r);
        if (S.key?.id === i.id) S.key = null;
        S.confirm = null;
        aviso('Troca concluída.');
        await reload('#igTitle', [`Troca concluída: só a chave nova de “${i.name}” vale agora.`]);
      } else {
        const r = await rpc('agenda_integration_set_status', { p_integration: i.id, p_status: 'revogada' });
        if (r?.status !== 'ok') throw bad(r);
        if (S.key?.id === i.id) S.key = null;
        S.confirm = null;
        aviso('Integração encerrada.');
        await reload('#igTitle', [`“${i.name}” foi encerrada: a chave não vale mais.`]);
      }
    } catch (err) { busy(b, false); fail(err); }
    return;
  }
  if (d.igStatus) {
    const i = integ(d.igStatus);
    const to = d.to === 'ativa' ? 'ativa' : 'pausada';
    busy(b, true);
    try {
      const r = await rpc('agenda_integration_set_status', { p_integration: i.id, p_status: to });
      if (r?.status !== 'ok') throw bad(r);
      aviso(to === 'ativa' ? 'Integração reativada.' : 'Integração pausada.');
      await reload(`[data-ig-status="${CSS.escape(i.id)}"]`, [to === 'ativa' ? `“${i.name}” voltou a funcionar.` : `“${i.name}” está pausada: o IMED recusa os pedidos dela até você reativar.`]);
    } catch (err) { busy(b, false); fail(err); }
    return;
  }
  if (d.authSave) {
    const res = S.data.resources.find((r) => r.id === d.authSave);
    const escolha = $(`[data-auth-of="${CSS.escape(d.authSave)}"]`).value || null;
    busy(b, true);
    try {
      const r = await rpc('agenda_resource_authority_set', { p_resource: res.id, p_integration: escolha });
      if (r?.status !== 'ok') throw bad(r);
      const n = Number.isInteger(r.converted) ? r.converted : 0;
      const texto = !r.changed
        ? `Nada mudou em “${res.name}”.`
        : escolha
          ? `Agora quem manda no horário de “${res.name}” é o sistema da clínica (${integ(escolha)?.name || ''}).`
          : `Agora quem manda no horário de “${res.name}” é o IMED.${n ? ` ${n === 1 ? '1 horário que veio do sistema da clínica continua ocupado' : `${n} horários que vieram do sistema da clínica continuam ocupados`} na agenda, como “só ocupar”.` : ''}`;
      aviso('Salvo.');
      await reload(`[data-auth-save="${CSS.escape(res.id)}"]`, [texto]);
    } catch (err) {
      busy(b, false);
      const c = err.data?.count;
      if (err.result === 'has_appointments' && Number.isInteger(c) && c > 0) {
        err.text = `${c === 1 ? 'Há 1 agendamento futuro' : `Há ${c} agendamentos futuros`} do IMED em “${res.name}”. Remarque ou cancele antes de passar o item ao sistema da clínica.`;
      }
      fail(err);
    }
  }
}
