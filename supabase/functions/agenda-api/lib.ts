// Regras da função "agenda-api" que não dependem do Deno (também rodam, e são testadas, no Node):
// a leitura das chaves do Supabase (o mesmo bloco das outras funções), o formato da chave da integração, a assinatura
// de cada escrita, o caminho de cada rota e o código HTTP de cada resposta do banco.
// Nada aqui lê ou escreve dado de paciente, e nada aqui escreve em registro (log).

/* ===== Chaves do Supabase: início (bloco igual no lib.ts de todas as funções: tests/chaves.test.mjs confere) ===== */
// O Supabase põe as chaves do projeto nas variáveis de ambiente de toda Edge Function:
// - novas: SUPABASE_PUBLISHABLE_KEYS e SUPABASE_SECRET_KEYS, um JSON com as chaves por nome
//   ({"default":"sb_publishable_..."}). Vão SÓ no cabeçalho "apikey": não são tokens (JWT), e a documentação do
//   Supabase manda nunca pô-las em "Authorization: Bearer" (onde o Supabase espera um token, como nas funções com
//   verify_jwt, ele tenta ler a chave como token e recusa: "Invalid JWT").
// - nova sem JSON: SUPABASE_PUBLISHABLE_KEY e SUPABASE_SECRET_KEY (uma chave só), o formato que a documentação cita
//   para o desenvolvimento local. Vale como a "default" quando o JSON falta.
// - antigas (tokens JWT, que param de funcionar no fim de 2026): SUPABASE_ANON_KEY e SUPABASE_SERVICE_ROLE_KEY.
//   Só são usadas se a nova faltar, e vão como sempre foram (apikey e Authorization: Bearer).
// Nada aqui usa APIs do Deno: quem chama passa a leitura do ambiente (env), e os testes rodam no Node.
export type EnvGet = (name: string) => string | undefined;
export interface ProjectKey { key: string; legacy: boolean }
export const PUBLISHABLE_VARS = { novas: 'SUPABASE_PUBLISHABLE_KEYS', uma: 'SUPABASE_PUBLISHABLE_KEY', antiga: 'SUPABASE_ANON_KEY' } as const;
export const SECRET_VARS = { novas: 'SUPABASE_SECRET_KEYS', uma: 'SUPABASE_SECRET_KEY', antiga: 'SUPABASE_SERVICE_ROLE_KEY' } as const;
type KeyVars = typeof PUBLISHABLE_VARS | typeof SECRET_VARS;

// Chaves de um JSON por nome. Faltando, vazio, quebrado ou fora do formato: nenhuma (nunca derruba a função).
export function namedKeys(raw: string | undefined | null): Record<string, string> {
  const out: Record<string, string> = {};
  if (typeof raw !== 'string' || !raw.trim()) return out;
  let parsed: unknown;
  try { parsed = JSON.parse(raw); } catch { return out; }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return out;
  for (const [name, key] of Object.entries(parsed as Record<string, unknown>)) {
    if (typeof key === 'string' && key.trim()) out[name] = key.trim();
  }
  return out;
}

// As chaves novas do ambiente, por nome: o JSON ou, sem ele, a chave única (como "default").
export function newKeys(env: EnvGet, vars: KeyVars): Record<string, string> {
  const list = namedKeys(env(vars.novas));
  if (Object.keys(list).length) return list;
  const uma = (env(vars.uma) ?? '').trim();
  return uma ? { default: uma } : {};
}

// A chave nova de nome `name` ("default"; sem ela, a primeira da lista) ou, sem nenhuma nova, a antiga.
function pickKey(env: EnvGet, vars: KeyVars, name: string): ProjectKey | null {
  const list = newKeys(env, vars);
  const nova = list[name] ?? Object.values(list)[0];
  if (nova) return { key: nova, legacy: false };
  const antiga = (env(vars.antiga) ?? '').trim();
  return antiga ? { key: antiga, legacy: true } : null;
}
// Chave publishable: consulta o banco como visitante (o papel "anon"), sujeita às regras (RLS).
export const publishableKey = (env: EnvGet, name = 'default'): ProjectKey | null => pickKey(env, PUBLISHABLE_VARS, name);
// Chave secreta: acesso total ao banco. Só para chamadas do próprio servidor; nunca vai para resposta ou log.
export const secretKey = (env: EnvGet, name = 'default'): ProjectKey | null => pickKey(env, SECRET_VARS, name);

// Qual chave está em uso, sem mostrar a chave: "nova", "antiga" ou "ausente" (para a conferência depois do deploy).
export const keyKind = (k: ProjectKey | null): 'nova' | 'antiga' | 'ausente' => (k ? (k.legacy ? 'antiga' : 'nova') : 'ausente');

