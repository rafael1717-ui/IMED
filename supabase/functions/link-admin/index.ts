// Edge Function "link-admin": gera o link de entrada (magic link) ou de recuperação de senha (recovery) de um
// administrador do IMED SEM enviar e-mail, para quando o envio de e-mail do Supabase Auth não está configurado.
// Só o próprio banco chama (pg_net), com o token interno da fila no cabeçalho x-imed-token (conferido por
// check_internal_token). Só gera link para e-mail que está em public.admin_emails.
// PUBLICAR COM verify_jwt=false (como sempre foi):
//   supabase functions deploy link-admin --no-verify-jwt --project-ref pyoqiecupxhdzigjudyd
// Nenhum segredo aqui: a URL e a chave secreta vêm do ambiente que o Supabase dá à função (SUPABASE_URL e
// SUPABASE_SECRET_KEYS; sem a nova, a service_role antiga, enquanto existir). A leitura das chaves e a regra dos
// cabeçalhos ficam no lib.ts (o mesmo bloco das outras funções): a chave nova vai só no "apikey".
//
// Corpo (JSON): { "email": "...", "type": "magiclink" | "recovery" (padrão magiclink), "redirect_to": "..." (opcional) }
//   - magiclink: a pessoa entra e cai em redirect_to (padrão: gestao.html).
//   - recovery: a pessoa entra e cai em redirect_to (padrão: definir-senha.html) para definir ou trocar a senha;
//     o link vale 1 h e 1 uso (regras do Supabase Auth). Qualquer página do site que receba um link
//     type=recovery leva para definir-senha.html (assets/js/auth.js, handleRedirect).
//   - redirect_to só dentro do site (SITE_URL ou, durante uma troca de endereço, um dos SITE_ANTERIORES); fora dele,
//     usa o padrão (sempre no endereço atual). O endereço também precisa estar em Authentication → URL Configuration →
//     Redirect URLs do Supabase, senão o Auth manda para o Site URL de lá.
//   - a resposta traz também "site_link": o mesmo acesso num link que o PRÓPRIO SITE confere
//     (#token_hash=...&type=..., lido por assets/js/auth.js, handleRedirect, com POST /auth/v1/verify). Ele não passa
//     pelo redirecionamento do Supabase Auth, então funciona mesmo sem o endereço do site em URL Configuration. Vale
//     1 h e 1 uso, como o outro; usar um dos dois gasta o código (prefira o site_link).
//   - admin sem conta: se o e-mail está em admin_emails mas ainda não existe em Authentication > Users, a conta é
//     criada aqui (e-mail já confirmado, sem senha: a pessoa define a senha pelo link) e a resposta traz created: true.
//   - { "action": "ping" }: conferência depois de publicar; responde qual chave está em uso ("nova" ou "antiga") e se
//     o banco e o serviço de login a aceitam. Não gera link nem devolve dado de conta.
// Como chamar pelo SQL (pg_net), sem e-mail:
//   select net.http_post(url := (select value from private.app_settings where key = 'functions_url') || '/link-admin',
//     headers := jsonb_build_object('Content-Type', 'application/json', 'x-imed-token', (select token from private.app_tokens where name = 'importer')),
//     body := jsonb_build_object('email', '<e-mail do admin>', 'type', 'recovery'));
//   e depois ler o link em net._http_response (apagar a linha depois de usar: o link é segredo).
import { keyHeaders, keyKind, linkType, pickRedirect, secretKey, siteLink, tokenShape } from './lib.ts';

