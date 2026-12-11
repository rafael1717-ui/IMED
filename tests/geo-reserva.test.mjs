// Reserva da busca por cidade, bairro ou endereço (assets/js/geo-reserva.js): quando o serviço de mapas do servidor
// não responde, o site acha o ponto pelo banco do IMED (cidade já importada) ou pelo Nominatim, sem inventar nada.
// Rodar com: node --test tests/geo-reserva.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import * as R from '../assets/js/geo-reserva.js';

const ler = (p) => readFileSync(new URL(`../${p}`, import.meta.url), 'utf8');
const CIDADES = [
  { ibge: 3509502, name: 'Campinas', uf: 'SP', total: 1500 },
  { ibge: 3550308, name: 'São Paulo', uf: 'SP', total: 9000 },
  { ibge: 3304557, name: 'Rio de Janeiro', uf: 'RJ', total: 5000 },
  { ibge: 4202008, name: 'Balneário Camboriú', uf: 'SC', total: 200 },
  { ibge: 2111300, name: 'São Luís', uf: 'MA', total: 700 },
  { ibge: 2927408, name: 'Salvador', uf: 'BA', total: 2000 },
  { ibge: 4318705, name: 'São Leopoldo', uf: 'RS', total: 150 },
  { ibge: 3147105, name: 'Pará de Minas', uf: 'MG', total: 90 },
  { ibge: 2910800, name: 'Feira de Santana', uf: 'BA', total: 400 },
  { ibge: 4205407, name: 'Bom Jesus', uf: 'SC', total: 3 },
  { ibge: 4302303, name: 'Bom Jesus', uf: 'RS', total: 9 },
];
const NOMI_CAMPINAS = [{ lat: '-22.9056391', lon: '-47.0595640', category: 'boundary', type: 'administrative', addresstype: 'municipality', name: 'Campinas',
  address: { municipality: 'Campinas', state: 'São Paulo', 'ISO3166-2-lvl4': 'BR-SP', country: 'Brasil', country_code: 'br' } }];
const resposta = (corpo, status = 200) => ({ ok: status >= 200 && status < 300, status, json: async () => corpo });

test('cidade importada: com o estado escrito de vários jeitos, sem o estado, e o que não é cidade', () => {
  for (const q of ['Campinas, SP', 'campinas - sp', 'Campinas/SP', 'CAMPINAS SP', 'Campinas-SP', 'Campinas, São Paulo', 'Campinas - São Paulo', '  campinas ,  sp ']) {
    const a = R.acharCidade(q, CIDADES);
    assert.equal(a?.cidade.ibge, 3509502, q);
    assert.equal(a.comUf, true, q);
  }
  assert.deepEqual(R.acharCidade('Campinas', CIDADES), { cidade: CIDADES[0], comUf: false });
  assert.equal(R.acharCidade('sao luis', CIDADES)?.cidade.ibge, 2111300, 'sem acento');
  assert.equal(R.acharCidade('Balneario Camboriu, SC', CIDADES)?.cidade.ibge, 4202008);
  assert.equal(R.acharCidade('Pará de Minas', CIDADES)?.cidade.ibge, 3147105, 'nome de cidade que termina com nome de estado');
  assert.equal(R.acharCidade('Rio de Janeiro, RJ', CIDADES)?.cidade.ibge, 3304557);
  // Estado errado, endereço, bairro, CEP, texto vazio: não é cidade importada.
  for (const q of ['Campinas, RJ', 'Rua Barão de Jaguara 100, Campinas, SP', 'Vila Mariana', '13010-000', '', null, 'SP', 'Cambuí, Campinas']) {
    assert.equal(R.acharCidade(q, CIDADES), null, String(q));
  }
  // Mesmo nome em dois estados: só vale com o estado escrito.
  assert.equal(R.acharCidade('Bom Jesus', CIDADES), null);
  assert.equal(R.acharCidade('Bom Jesus, RS', CIDADES)?.cidade.ibge, 4302303);
  assert.equal(R.acharCidade('Bom Jesus - Santa Catarina', CIDADES)?.cidade.ibge, 4205407);
  // Lista estranha não quebra.
  assert.equal(R.acharCidade('Campinas', null), null);
  assert.equal(R.acharCidade('Campinas', [null, {}, { name: 'Campinas', uf: 'XX' }]), null);
});