// Cabeçalhos para chamar a API do Supabase (banco ou outra função) com uma chave do servidor: a nova só em "apikey";
// a antiga (JWT) em "apikey" e em "Authorization: Bearer", como sempre foi. Uma chave "sb_" nunca vai em Bearer.
export function keyHeaders(k: ProjectKey | null): Record<string, string> {
  if (!k) return {};
  return k.legacy && !k.key.startsWith('sb_') ? { apikey: k.key, Authorization: `Bearer ${k.key}` } : { apikey: k.key };
}

// Todas as chaves aceitas de quem chama (função publicada com verify_jwt=false confere no código): as novas, de
// qualquer nome, e a antiga enquanto existir.
export function acceptedKeys(env: EnvGet, vars: KeyVars): string[] {
  const out = Object.values(newKeys(env, vars));
  const antiga = (env(vars.antiga) ?? '').trim();
  if (antiga) out.push(antiga);
  return [...new Set(out)];
}

// Comparação que leva o mesmo tempo acertando ou errando cada letra (não entrega a chave aos poucos).
export function sameKey(a: unknown, b: unknown): boolean {
  if (typeof a !== 'string' || typeof b !== 'string' || !a || !b) return false;
  let diff = a.length ^ b.length;
  for (let i = 0; i < Math.max(a.length, b.length); i++) diff |= (a.charCodeAt(i) | 0) ^ (b.charCodeAt(i) | 0);
  return diff === 0;
}

// A chamada traz uma destas chaves? No "apikey" vale qualquer uma; em "Authorization: Bearer", só as antigas (JWT),
// como mandam os chamadores antigos.
export function hasKey(headers: { get(name: string): string | null }, keys: string[]): boolean {
  const apikey = headers.get('apikey') ?? '';
  const bearer = (headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
  return keys.some((k) => sameKey(apikey, k) || (!k.startsWith('sb_') && sameKey(bearer, k)));
}
/* ===== Chaves do Supabase: fim ===== */

/* ===== Chave da integração (a que a clínica instala no sistema dela) ===== */
// Formato: imed_<prod|teste>_<8 letras hexadecimais>_<64 letras hexadecimais>. As 8 letras (o "prefixo") acham a
// integração; as 64 (o "segredo") nunca vão ao banco: só o sha256 delas. Vem em "Authorization: Bearer <chave>".
export interface ApiKey { ambiente: 'prod' | 'teste'; prefix: string; secret: string }
const KEY_RE = /^Bearer imed_(prod|teste)_([0-9a-f]{8})_([0-9a-f]{64})$/;
// Fora do formato exato (espaço a mais, letra maiúscula, tamanho errado): nulo, e a função responde 401 sem ir ao banco.
export function parseApiKey(authorization: unknown): ApiKey | null {
  if (typeof authorization !== 'string' || authorization.length > 100) return null;
  const m = KEY_RE.exec(authorization);
  return m ? { ambiente: m[1] as 'prod' | 'teste', prefix: m[2], secret: m[3] } : null;
}

const enc = new TextEncoder();
const hex = (buf: ArrayBuffer): string => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');
// sha256 de um texto, em hexadecimal (é o que o banco guarda do segredo: encode(digest(segredo, 'sha256'), 'hex')).
export async function sha256Hex(text: string): Promise<string> {
  return hex(await crypto.subtle.digest('SHA-256', enc.encode(text)));
}
// HMAC-SHA256 de uma mensagem (bytes) com uma chave de texto, em hexadecimal.
export async function hmacHex(key: string, msg: Uint8Array): Promise<string> {
  const k = await crypto.subtle.importKey('raw', enc.encode(key), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return hex(await crypto.subtle.sign('HMAC', k, msg));
}

/* ===== Assinatura de cada escrita ===== */
// Cabeçalho: X-Imed-Signature: t=<segundos desde 1970>,v1=<hmac-sha256, em hexadecimal, de "<t>.<corpo como veio>">,
// com o segredo da chave. Serve para o corpo não ser trocado no caminho e para um pedido velho não ser repetido.
export const SIGNATURE_TOLERANCE_S = 300;   // 5 minutos para mais ou para menos
export type SignatureCheck = 'ok' | 'missing' | 'malformed' | 'expired' | 'mismatch';
export function parseSignature(header: unknown): { t: number; v1: string } | null {
  if (typeof header !== 'string' || header.length > 120) return null;
  const m = /^t=([0-9]{9,11}),v1=([0-9a-f]{64})$/.exec(header);
  return m ? { t: Number(m[1]), v1: m[2] } : null;
}
// O que foi assinado: "<t>." seguido dos bytes do corpo, exatamente como chegaram (sem reescrever o JSON).
export function signedPayload(t: number, raw: Uint8Array): Uint8Array {
  const head = enc.encode(`${t}.`);
  const out = new Uint8Array(head.length + raw.length);
  out.set(head, 0);
  out.set(raw, head.length);
  return out;
}
export async function checkSignature(header: unknown, secret: string, raw: Uint8Array, nowMs: number, toleranceS = SIGNATURE_TOLERANCE_S): Promise<SignatureCheck> {
  if (header === null || header === undefined || header === '') return 'missing';
  const s = parseSignature(header);
  if (!s) return 'malformed';
  if (Math.abs(Math.floor(nowMs / 1000) - s.t) > toleranceS) return 'expired';
  // A conta é feita sempre, e a comparação leva o mesmo tempo acertando ou errando (sameKey, do bloco das chaves).
  return sameKey(await hmacHex(secret, signedPayload(s.t, raw)), s.v1) ? 'ok' : 'mismatch';
}

/* ===== Corpo do pedido ===== */
export const MAX_BODY_BYTES = 256 * 1024;
// O tamanho anunciado já passa do limite? (Recusa antes de ler um byte do corpo.)
export function declaredTooLarge(contentLength: unknown, max = MAX_BODY_BYTES): boolean {
  if (typeof contentLength !== 'string' || !/^[0-9]{1,15}$/.test(contentLength.trim())) return false;
  return Number(contentLength.trim()) > max;
}
// Lê o corpo aos pedaços e para no limite: nulo = passou do limite (o resto nem é lido). Sem corpo: zero bytes.
export async function readLimited(body: ReadableStream<Uint8Array> | null | undefined, max = MAX_BODY_BYTES): Promise<Uint8Array | null> {
  if (!body) return new Uint8Array(0);
  const reader = body.getReader();
  const parts: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.length;
    if (total > max) {
      await reader.cancel().catch(() => undefined);
      return null;
    }
    parts.push(value);
  }
  const out = new Uint8Array(total);
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}
// O corpo de uma escrita: JSON em UTF-8 válido, e sempre um objeto ({...}). Qualquer outra coisa: nulo.
export function parseJsonObject(raw: Uint8Array): Record<string, unknown> | null {
  let text: string;
  try { text = new TextDecoder('utf-8', { fatal: true }).decode(raw); } catch { return null; }
  let v: unknown;
  try { v = JSON.parse(text); } catch { return null; }
  return v && typeof v === 'object' && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
}
export const isJsonContent = (contentType: unknown): boolean =>
  typeof contentType === 'string' && /^application\/json\s*(;\s*charset=utf-8\s*)?$/i.test(contentType.trim());
// Idempotency-Key: um uuid (com ele, repetir o mesmo pedido devolve a mesma resposta e não faz nada duas vezes).
export const idempotencyKey = (v: unknown): string | null =>
  typeof v === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v) ? v.toLowerCase() : null;

