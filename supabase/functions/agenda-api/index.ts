// Edge Function "agenda-api" (iMed Agenda, fase 6.1a): a porta por onde o SISTEMA DA CLÍNICA conversa com a agenda
// do IMED. Em linguagem simples: a clínica cria uma integração na Área da clínica (aba Integração), recebe uma chave
// (mostrada uma vez só) e instala no sistema dela. Com a chave, o sistema dela avisa o IMED dos horários que já
// estão ocupados lá, cria e tira bloqueios e pergunta os horários livres. Nenhum dado de paciente entra nem sai por
// aqui: só horários, códigos e números.
// PUBLICAR COM verify_jwt=false (quem chama não tem token do Supabase; a função confere a chave da integração):
//   supabase functions deploy agenda-api --no-verify-jwt --project-ref pyoqiecupxhdzigjudyd
// Nenhum segredo aqui: a URL e a chave secreta do projeto vêm do ambiente que o Supabase dá à função (SUPABASE_URL e
// SUPABASE_SECRET_KEYS; sem a nova, a service_role antiga, enquanto existir). A leitura das chaves e a regra dos
// cabeçalhos ficam no lib.ts (o mesmo bloco das outras funções): a chave nova vai só no "apikey".
//
// Quem chama manda:
//   Authorization: Bearer imed_<prod|teste>_<8 hex>_<64 hex>     (a chave da integração; fora do formato → 401)
// e, nas escritas (PUT, POST, DELETE):
//   Idempotency-Key: <uuid>                  (repetir o mesmo pedido devolve a mesma resposta, sem fazer duas vezes)
//   X-Imed-Signature: t=<segundos>,v1=<hmac-sha256 em hex de "<t>.<corpo como foi enviado>", com as 64 letras finais
//                     da chave>              (5 minutos de tolerância; no DELETE o corpo é vazio)
//   Content-Type: application/json           (corpo de até 256 KB; maior é recusado antes de ser lido)
// Rotas (todas respondem JSON; o campo "status" diz o que houve):
//   GET    /v1/status-sincronizacao          como está a integração (permissão status:ler)
//   GET    /v1/disponibilidade               sem nada: aparelhos e exames; com ?procedure_id=&from=&to=: horários livres
//   PUT    /v1/ocupacao                      a foto dos horários ocupados de um aparelho num período (ocupacao:espelhar)
//   POST   /v1/bloqueios                     cria um bloqueio (bloqueios:escrever)
//   DELETE /v1/bloqueios/{external_id}       tira o bloqueio criado por esta integração
//   POST /v1/agendamentos, PATCH /v1/agendamentos/{id}, POST /v1/agendamentos/{id}/cancelar e GET /v1/eventos:
//                                            501 (ficam para a fase 6.1b)
// Códigos: 200 ok · 401 chave ausente, errada ou revogada, ou assinatura que não confere · 403 integração pausada ou
// sem a permissão · 404 · 409 foto antiga, chave de repetição reaproveitada, horário com paciente · 413 corpo grande
// · 415 não é JSON · 422 campo inválido · 429 muitos pedidos (Retry-After) · 501 · 500 (sem detalhe).
// Tudo o que vale está no banco, em public.agenda_api_call (só o servidor chama): achar a integração pelo prefixo e
// pelo sha256 do segredo, permissão, limite por minuto, repetição e a ação. Esta função só confere a forma do pedido.
// SEM navegador: não há cabeçalhos de CORS (a chave nunca deve ir para uma página).
// REGISTRO (log): nunca a chave, o corpo, o endereço completo nem identificador de paciente. Nada é escrito aqui.
import {
  blocked, checkSignature, clientIp, declaredTooLarge, httpAnswer, idempotencyKey, isJsonContent, keyHeaders, noteRefusal,
  parseApiKey, parseJsonObject, readLimited, type Recusas, route, secretKey, sha256Hex,
} from './lib.ts';

const env = (name: string) => Deno.env.get(name);
const URL_ = env('SUPABASE_URL') ?? '';
// Chave secreta do projeto (nova; sem ela, a service_role antiga): só para chamar o banco. Nunca sai daqui.
const SECRET_KEY = secretKey(env);
const h = { ...keyHeaders(SECRET_KEY), 'Content-Type': 'application/json' };
const json = (b: unknown, s = 200, extra: Record<string, string> = {}) =>
  new Response(JSON.stringify(b), { status: s, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...extra } });
// Recusas por IP (chave errada), na memória desta instância.
const recusas = new Map<string, Recusas>();

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const r = route(req.method, url.pathname, url.searchParams);
  if (r.kind === 'not_found') return json({ status: 'not_found' }, 404);
  if (r.kind === 'method_not_allowed') return json({ status: 'method_not_allowed' }, 405, { Allow: r.allow });

  const ip = clientIp(req.headers);
  const agora = Date.now();
  if (blocked(recusas, ip, agora)) return json({ status: 'rate_limited' }, 429, { 'Retry-After': '60' });
  // A chave tem de estar no formato exato; fora dele nem se consulta o banco.
  const key = parseApiKey(req.headers.get('authorization'));
  if (!key) {
    noteRefusal(recusas, ip, agora);
    return json({ status: 'unauthorized' }, 401);
  }
  if (r.kind === 'not_implemented') return json({ status: 'not_implemented' }, 501);

  let body: Record<string, unknown> = r.args;
  let idem: string | null = null;
  if (r.write) {
    if (declaredTooLarge(req.headers.get('content-length'))) return json({ status: 'too_large' }, 413);
    const raw = await readLimited(req.body).catch(() => null);
    if (!raw) return json({ status: 'too_large' }, 413);
    // A assinatura é conferida sobre os bytes como chegaram, antes de qualquer leitura do JSON.
    const sig = await checkSignature(req.headers.get('x-imed-signature'), key.secret, raw, agora);
    if (sig !== 'ok') {
      noteRefusal(recusas, ip, agora);
      return json({ status: 'unauthorized', reason: sig === 'expired' ? 'signature_expired' : 'signature' }, 401);
    }
    idem = idempotencyKey(req.headers.get('idempotency-key'));
    if (!idem) return json({ status: 'invalid', field: 'idempotency_key' }, 422);
    if (r.action !== 'bloqueio_remover') {
      if (!isJsonContent(req.headers.get('content-type'))) return json({ status: 'unsupported_media_type' }, 415);
      const lido = parseJsonObject(raw);
      if (!lido) return json({ status: 'invalid', field: 'body' }, 422);
      body = lido;
    } else if (raw.length) {
      return json({ status: 'invalid', field: 'body' }, 422);
    }
  }

  let out: unknown = null;
  try {
    const resp = await fetch(`${URL_}/rest/v1/rpc/agenda_api_call`, {
      method: 'POST',
      headers: h,
      body: JSON.stringify({ p_prefix: key.prefix, p_secret_hash: await sha256Hex(key.secret), p_action: r.action, p_body: body, p_idem: idem }),
    });
    out = resp.ok ? await resp.json() : null;
  } catch {
    out = null;
  }
  const a = httpAnswer(out);
  if (a.status === 401) noteRefusal(recusas, ip, agora);
  return json(a.body, a.status, a.headers);
});