test('centro da cidade: mediana dos locais reais; coordenada errada não puxa; sem local, nada', () => {
  const locais = [{ lat: -22.90, lng: -47.06 }, { lat: -22.91, lng: -47.05 }, { lat: -22.89, lng: -47.07 }, { lat: 10, lng: 10 }, { lat: null, lng: null }, { lat: -3.1, lng: -60.0 }];
  // O local de Manaus (coordenada de outra cidade) entra na conta e não tira o centro de Campinas.
  assert.deepEqual(R.centroDosLocais(locais), { lat: -22.895, lng: -47.065 });
  assert.deepEqual(R.centroDosLocais([{ lat: '-22.9', lng: '-47.06' }]), { lat: -22.9, lng: -47.06 });
  for (const v of [[], null, undefined, [{ lat: 0, lng: 0 }], [{ lat: 40, lng: -3 }], [{}]]) assert.equal(R.centroDosLocais(v), null);
});

test('Nominatim: cidade, bairro, endereço, CEP e estado no formato da função; fora do Brasil ou estranho, nada', () => {
  assert.deepEqual(R.doNominatim(NOMI_CAMPINAS), { lat: -22.9056391, lng: -47.059564, label: 'Campinas - SP', precision: 'cidade' });
  assert.deepEqual(R.doNominatim([{ lat: '-23.5891', lon: '-46.6342', addresstype: 'suburb', name: 'Vila Mariana',
    address: { suburb: 'Vila Mariana', city: 'São Paulo', state: 'São Paulo', 'ISO3166-2-lvl4': 'BR-SP', country_code: 'br' } }]),
  { lat: -23.5891, lng: -46.6342, label: 'Vila Mariana, São Paulo - SP', precision: 'bairro' });
  assert.deepEqual(R.doNominatim([{ lat: '-23.5614', lon: '-46.6559', addresstype: 'road', name: 'Avenida Paulista',
    address: { road: 'Avenida Paulista', suburb: 'Bela Vista', city: 'São Paulo', state: 'São Paulo', country_code: 'br' } }]),
  { lat: -23.5614, lng: -46.6559, label: 'Avenida Paulista, Bela Vista, São Paulo - SP', precision: 'endereco' });
  assert.deepEqual(R.doNominatim([{ lat: '-23.55', lon: '-46.66', addresstype: 'amenity', name: 'Hospital das Clínicas',
    address: { amenity: 'Hospital das Clínicas', road: 'Avenida Doutor Enéas Carvalho de Aguiar', house_number: '255', suburb: 'Cerqueira César', city: 'São Paulo', state: 'São Paulo', country_code: 'br' } }]).label,
  'Hospital das Clínicas, Avenida Doutor Enéas Carvalho de Aguiar, 255, Cerqueira César - SP');
  assert.deepEqual(R.doNominatim([{ lat: '-23.56', lon: '-46.65', addresstype: 'postcode', name: '01310-100',
    address: { postcode: '01310-100', suburb: 'Bela Vista', city: 'São Paulo', state: 'São Paulo', country_code: 'br' } }]),
  { lat: -23.56, lng: -46.65, label: '01310-100, Bela Vista, São Paulo - SP', precision: 'cep' });
  assert.deepEqual(R.doNominatim([{ lat: '-22', lon: '-49', addresstype: 'state', name: 'São Paulo', address: { state: 'São Paulo', country_code: 'br' } }]),
    { lat: -22, lng: -49, label: 'São Paulo', precision: 'estado' });
  // O primeiro resultado é de Portugal: vale o primeiro do Brasil.
  assert.equal(R.doNominatim([{ lat: '38.7', lon: '-9.1', addresstype: 'city', name: 'Lisboa', address: { city: 'Lisboa', country_code: 'pt' } }, ...NOMI_CAMPINAS]).label, 'Campinas - SP');
  for (const v of [[], null, {}, 'erro', [{ lat: 'x', lon: 'y', address: { country_code: 'br' } }], [{ lat: '-22', lon: '-47', address: { country_code: 'br' } }], [{ lat: '48.8', lon: '2.3', name: 'Paris', addresstype: 'city', address: { city: 'Paris', country_code: 'br' } }]]) {
    assert.equal(R.doNominatim(v), null);
  }
});