/* ===== Rotas ===== */
// Ação do banco (agenda_api_call) de cada rota. "write": escrita (pede Idempotency-Key e assinatura).
// "args": o que vem do endereço (os campos da disponibilidade) ou do caminho (o código do bloqueio).
// As rotas da fase 6.1b (agendamentos e eventos) já existem no contrato: vão ao banco como as outras, para a chave
// ser conferida antes (chave errada → 401), e o banco responde "not_implemented" (501). O corpo delas nem é lido.
export type Action = 'status' | 'disponibilidade' | 'ocupacao' | 'bloqueio_criar' | 'bloqueio_remover'
  | 'agendamento_criar' | 'agendamento_alterar' | 'agendamento_cancelar' | 'eventos';
export type Route =
  | { kind: 'call'; action: Action; write: boolean; args: Record<string, string> }
  | { kind: 'method_not_allowed'; allow: string }
  | { kind: 'not_found' };
const futura = (action: Action): Route => ({ kind: 'call', action, write: false, args: {} });

// O caminho dentro da função: "/v1/..." (o que vem antes, "/functions/v1/agenda-api" ou "/agenda-api", sai).
export function apiPath(pathname: string): string | null {
  const m = /^(?:\/functions\/v1)?(?:\/agenda-api)?(\/v1(?:\/.*)?)$/.exec(pathname);
  return m ? m[1].replace(/\/+$/, '') || '/v1' : null;
}
// Identificador externo no caminho (/v1/bloqueios/<id>): de 1 a 120 letras, sem barra e sem caractere de controle.
export function pathId(segment: string): string | null {
  let v: string;
  try { v = decodeURIComponent(segment); } catch { return null; }
  if (v.length < 1 || v.length > 120 || v.includes('/')) return null;
  for (let i = 0; i < v.length; i++) {
    const c = v.charCodeAt(i);
    if (c < 32 || c === 127) return null;
  }
  return v;
}
const ROTAS: Record<string, Record<string, Route>> = {
  '/v1/status-sincronizacao': { GET: { kind: 'call', action: 'status', write: false, args: {} } },
  '/v1/disponibilidade': { GET: { kind: 'call', action: 'disponibilidade', write: false, args: {} } },
  '/v1/ocupacao': { PUT: { kind: 'call', action: 'ocupacao', write: true, args: {} } },
  '/v1/bloqueios': { POST: { kind: 'call', action: 'bloqueio_criar', write: true, args: {} } },
  '/v1/agendamentos': { POST: futura('agendamento_criar') },
  '/v1/eventos': { GET: futura('eventos') },
};
export function route(method: string, pathname: string, query?: URLSearchParams): Route {
  const p = apiPath(pathname);
  if (!p) return { kind: 'not_found' };
  const m = method.toUpperCase();
  const fixa = ROTAS[p];
  if (fixa) {
    const r = fixa[m];
    if (!r) return { kind: 'method_not_allowed', allow: Object.keys(fixa).join(', ') };
    if (r.kind === 'call' && r.action === 'disponibilidade') {
      // só os três campos conhecidos passam do endereço para o banco
      const args: Record<string, string> = {};
      for (const k of ['procedure_id', 'from', 'to']) {
        const v = query?.get(k);
        if (typeof v === 'string' && v !== '') args[k] = v.slice(0, 64);
      }
      return { ...r, args };
    }
    return r;
  }
  let mm = /^\/v1\/bloqueios\/([^/]+)$/.exec(p);
  if (mm) {
    if (m !== 'DELETE') return { kind: 'method_not_allowed', allow: 'DELETE' };
    const id = pathId(mm[1]);
    return id ? { kind: 'call', action: 'bloqueio_remover', write: true, args: { external_id: id } } : { kind: 'not_found' };
  }
  mm = /^\/v1\/agendamentos\/([^/]+)(\/cancelar)?$/.exec(p);
  if (mm) {
    const quer = mm[2] ? 'POST' : 'PATCH';
    return m === quer ? futura(mm[2] ? 'agendamento_cancelar' : 'agendamento_alterar') : { kind: 'method_not_allowed', allow: quer };
  }
  return { kind: 'not_found' };
}

