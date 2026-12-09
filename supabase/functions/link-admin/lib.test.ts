// Testes das regras da função "link-admin" (rodam no Node: node --experimental-strip-types --test).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { acceptedKeys, keyHeaders, keyKind, linkType, pickRedirect, secretKey, SECRET_VARS, siteLink, tokenShape } from './lib.ts';

// Valores de mentira (nenhuma chave de verdade nos testes). A antiga é um token (JWT) no formato "a.b.c".
const SEC = 'sb_secret_falsa_1';
const ANTIGA_SERVICO = 'cabecalho-falso.servico-falso.assinatura-falsa';
const envDe = (vars: Record<string, string>) => (name: string): string | undefined => vars[name];
const SITE = 'https://exemplo.test/site/';
const ANTIGO = 'https://antigo.test/app/';

test('chaves: a secreta nova (SUPABASE_SECRET_KEYS) ganha e vai só no apikey; sem ela, a service_role antiga como antes', () => {
  const ambos = envDe({ SUPABASE_SECRET_KEYS: JSON.stringify({ default: SEC }), SUPABASE_SERVICE_ROLE_KEY: ANTIGA_SERVICO });
  assert.deepEqual(secretKey(ambos), { key: SEC, legacy: false });
  assert.deepEqual(keyHeaders(secretKey(ambos)), { apikey: SEC }, 'nova: nunca em Bearer');
  assert.equal(keyKind(secretKey(ambos)), 'nova');
  const antiga = envDe({ SUPABASE_SERVICE_ROLE_KEY: ANTIGA_SERVICO });
  assert.deepEqual(keyHeaders(secretKey(antiga)), { apikey: ANTIGA_SERVICO, Authorization: `Bearer ${ANTIGA_SERVICO}` });
  assert.equal(keyKind(secretKey(antiga)), 'antiga');
  // Depois de 31/12/2026 a antiga some do ambiente (ou para de valer): a função segue com a nova.
  const soNova = envDe({ SUPABASE_SECRET_KEYS: JSON.stringify({ default: SEC }) });
  assert.deepEqual(keyHeaders(secretKey(soNova)), { apikey: SEC });
  assert.equal(keyKind(secretKey(envDe({}))), 'ausente');
  assert.deepEqual(keyHeaders(secretKey(envDe({}))), {}, 'sem chave: nenhum cabeçalho (o banco recusa e a função responde 403)');
  assert.deepEqual(acceptedKeys(soNova, SECRET_VARS), [SEC]);
});

test('tipo do link: só "recovery" pedido com todas as letras; o resto é "magiclink"', () => {
  assert.equal(linkType('recovery'), 'recovery');
  for (const v of ['magiclink', 'RECOVERY', '', null, undefined, 1, {}, 'signup', 'invite']) assert.equal(linkType(v), 'magiclink');
});

test('redirect_to: só dentro do site (atual ou anterior), sem espaço nem "#"; fora disso, o padrão', () => {
  const sites = [SITE, ANTIGO];
  const padrao = `${SITE}gestao.html`;
  assert.equal(pickRedirect(`${SITE}painel.html`, sites, padrao), `${SITE}painel.html`);
  assert.equal(pickRedirect(`${ANTIGO}definir-senha.html`, sites, padrao), `${ANTIGO}definir-senha.html`, 'endereço anterior continua aceito');
  for (const ruim of ['https://outro.test/site/painel.html', 'https://exemplo.test/outro/', `${SITE}painel.html#x`, `${SITE}a b.html`,
    'javascript:alert(1)', '//exemplo.test/site/', 'https://exemplo.test.evil.test/site/', '', null, undefined, 7, {}]) {
    assert.equal(pickRedirect(ruim, sites, padrao), padrao, `recusado: ${String(ruim)}`);
  }
});

test('site_link: o próprio site confere o código; código fora do formato não vira link', () => {
  const cod = 'Abc_123-xyzABC_456-7890';
  assert.equal(siteLink(SITE, 'recovery', cod), `${SITE}definir-senha.html#token_hash=${cod}&type=recovery`);
  assert.equal(siteLink(SITE, 'magiclink', cod), `${SITE}painel.html#token_hash=${cod}&type=magiclink`);
  for (const ruim of ['curto', `${cod}&type=x`, `${cod} `, `${cod}#`, 'a'.repeat(201), '', null, undefined, 12345678901234567]) {
    assert.equal(siteLink(SITE, 'magiclink', ruim), null);
  }
});

test('token interno da fila: 64 letras hexadecimais minúsculas e mais nada', () => {
  assert.equal(tokenShape('a'.repeat(64)), true);
  assert.equal(tokenShape('0123456789abcdef'.repeat(4)), true);
  for (const ruim of ['a'.repeat(63), 'a'.repeat(65), 'A'.repeat(64), 'g'.repeat(64), '', null, undefined, 1]) assert.equal(tokenShape(ruim), false);
});
