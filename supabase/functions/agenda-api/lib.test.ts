// Testes das regras da função "agenda-api" (rodam no Node: node --experimental-strip-types --test).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  apiPath, blocked, checkSignature, clientIp, declaredTooLarge, hmacHex, httpAnswer, idempotencyKey, isJsonContent, keyHeaders,
  keyKind, MAX_BODY_BYTES, noteRefusal, parseApiKey, parseJsonObject, parseSignature, pathId, readLimited, type Recusas, route,
  secretKey, sha256Hex, signedPayload,
} from './lib.ts';

// Valores de mentira (nenhuma chave de verdade nos testes).
const SEC = 'sb_secret_falsa_1';
const ANTIGA_SERVICO = 'cabecalho-falso.servico-falso.assinatura-falsa';
const envDe = (vars: Record<string, string>) => (name: string): string | undefined => vars[name];
const PREFIXO = '0a1b2c3d';
const SEGREDO = 'ab'.repeat(32);
const CHAVE = `imed_teste_${PREFIXO}_${SEGREDO}`;
const bytes = (s: string) => new TextEncoder().encode(s);
const AGORA = 1_800_000_000_000;                     // um instante fixo (ms)
const T = Math.floor(AGORA / 1000);
const assinar = async (corpo: string, t = T, segredo = SEGREDO) => `t=${t},v1=${await hmacHex(segredo, signedPayload(t, bytes(corpo)))}`;

test('chaves do projeto: a secreta nova vai só no apikey; sem ela, a service_role antiga como antes', () => {
  const nova = envDe({ SUPABASE_SECRET_KEYS: JSON.stringify({ default: SEC }), SUPABASE_SERVICE_ROLE_KEY: ANTIGA_SERVICO });
  assert.deepEqual(keyHeaders(secretKey(nova)), { apikey: SEC }, 'nova: nunca em Bearer');
  assert.equal(keyKind(secretKey(nova)), 'nova');
  const antiga = envDe({ SUPABASE_SERVICE_ROLE_KEY: ANTIGA_SERVICO });
  assert.deepEqual(keyHeaders(secretKey(antiga)), { apikey: ANTIGA_SERVICO, Authorization: `Bearer ${ANTIGA_SERVICO}` });
  assert.deepEqual(keyHeaders(secretKey(envDe({}))), {}, 'sem chave: nenhum cabeçalho (o banco recusa e a função responde 500)');
});

test('chave da integração: só o formato exato passa (o resto é 401 sem ir ao banco)', () => {
  assert.deepEqual(parseApiKey(`Bearer ${CHAVE}`), { ambiente: 'teste', prefix: PREFIXO, secret: SEGREDO });
  assert.deepEqual(parseApiKey(`Bearer imed_prod_${PREFIXO}_${SEGREDO}`), { ambiente: 'prod', prefix: PREFIXO, secret: SEGREDO });
  const ruins: unknown[] = [
    null, undefined, 42, '', CHAVE, `bearer ${CHAVE}`, `Bearer  ${CHAVE}`, `Bearer ${CHAVE} `, ` Bearer ${CHAVE}`, `Basic ${CHAVE}`,
    `Bearer imed_producao_${PREFIXO}_${SEGREDO}`, `Bearer imed_teste_${PREFIXO.toUpperCase()}_${SEGREDO}`,
    `Bearer imed_teste_${PREFIXO}_${SEGREDO.slice(1)}`, `Bearer imed_teste_${PREFIXO}_${SEGREDO}a`, `Bearer imed_teste_${PREFIXO}x_${SEGREDO}`,
    `Bearer imed_teste_${PREFIXO}_${'zz'.repeat(32)}`, `Bearer imed_teste_${PREFIXO}_${SEGREDO}\n`, `Bearer ${SEC}`, `Bearer ${'a'.repeat(5000)}`,
  ];
  for (const r of ruins) assert.equal(parseApiKey(r), null, `recusa: ${String(r).slice(0, 40)}`);
});