test('localizar: cidade com o estado sai do banco, sem chamar ninguém de fora', async () => {
  const chamadas = [];
  const rpc = async (fn, args) => { chamadas.push([fn, args]); return fn === 'imported_cities' ? CIDADES : [{ lat: -22.9, lng: -47.06 }, { lat: -22.92, lng: -47.04 }, { lat: -22.91, lng: -47.05 }]; };
  const buscar = async () => { throw new Error('não era para chamar o mapa de fora'); };
  assert.deepEqual(await R.localizar('Campinas, SP', { rpc, buscar }), { ok: true, lat: -22.91, lng: -47.05, label: 'Campinas - SP', precision: 'cidade', provider: 'imed', reserva: 'banco' });
  assert.deepEqual(chamadas, [['imported_cities', {}], ['city_establishments', { p_city: 3509502, p_kind: null, p_limit: 200, p_offset: 0 }]]);
  // Cidade escolhida no seletor: nem a lista de cidades é lida.
  chamadas.length = 0;
  const g = await R.localizar('Rio de Janeiro, RJ', { rpc, buscar, cidade: { ibge: 3304557, name: 'Rio de Janeiro', uf: 'RJ' } });
  assert.equal(g.label, 'Rio de Janeiro - RJ');
  assert.deepEqual(chamadas.map((c) => c[0]), ['city_establishments']);
});

test('localizar: endereço e bairro vão ao Nominatim; cidade sem estado só usa o banco se o Nominatim faltar', async () => {
  const urls = [];
  const rpc = async (fn) => (fn === 'imported_cities' ? CIDADES : [{ lat: -22.9, lng: -47.06 }]);
  const buscar = async (url, init) => { urls.push([url, init]); return resposta(NOMI_CAMPINAS); };
  const g = await R.localizar('Campinas', { rpc, buscar });
  assert.deepEqual(g, { ok: true, lat: -22.9056391, lng: -47.059564, label: 'Campinas - SP', precision: 'cidade', provider: 'osm', reserva: 'nominatim' });
  assert.equal(urls.length, 1);
  assert.equal(urls[0][0], 'https://nominatim.openstreetmap.org/search?format=jsonv2&countrycodes=br&addressdetails=1&limit=5&accept-language=pt-BR&q=Campinas');
  assert.deepEqual(urls[0][1].headers, { Accept: 'application/json' });
  // Nominatim fora do ar (recusa, queda ou resposta que não é JSON): a cidade de nome único sai do banco.
  for (const fora of [async () => resposta({}, 403), async () => { throw new TypeError('Failed to fetch'); }, async () => ({ ok: true, json: async () => { throw new SyntaxError('x'); } })]) {
    assert.deepEqual(await R.localizar('Campinas', { rpc, buscar: fora }), { ok: true, lat: -22.9, lng: -47.06, label: 'Campinas - SP', precision: 'cidade', provider: 'imed', reserva: 'banco' });
  }
  // Banco fora do ar: o Nominatim resolve sozinho.
  assert.equal((await R.localizar('Campinas, SP', { rpc: async () => { throw new Error('http 500'); }, buscar })).reserva, 'nominatim');
  // Cidade importada sem nenhum local com coordenada: o Nominatim resolve.
  assert.equal((await R.localizar('Campinas, SP', { rpc: async (fn) => (fn === 'imported_cities' ? CIDADES : []), buscar })).reserva, 'nominatim');
});