const env = (name: string) => Deno.env.get(name);
const URL_ = env('SUPABASE_URL') ?? '';
// Chave secreta (nova; sem ela, a service_role antiga) para o banco e para o serviço de login.
const SECRET_KEY = secretKey(env);
// >>> endereco-do-site (bloco mantido por scripts/trocar-endereco.mjs; não edite à mão, rode o script)
// SITE_URL: endereço público do site. SITE_ANTERIORES: endereços que o site já teve e que continuam aceitos em
// redirect_to enquanto o site antigo existir (para tirar um: node scripts/trocar-endereco.mjs --esquecer=<endereço>).
const SITE_URL = 'https://rafael1717-ui.github.io/IMED/';
const SITE_ANTERIORES: string[] = ['https://drrafaelpereirabarreto-code.github.io/testedoapp/'];
// <<< endereco-do-site
const SITES = [SITE_URL, ...SITE_ANTERIORES];
const DEFAULT_REDIRECT: Record<string, string> = { magiclink: `${SITE_URL}gestao.html`, recovery: `${SITE_URL}definir-senha.html` };
const h = { ...keyHeaders(SECRET_KEY), 'Content-Type': 'application/json' };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
async function rpc(fn: string, args: unknown) {
  const r = await fetch(`${URL_}/rest/v1/rpc/${fn}`, { method: 'POST', headers: h, body: JSON.stringify(args) });
  return r.ok ? r.json() : null;
}
Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ ok: false }, 405);
  const tok = req.headers.get('x-imed-token') ?? '';
  if (!tokenShape(tok) || (await rpc('check_internal_token', { p_name: 'importer', p_token: tok })) !== true) return json({ ok: false, error: 'forbidden' }, 403);
  const body = await req.json().catch(() => ({}));
  // "ping": conferência depois de publicar, sem gerar link. Diz qual chave a função usa (nova ou antiga, nunca a
  // chave) e se o serviço de login a aceita (só o código da resposta; nenhum dado de conta sai daqui). Quem chegou
  // aqui já passou pelo token interno, que é conferido no banco com a mesma chave.
  if (body?.action === 'ping') {
    const login = await fetch(`${URL_}/auth/v1/admin/users?page=1&per_page=1`, { headers: h }).then((r) => r.status).catch(() => 0);
    return json({ ok: login === 200, chave: keyKind(SECRET_KEY), banco: true, login });
  }
  const { email } = body ?? {};
  if (typeof email !== 'string') return json({ ok: false, error: 'invalid' }, 400);
  const type = linkType(body?.type);
  const redirect_to = pickRedirect(body?.redirect_to, SITES, DEFAULT_REDIRECT[type]);
  const e = email.trim().toLowerCase();
  const ok = await fetch(`${URL_}/rest/v1/admin_emails?select=email&email=eq.${encodeURIComponent(e)}`, { headers: h }).then((r) => r.json()).catch(() => []);
  if (!Array.isArray(ok) || !ok.length) return json({ ok: false, error: 'not_admin' }, 403);
  const gerar = () => fetch(`${URL_}/auth/v1/admin/generate_link`, { method: 'POST', headers: h, body: JSON.stringify({ type, email: e, redirect_to }) });
  let r = await gerar();
  let b = await r.json().catch(() => ({}));
  let created = false;
  // Admin que ainda não tem conta: cria (e-mail confirmado, sem senha) e gera de novo. Só chega aqui quem está em
  // admin_emails; "já existe" (422) na criação não é erro: outra chamada criou antes.
  if (!r.ok && [400, 404, 422].includes(r.status)) {
    const c = await fetch(`${URL_}/auth/v1/admin/users`, { method: 'POST', headers: h, body: JSON.stringify({ email: e, email_confirm: true }) });
    if (c.ok || c.status === 422) {
      created = c.ok;
      r = await gerar();
      b = await r.json().catch(() => ({}));
    }
  }
  if (!r.ok) return json({ ok: false, error: 'auth', status: r.status, msg: b?.msg ?? b?.error_description ?? null }, 502);
  const hashed = b.hashed_token ?? b?.properties?.hashed_token ?? null;
  const site_link = siteLink(SITE_URL, type, hashed);
  return json({ ok: true, type, created, link: b.action_link ?? b?.properties?.action_link ?? null, site_link });
});