test('sha256 e HMAC-SHA256 conferem com os valores públicos de referência', async () => {
  assert.equal(await sha256Hex('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  assert.equal(await sha256Hex(''), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
  // RFC 4231, caso de teste 2.
  assert.equal(await hmacHex('Jefe', bytes('what do ya want for nothing?')), '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
});

test('assinatura: confere "<t>.<corpo como veio>" com o segredo, com 5 minutos de tolerância', async () => {
  const corpo = '{"resource_id":"x","seq":1}';
  assert.deepEqual([...signedPayload(7, bytes('ab'))], [...bytes('7.ab')]);
  assert.deepEqual(parseSignature(`t=${T},v1=${'0f'.repeat(32)}`), { t: T, v1: '0f'.repeat(32) });
  for (const ruim of ['', 't=1,v1=aa', `t=${T}`, `v1=${'0f'.repeat(32)},t=${T}`, `t=${T},v1=${'0F'.repeat(32)}`, `t=${T}, v1=${'0f'.repeat(32)}`, `t=${T},v1=${'0f'.repeat(32)},v1=${'0f'.repeat(32)}`, 7, null]) {
    assert.equal(parseSignature(ruim), null, `assinatura fora do formato: ${String(ruim).slice(0, 30)}`);
  }
  assert.equal(await checkSignature(await assinar(corpo), SEGREDO, bytes(corpo), AGORA), 'ok');
  assert.equal(await checkSignature(await assinar(''), SEGREDO, bytes(''), AGORA), 'ok', 'corpo vazio (DELETE) também é assinado');
  assert.equal(await checkSignature(null, SEGREDO, bytes(corpo), AGORA), 'missing');
  assert.equal(await checkSignature('', SEGREDO, bytes(corpo), AGORA), 'missing');
  assert.equal(await checkSignature('qualquer coisa', SEGREDO, bytes(corpo), AGORA), 'malformed');
  // corpo trocado no caminho, segredo de outra chave, um espaço a mais
  assert.equal(await checkSignature(await assinar(corpo), SEGREDO, bytes(corpo.replace('1', '2')), AGORA), 'mismatch');
  assert.equal(await checkSignature(await assinar(corpo, T, 'cd'.repeat(32)), SEGREDO, bytes(corpo), AGORA), 'mismatch');
  assert.equal(await checkSignature(await assinar(corpo), SEGREDO, bytes(`${corpo} `), AGORA), 'mismatch');
  // relógio: 5 minutos para mais ou para menos valem; 5 minutos e 1 segundo, não
  assert.equal(await checkSignature(await assinar(corpo, T - 300), SEGREDO, bytes(corpo), AGORA), 'ok');
  assert.equal(await checkSignature(await assinar(corpo, T + 300), SEGREDO, bytes(corpo), AGORA), 'ok');
  assert.equal(await checkSignature(await assinar(corpo, T - 301), SEGREDO, bytes(corpo), AGORA), 'expired');
  assert.equal(await checkSignature(await assinar(corpo, T + 301), SEGREDO, bytes(corpo), AGORA), 'expired');
});

test('corpo: até 256 KB, JSON em UTF-8 e sempre um objeto', async () => {
  assert.equal(MAX_BODY_BYTES, 262144);
  assert.equal(declaredTooLarge('262144'), false);
  assert.equal(declaredTooLarge('262145'), true);
  assert.equal(declaredTooLarge(null), false, 'sem tamanho anunciado: quem decide é a leitura');
  assert.equal(declaredTooLarge('abc'), false);
  const fluxo = (partes: Uint8Array[]) => new ReadableStream<Uint8Array>({ start(c) { partes.forEach((p) => c.enqueue(p)); c.close(); } });
  assert.deepEqual([...(await readLimited(fluxo([bytes('ab'), bytes('cd')])))!], [...bytes('abcd')]);
  assert.equal((await readLimited(null))!.length, 0, 'sem corpo: zero bytes');
  assert.equal((await readLimited(fluxo([new Uint8Array(10)]), 10))!.length, 10, 'no limite passa');
  assert.equal(await readLimited(fluxo([new Uint8Array(6), new Uint8Array(5)]), 10), null, 'passou do limite: nulo');
  assert.deepEqual(parseJsonObject(bytes('{"a":1}')), { a: 1 });
  for (const ruim of ['', '[]', '[{"a":1}]', '"texto"', '7', 'null', '{a:1}', '{"a":1']) assert.equal(parseJsonObject(bytes(ruim)), null, `recusa ${ruim}`);
  assert.equal(parseJsonObject(new Uint8Array([0x7b, 0x22, 0xff, 0x22, 0x3a, 0x31, 0x7d])), null, 'UTF-8 quebrado');
  assert.equal(isJsonContent('application/json'), true);
  assert.equal(isJsonContent('Application/JSON; charset=UTF-8'), true);
  for (const ruim of [null, '', 'text/plain', 'application/x-www-form-urlencoded', 'application/json; charset=latin1', 'application/jsonx']) assert.equal(isJsonContent(ruim), false);
  assert.equal(idempotencyKey('A6000000-0000-4000-8000-00000000000F'), 'a6000000-0000-4000-8000-00000000000f');
  for (const ruim of [null, '', 'abc', 'a6000000-0000-4000-8000-00000000000', 'a6000000000040008000000000000001', ' a6000000-0000-4000-8000-000000000001']) assert.equal(idempotencyKey(ruim), null);
});

test('rotas: cada endereço leva à ação certa do banco; as da fase 6.1b respondem "ainda não"', () => {
  assert.equal(apiPath('/agenda-api/v1/ocupacao'), '/v1/ocupacao');
  assert.equal(apiPath('/functions/v1/agenda-api/v1/ocupacao/'), '/v1/ocupacao');
  assert.equal(apiPath('/v1/ocupacao'), '/v1/ocupacao');
  assert.equal(apiPath('/agenda-api'), null);
  assert.equal(apiPath('/agenda-api/v2/ocupacao'), null);
  const q = (s: string) => new URLSearchParams(s);
  assert.deepEqual(route('GET', '/agenda-api/v1/status-sincronizacao'), { kind: 'call', action: 'status', write: false, args: {} });
  assert.deepEqual(route('get', '/agenda-api/v1/disponibilidade', q('')), { kind: 'call', action: 'disponibilidade', write: false, args: {} });
  assert.deepEqual(route('GET', '/agenda-api/v1/disponibilidade', q('procedure_id=p1&from=2027-01-04&to=2027-01-05&outro=x&from=9')),
    { kind: 'call', action: 'disponibilidade', write: false, args: { procedure_id: 'p1', from: '2027-01-04', to: '2027-01-05' } }, 'só os três campos conhecidos');
  assert.deepEqual(route('PUT', '/agenda-api/v1/ocupacao'), { kind: 'call', action: 'ocupacao', write: true, args: {} });
  assert.deepEqual(route('POST', '/agenda-api/v1/bloqueios'), { kind: 'call', action: 'bloqueio_criar', write: true, args: {} });
  assert.deepEqual(route('DELETE', '/agenda-api/v1/bloqueios/ferias%20de%20julho'), { kind: 'call', action: 'bloqueio_remover', write: true, args: { external_id: 'ferias de julho' } });
  assert.deepEqual(route('DELETE', '/agenda-api/v1/bloqueios/B-77'), { kind: 'call', action: 'bloqueio_remover', write: true, args: { external_id: 'B-77' } });
  // a rota fixa não "vaza" de um pedido para o outro (os argumentos da disponibilidade são de cada pedido)
  assert.deepEqual(route('GET', '/agenda-api/v1/disponibilidade', q('')).kind === 'call' && route('GET', '/agenda-api/v1/disponibilidade', q('')), { kind: 'call', action: 'disponibilidade', write: false, args: {} });
  // fase 6.1b
  // (vão ao banco sem ler o corpo: ele confere a chave e responde "not_implemented")
  assert.deepEqual(route('POST', '/agenda-api/v1/agendamentos'), { kind: 'call', action: 'agendamento_criar', write: false, args: {} });
  assert.deepEqual(route('PATCH', '/agenda-api/v1/agendamentos/abc'), { kind: 'call', action: 'agendamento_alterar', write: false, args: {} });
  assert.deepEqual(route('POST', '/agenda-api/v1/agendamentos/abc/cancelar'), { kind: 'call', action: 'agendamento_cancelar', write: false, args: {} });
  assert.deepEqual(route('GET', '/agenda-api/v1/eventos'), { kind: 'call', action: 'eventos', write: false, args: {} });
  // método errado e endereço que não existe
  assert.deepEqual(route('POST', '/agenda-api/v1/ocupacao'), { kind: 'method_not_allowed', allow: 'PUT' });
  assert.deepEqual(route('GET', '/agenda-api/v1/bloqueios'), { kind: 'method_not_allowed', allow: 'POST' });
  assert.deepEqual(route('GET', '/agenda-api/v1/bloqueios/B-77'), { kind: 'method_not_allowed', allow: 'DELETE' });
  assert.deepEqual(route('DELETE', '/agenda-api/v1/agendamentos/abc'), { kind: 'method_not_allowed', allow: 'PATCH' });
  assert.deepEqual(route('OPTIONS', '/agenda-api/v1/ocupacao'), { kind: 'method_not_allowed', allow: 'PUT' }, 'sem CORS: OPTIONS não é atendido');
  for (const p of ['/agenda-api', '/agenda-api/', '/agenda-api/v1', '/agenda-api/v1/nada', '/agenda-api/v1/bloqueios/a/b', '/agenda-api/v1/ocupacao/x', '/outra/v1/ocupacao']) {
    assert.deepEqual(route('GET', p), { kind: 'not_found' }, p);
  }
  assert.equal(pathId('a%2Fb'), null, 'barra escondida');
  assert.equal(pathId('a%00b'), null, 'caractere de controle');
  assert.equal(pathId('%E0%A4%A'), null, 'endereço quebrado');
  assert.equal(pathId('x'.repeat(121)), null);
  assert.equal(pathId('x'.repeat(120)), 'x'.repeat(120));
  assert.deepEqual(route('DELETE', '/agenda-api/v1/bloqueios/a%2Fb'), { kind: 'not_found' });
});

test('resposta do banco → HTTP: cada status com o seu código; o inesperado vira 500 sem detalhe', () => {
  const cod = (status: string, extra: Record<string, unknown> = {}) => httpAnswer({ status, ...extra }).status;
  assert.equal(cod('ok'), 200);
  assert.equal(cod('unauthorized'), 401);
  assert.equal(cod('forbidden', { reason: 'paused' }), 403);
  assert.equal(cod('forbidden', { reason: 'scope', scope: 'ocupacao:espelhar' }), 403);
  for (const s of ['not_found', 'unknown_action']) assert.equal(cod(s), 404, s);
  for (const s of ['stale_snapshot', 'idempotency_conflict', 'has_appointments', 'external_id_conflict', 'resource_not_external', 'resource_inactive', 'capacity_not_supported', 'agenda_not_started']) assert.equal(cod(s), 409, s);
  for (const s of ['invalid', 'invalid_period']) assert.equal(cod(s), 422, s);
  assert.equal(cod('not_implemented'), 501);
  // o corpo do banco sai como veio (só códigos e números)
  assert.deepEqual(httpAnswer({ status: 'stale_snapshot', current_seq: 9 }), { status: 409, body: { status: 'stale_snapshot', current_seq: 9 }, headers: {} });
  assert.deepEqual(httpAnswer({ status: 'ok', applied: 2, replay: true }).body, { status: 'ok', applied: 2, replay: true });
  // muitos pedidos: Retry-After do banco (ou 60 s se vier estranho)
  assert.deepEqual(httpAnswer({ status: 'rate_limited', retry_after: 17 }), { status: 429, body: { status: 'rate_limited', retry_after: 17 }, headers: { 'Retry-After': '17' } });
  assert.equal(httpAnswer({ status: 'rate_limited' }).headers['Retry-After'], '60');
  assert.equal(httpAnswer({ status: 'rate_limited', retry_after: -5 }).headers['Retry-After'], '60');
  // erro: nada do banco sai (nem o código do erro)
  for (const ruim of [null, undefined, 'texto', 7, [], {}, { status: 7 }, { status: 'error', code: '23P01' }, { status: 'toString' }, { status: 'constructor' }, { message: 'x' }]) {
    assert.deepEqual(httpAnswer(ruim), { status: 500, body: { status: 'error' }, headers: {} }, JSON.stringify(ruim));
  }
});

test('chave errada: depois de 20 recusas num minuto o IP espera (por instância)', () => {
  const hits = new Map<string, Recusas>();
  const cab = (v: string | null) => ({ get: (n: string) => (n === 'x-forwarded-for' ? v : null) });
  assert.equal(clientIp(cab('203.0.113.7, 10.0.0.1')), '203.0.113.7');
  assert.equal(clientIp(cab(null)), 'desconhecido');
  const ip = '203.0.113.7';
  assert.equal(blocked(hits, ip, 1000), false);
  for (let i = 0; i < 19; i++) noteRefusal(hits, ip, 1000 + i);
  assert.equal(blocked(hits, ip, 2000), false, '19 recusas: ainda passa');
  noteRefusal(hits, ip, 2000);
  assert.equal(blocked(hits, ip, 2001), true, '20 recusas: espera');
  assert.equal(blocked(hits, '198.51.100.9', 2001), false, 'outro IP não paga');
  assert.equal(blocked(hits, ip, 1000 + 60_001), false, 'janela nova: volta a passar');
  noteRefusal(hits, ip, 1000 + 60_001);
  assert.equal(hits.get(ip)!.n, 1, 'a contagem recomeça');
});
