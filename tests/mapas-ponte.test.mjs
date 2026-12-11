// Ponte dos mapas (rota gratuita do importador pelo banco): o que a migração mapas_ponte e a função importar-clinicas
// têm de combinar. As regras de verdade são testadas no banco (supabase/tests/610_mapas_ponte.sql) e na função
// (supabase/functions/importar-clinicas/lib.test.ts). Rodar com: node --test tests/mapas-ponte.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const read = (f) => readFileSync(join(ROOT, f), 'utf8');
const NOME = readdirSync(join(ROOT, 'supabase/migrations')).find((f) => f.endsWith('_mapas_ponte.sql'));
const MIG = read(`supabase/migrations/${NOME}`);
const SQL = MIG.split('\n').filter((l) => !l.startsWith('--')).join('\n');
const IMP = read('supabase/functions/importar-clinicas/index.ts');

test('o banco: só o servidor chama, o endereço do serviço é fixo e o ponto sai arredondado, no nível da cidade', () => {
  assert.ok(readdirSync(join(ROOT, 'supabase/volta')).includes(NOME), 'supabase/volta/<mesmo nome>.sql');
  for (const fn of ['mapas_pedir(text, jsonb, text)', 'mapas_resposta(bigint)']) {
    assert.ok(MIG.includes(`revoke all on function public.${fn} from public, anon, authenticated;\ngrant execute on function public.${fn} to service_role;`), fn);
  }
  assert.equal((SQL.match(/if coalesce\(auth\.role\(\), ''\) <> 'service_role' then return jsonb_build_object\('status', 'forbidden'\); end if;/g) || []).length, 2, 'e as duas conferem de novo por dentro');
  // um endereço de internet só, e ele não vem de quem chama
  assert.deepEqual(SQL.match(/https?:\/\/[^'\s]+/g), ['https://nominatim.openstreetmap.org/']);
  assert.match(SQL, /url := 'https:\/\/nominatim\.openstreetmap\.org\/' \|\| v_caminho,/);
  assert.deepEqual([...SQL.matchAll(/v_caminho := '([a-z]+)';/g)].map((m) => m[1]), ['reverse', 'search']);
  assert.equal((SQL.match(/net\.http_(get|post)\(/g) || []).length, 1, 'uma chamada só');
  // o ponto: 3 casas (~110 m), só o Brasil, resposta no nível da cidade
  assert.match(SQL, /v_lat := round\(\(p_dados ->> 'lat'\)::numeric, 3\);\n\s+v_lng := round\(\(p_dados ->> 'lng'\)::numeric, 3\);/);
  assert.match(SQL, /'zoom', '10'/);
  assert.match(SQL, /'countrycodes', 'br'/);
  // o ritmo e o teto
  assert.match(SQL, /proximo = v_agora \+ interval '1100 milliseconds'/);
  assert.match(SQL, /if v_estado\.pedidos >= 3000 then return jsonb_build_object\('status', 'limit'\); end if;/);
  // a resposta é apagada quando é lida, e o pedido em aberto não guarda ponto nem endereço
  assert.match(SQL, /delete from net\._http_response where id = p_id;\n\s+delete from private\.mapas_pedidos where id = p_id;/);
  const tabela = SQL.slice(SQL.indexOf('create table if not exists private.mapas_pedidos ('), SQL.indexOf("comment on table private.mapas_pedidos"));
  assert.deepEqual([...tabela.matchAll(/^  ([a-z_]+) (?:bigint|text|timestamptz)\b/gm)].map((m) => m[1]), ['id', 'tipo', 'criado_em']);
  // nada do site chama a ponte, e a ponte não toca em dado de paciente
  assert.doesNotMatch(SQL, /appointment|patient|paciente|prontuario/);
});

test('a função: a ponte é a terceira opção (Photon, Nominatim, ponte) e só leva o ponto arredondado ou o endereço do cadastro', () => {
  assert.match(IMP, /async function mapas<T>\(photon: \(\) => Promise<T>, reserva: \(\) => Promise<T>, pelaPonte: \(\) => Promise<T>\): Promise<T> \{/);
  const corpo = IMP.slice(IMP.indexOf('async function mapas<T>('), IMP.indexOf('async function ponte('));
  assert.ok(corpo.indexOf('await photon()') < corpo.indexOf('await reserva()') && corpo.indexOf('await reserva()') < corpo.indexOf('await pelaPonte()'));
  assert.equal((IMP.match(/await ponte\(/g) || []).length, 2);
  assert.match(IMP, /await ponte\('cidade_do_ponto', pontoDaPonte\(lat, lng\)\)/);
  assert.match(IMP, /await ponte\('endereco', \{ q: q\.slice\(0, 300\) \}\)/);
  assert.match(IMP, /rpc\('mapas_pedir', \{ p_tipo: tipo, p_dados: dados, p_agente: UA \}\)/);
  assert.match(IMP, /rpc\('mapas_resposta', \{ p_id: id \}\)/);
  // a busca do paciente (clinicas-proximas) não usa a ponte: o que a pessoa digita não passa pelo banco
  assert.doesNotMatch(read('supabase/functions/clinicas-proximas/index.ts'), /mapas_pedir|mapas_resposta/);
  for (const f of readdirSync(join(ROOT, 'assets/js')).filter((x) => x.endsWith('.js'))) assert.doesNotMatch(read(`assets/js/${f}`), /mapas_pedir|mapas_resposta/, f);
});
