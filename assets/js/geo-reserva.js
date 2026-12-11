// Reserva da busca por cidade, bairro ou endereço. Só é baixada quando a função do servidor (clinicas-proximas,
// action geocode) não consegue localizar o texto porque o serviço de mapas dela não respondeu.
//
// Ordem:
//  1. cidade já importada escrita com o estado ("Campinas, SP") ou escolhida no seletor: o centro sai do próprio banco
//     do IMED (a mediana das coordenadas dos locais reais da cidade), sem serviço de fora;
//  2. Nominatim, o serviço de busca do OpenStreetMap, chamado pelo navegador (só no envio da busca, nunca a cada
//     letra: a regra de uso dele proíbe completar enquanto se digita);
//  3. cidade importada escrita sem o estado, se só houver uma com esse nome.
// Nada é inventado: sem resposta, volta o erro e a página mostra a mensagem de sempre. Sem DOM e sem armazenamento:
// as regras também rodam no Node (tests/geo-reserva.test.mjs).

export const NOMINATIM = 'https://nominatim.openstreetmap.org/search';
// Quantos locais entram na conta do centro (o máximo que city_establishments devolve por chamada).
export const AMOSTRA = 200;

const UFS = ['AC', 'AL', 'AP', 'AM', 'BA', 'CE', 'DF', 'ES', 'GO', 'MA', 'MT', 'MS', 'MG', 'PA', 'PB', 'PR', 'PE', 'PI', 'RJ', 'RN', 'RS', 'RO', 'RR', 'SC', 'SP', 'SE', 'TO'];
const UF_DO_ESTADO = {
  'acre': 'AC', 'alagoas': 'AL', 'amapa': 'AP', 'amazonas': 'AM', 'bahia': 'BA', 'ceara': 'CE', 'distrito federal': 'DF',
  'espirito santo': 'ES', 'goias': 'GO', 'maranhao': 'MA', 'mato grosso': 'MT', 'mato grosso do sul': 'MS',
  'minas gerais': 'MG', 'para': 'PA', 'paraiba': 'PB', 'parana': 'PR', 'pernambuco': 'PE', 'piaui': 'PI',
  'rio de janeiro': 'RJ', 'rio grande do norte': 'RN', 'rio grande do sul': 'RS', 'rondonia': 'RO', 'roraima': 'RR',
  'santa catarina': 'SC', 'sao paulo': 'SP', 'sergipe': 'SE', 'tocantins': 'TO',
};