test('localizar: nada inventado — não achou é "not_found"; ninguém respondeu é "geocoder_unavailable"', async () => {
  const rpc = async (fn) => (fn === 'imported_cities' ? CIDADES : []);
  await assert.rejects(R.localizar('Rua que não existe 999999', { rpc, buscar: async () => resposta([]) }), (e) => e.code === 'not_found');
  await assert.rejects(R.localizar('Rua Augusta 500', { rpc, buscar: async () => resposta({}, 503) }), (e) => e.code === 'geocoder_unavailable');
  await assert.rejects(R.localizar('Rua Augusta 500', { rpc, buscar: async () => { throw new TypeError('Failed to fetch'); } }), (e) => e.code === 'geocoder_unavailable');
  await assert.rejects(R.localizar('Rua Augusta 500', { buscar: async () => resposta([{ lat: '48.8', lon: '2.3', addresstype: 'city', name: 'Paris', address: { country_code: 'fr' } }]) }), (e) => e.code === 'not_found');
  // CEP que o mapa público não conhece: o CEP pode existir, então não é "não encontrado".
  await assert.rejects(R.localizar('13010-000', { rpc, buscar: async () => resposta([]) }), (e) => e.code === 'geocoder_unavailable');
  // A pessoa começou outra busca: o cancelamento passa adiante, sem tentar mais nada.
  const cancelado = Object.assign(new Error('cancelada'), { name: 'AbortError' });
  let n = 0;
  await assert.rejects(R.localizar('Campinas', { rpc, buscar: async () => { n++; throw cancelado; } }), (e) => e.name === 'AbortError');
  assert.equal(n, 1);
  await assert.rejects(R.localizar('Campinas, SP', { rpc: async () => { throw cancelado; }, buscar: async () => { n++; return resposta(NOMI_CAMPINAS); } }), (e) => e.name === 'AbortError');
  assert.equal(n, 1, 'cancelada no banco: nem chama o mapa de fora');
});

test('páginas: a reserva só é baixada quando precisa; o Nominatim está liberado só onde há busca; privacidade conta', () => {
  const src = ler('assets/js/geo-reserva.js');
  assert.ok(!/^\s*import\b/m.test(src), 'sem import fixo');
  assert.ok(!/localStorage|sessionStorage|document\.|navigator\./.test(src), 'sem DOM, sem armazenamento e sem a localização do aparelho');
  for (const f of ['assets/js/perto.js', 'assets/js/inicio.js']) {
    const js = ler(f);
    assert.match(js, /await import\('\.\/geo-reserva\.js'\)/, `${f}: baixa a reserva só na hora`);
    assert.ok(!/^import .*geo-reserva/m.test(js), `${f}: sem import fixo da reserva`);
  }
  const csp = (p) => ler(p).match(/<meta http-equiv="Content-Security-Policy" content="([^"]+)">/)?.[1] ?? '';
  for (const p of ['index.html', 'perto.html']) assert.match(csp(p), /connect-src [^;]*https:\/\/nominatim\.openstreetmap\.org[;\s]/, p);
  for (const p of ['conta.html', 'painel.html', 'local.html', 'teleconsulta.html', 'medico.html', 'gestao.html']) assert.ok(!/nominatim/.test(csp(p)), `${p}: sem Nominatim`);
  const priv = ler('privacidade.html');
  assert.match(priv, /<b>Nominatim<\/b>[^<]*OpenStreetMap[^<]*seu navegador manda[^<]*digitou/);
  assert.match(priv, /Do seu navegador, a sua localização nunca vai para ele\./);
});