/* ===== Resposta do banco → resposta HTTP ===== */
// Código HTTP de cada "status" que o banco devolve. Fora da lista: 500, sem detalhe.
const HTTP_DO_STATUS: Record<string, number> = {
  ok: 200,
  unauthorized: 401,
  forbidden: 403,
  not_found: 404, unknown_action: 404,
  stale_snapshot: 409, idempotency_conflict: 409, has_appointments: 409, external_id_conflict: 409,
  resource_not_external: 409, resource_inactive: 409, capacity_not_supported: 409, agenda_not_started: 409,
  invalid: 422, invalid_period: 422,
  rate_limited: 429,
  not_implemented: 501,
};
export interface HttpAnswer { status: number; body: Record<string, unknown>; headers: Record<string, string> }
// O que sai para o sistema da clínica: o JSON do banco como veio (só códigos, números e horários; nunca dado de
// paciente) com o código HTTP certo. Erro inesperado: 500 com {"status":"error"} e mais nada.
export function httpAnswer(result: unknown): HttpAnswer {
  const r = result && typeof result === 'object' && !Array.isArray(result) ? (result as Record<string, unknown>) : null;
  const st = r && typeof r.status === 'string' ? r.status : '';
  const code = Object.hasOwn(HTTP_DO_STATUS, st) ? HTTP_DO_STATUS[st] : 500;
  if (!r || code === 500) return { status: 500, body: { status: 'error' }, headers: {} };
  const headers: Record<string, string> = {};
  if (code === 429) {
    const s = Number(r.retry_after);
    headers['Retry-After'] = String(Number.isFinite(s) && s >= 1 && s <= 3600 ? Math.ceil(s) : 60);
  }
  return { status: code, body: r, headers };
}

/* ===== Limite de tentativas com chave errada, por IP ===== */
// O banco só conta os pedidos de quem tem chave certa. Chave errada é contada aqui, na memória da instância (outra
// instância conta do zero): depois de `max` recusas por janela, o IP espera. true = passou do limite.
export const clientIp = (headers: { get(name: string): string | null }): string =>
  (headers.get('x-forwarded-for') ?? '').split(',')[0].trim() || 'desconhecido';
export interface Recusas { n: number; reset: number }
export function blocked(hits: Map<string, Recusas>, ip: string, now: number, max = 20): boolean {
  const h = hits.get(ip);
  return !!h && h.reset >= now && h.n >= max;
}
export function noteRefusal(hits: Map<string, Recusas>, ip: string, now: number, windowMs = 60_000): void {
  const h = hits.get(ip);
  if (!h || h.reset < now) {
    if (hits.size > 5000) hits.clear();
    hits.set(ip, { n: 1, reset: now + windowMs });
  } else h.n += 1;
}