// Nome sem acento, sem maiúscula e sem pontuação, para comparar.
export const chave = (s) => String(s ?? '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();

export const ehCep = (q) => /^\s*\d{5}-?\d{3}\s*$/.test(String(q ?? ''));

// A cidade importada que o texto nomeia, ou null. comUf: a pessoa escreveu o estado junto ("Campinas, SP",
// "Campinas - SP", "Campinas/SP", "Campinas SP", "Campinas, São Paulo"). Nome repetido em mais de um estado sem o
// estado escrito não vale (não dá para saber qual é). Endereço ("Rua A, Campinas, SP") não é cidade.
export function acharCidade(q, cidades) {
  const lista = (Array.isArray(cidades) ? cidades : []).filter((c) => c && c.name && UFS.includes(String(c.uf).toUpperCase()));
  const uma = (nome, uf) => {
    const k = chave(nome);
    if (!k) return null;
    const achadas = lista.filter((c) => chave(c.name) === k && (!uf || String(c.uf).toUpperCase() === uf));
    return achadas.length === 1 ? achadas[0] : null;
  };
  const t = String(q ?? '').trim();
  if (!t || ehCep(t)) return null;
  // Estado em sigla no fim.
  const sigla = t.match(/^(.+?)[\s,/–-]+([A-Za-z]{2})$/);
  if (sigla && UFS.includes(sigla[2].toUpperCase())) {
    const c = uma(sigla[1], sigla[2].toUpperCase());
    if (c) return { cidade: c, comUf: true };
  }
  // Estado por extenso depois do último separador.
  const extenso = t.match(/^(.+)(?:,|\/|\s[–-]\s)\s*([^,/]+)$/);
  const uf = extenso ? UF_DO_ESTADO[chave(extenso[2])] : null;
  if (uf) {
    const c = uma(extenso[1], uf);
    if (c) return { cidade: c, comUf: true };
  }
  const c = uma(t, null);
  return c ? { cidade: c, comUf: false } : null;
}

const noBrasil = (lat, lng) => Number.isFinite(lat) && Number.isFinite(lng) && lat >= -33.9 && lat <= 5.4 && lng >= -74.1 && lng <= -28.6;

// Centro de uma cidade: a mediana das coordenadas dos locais reais dela (a mediana não se deixa puxar por um local
// com a coordenada errada). Sem local com coordenada, null.
export function centroDosLocais(linhas) {
  const pts = (Array.isArray(linhas) ? linhas : []).map((r) => ({ lat: Number(r?.lat), lng: Number(r?.lng) })).filter((p) => noBrasil(p.lat, p.lng));
  if (!pts.length) return null;
  const mediana = (v) => { const s = [...v].sort((a, b) => a - b), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
  const r5 = (n) => Math.round(n * 1e5) / 1e5;
  return { lat: r5(mediana(pts.map((p) => p.lat))), lng: r5(mediana(pts.map((p) => p.lng))) };
}

const T_ESTADO = ['state', 'region', 'state_district', 'country'];
const T_CIDADE = ['city', 'town', 'village', 'municipality', 'county'];
const T_BAIRRO = ['suburb', 'neighbourhood', 'quarter', 'city_district', 'district', 'borough', 'hamlet', 'locality'];

function precisaoNominatim(r) {
  const t = String(r?.addresstype ?? r?.type ?? '');
  if (t === 'postcode') return 'cep';
  if (T_ESTADO.includes(t)) return 'estado';
  if (T_CIDADE.includes(t)) return 'cidade';
  if (T_BAIRRO.includes(t)) return 'bairro';
  return 'endereco';
}

function ufNominatim(a) {
  const iso = String(a?.['ISO3166-2-lvl4'] ?? '').match(/^BR-([A-Z]{2})$/);
  return iso && UFS.includes(iso[1]) ? iso[1] : UF_DO_ESTADO[chave(a?.state)] ?? '';
}

// Resposta do Nominatim (format=jsonv2, addressdetails=1) no formato da função do servidor. Só vale resultado do
// Brasil com coordenada; resposta estranha ou vazia: null.
export function doNominatim(lista) {
  for (const r of Array.isArray(lista) ? lista : []) {
    const a = r?.address ?? {};
    const lat = Number(r?.lat), lng = Number(r?.lon);
    if (String(a.country_code ?? '').toLowerCase() !== 'br' || !noBrasil(lat, lng)) continue;
    const precision = precisaoNominatim(r);
    const uf = ufNominatim(a);
    const cidade = a.city || a.town || a.village || a.municipality || (precision === 'cidade' ? r.name : '') || '';
    const bairro = a.suburb || a.neighbourhood || a.city_district || a.quarter || '';
    let label;
    if (precision === 'estado') label = a.state || r.name || '';
    else {
      const rua = [a.road, a.house_number].filter(Boolean).join(', ');
      const nome = r.name && r.name !== a.road && r.name !== cidade ? r.name : '';
      const partes = precision === 'cidade' ? [cidade] : precision === 'cep' ? [a.postcode, bairro, cidade] : [nome, rua, bairro, cidade];
      const unicas = partes.filter((s, i, todas) => !!s && todas.indexOf(s) === i).slice(0, 3);
      label = unicas.join(', ');
      if (label && uf) label += ` - ${uf}`;
    }
    if (!label) continue;
    return { lat, lng, label, precision };
  }
  return null;
}

const erro = (code) => Object.assign(new Error(code), { code });

// Localiza o texto sem a função do servidor. rpc(fn, args): chamada ao banco da página; buscar: o fetch;
// cidade: a linha do seletor ({ ibge, name, uf }), quando a pessoa escolheu uma cidade da lista.
// Devolve { ok, lat, lng, label, precision, provider, reserva } ou lança um erro com code "not_found" (o serviço
// respondeu e não achou) ou "geocoder_unavailable" (ninguém respondeu).
export async function localizar(q, { rpc, buscar = globalThis.fetch, signal, cidade = null } = {}) {
  const texto = String(q ?? '').trim();
  const pronto = (g, reserva) => ({ ok: true, ...g, provider: reserva === 'banco' ? 'imed' : 'osm', reserva });
  const centroDe = async (c) => {
    const ibge = Number(c?.ibge);
    if (!Number.isInteger(ibge) || ibge <= 0 || typeof rpc !== 'function') return null;
    try {
      const centro = centroDosLocais(await rpc('city_establishments', { p_city: ibge, p_kind: null, p_limit: AMOSTRA, p_offset: 0 }));
      return centro ? pronto({ ...centro, label: `${c.name} - ${String(c.uf).toUpperCase()}`, precision: 'cidade' }, 'banco') : null;
    } catch (e) {
      if (e?.name === 'AbortError') throw e;
      return null;
    }
  };
  if (cidade) {
    const g = await centroDe(cidade);
    if (g) return g;
  }
  let achada = null;
  if (!cidade && typeof rpc === 'function') {
    try { achada = acharCidade(texto, await rpc('imported_cities', {})); } catch (e) { if (e?.name === 'AbortError') throw e; }
    if (achada?.comUf) {
      const g = await centroDe(achada.cidade);
      if (g) return g;
    }
  }
  let respondeu = false;
  try {
    const res = await buscar(`${NOMINATIM}?format=jsonv2&countrycodes=br&addressdetails=1&limit=5&accept-language=pt-BR&q=${encodeURIComponent(texto)}`, { signal, headers: { Accept: 'application/json' } });
    if (res.ok) {
      const g = doNominatim(await res.json());
      if (g) return pronto(g, 'nominatim');
      respondeu = true;
    }
  } catch (e) {
    if (e?.name === 'AbortError') throw e;
  }
  if (achada && !achada.comUf) {
    const g = await centroDe(achada.cidade);
    if (g) return g;
  }
  // CEP que o mapa público não conhece: não é "endereço não encontrado" (o CEP pode existir), é serviço em falta.
  throw erro(respondeu && !ehCep(texto) ? 'not_found' : 'geocoder_unavailable');
}
