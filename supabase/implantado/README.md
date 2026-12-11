# Cópia do que está no ar (Edge Functions do Supabase)

Esta pasta guarda, arquivo por arquivo, o texto exato que foi enviado ao Supabase na última publicação de cada função.
Serve para duas coisas: saber o que está na produção mesmo quando `supabase/functions/` já andou para a frente, e
republicar a versão que está no ar se for preciso. Não se edita à mão; só o bloco `endereco-do-site` dos `index.ts` é
mantido pelo `scripts/trocar-endereco.mjs` (para a cópia já sair com o endereço certo numa republicação).

| Função | Versão | Publicada em | `verify_jwt` | Igual a `supabase/functions/`? |
|--------|--------|--------------|--------------|--------------------------------|
| `importar-clinicas` | 9 | 09/12/2026 | desligado | `index.ts` igual; `lib.ts` igual menos 2 linhas (nota abaixo) |
| `clinicas-proximas` | 9 | 11/12/2026 | desligado | sim, os dois arquivos |
| `link-admin` | 5 | 11/12/2026 | desligado | sim, os dois arquivos |
| `agenda-api` | 1 | 11/12/2026 | desligado | sim, os dois arquivos |

As três primeiras leem as chaves novas do Supabase (`SUPABASE_PUBLISHABLE_KEYS` e `SUPABASE_SECRET_KEYS`) e conferem a chave de quem
chama no próprio código (por isso o `verify_jwt` desligado). Publicadas a partir do ramo `ci/chaves-funcoes` (commit
`3dc5ca0f`), com o "pode publicar" do dono de 09/12/2026.

A `agenda-api` (iMed Agenda 6.1a: a porta do sistema da clínica) foi publicada pela primeira vez em 11/12/2026, a partir
do ramo `ci/publicar-1211` (commit `c8dcb281`), com o "pode publicar" do dono do mesmo dia, depois da migração
`20261211164816_agenda_integracao`. Quem chama não tem token do Supabase: a função confere a chave da integração (por
isso o `verify_jwt` desligado) e chama o banco com a chave secreta nova. Conferido na produção: sem chave, com chave
fora do formato ou com chave desconhecida → 401; endereço que não existe → 404. Não tem o bloco `endereco-do-site`
(não é chamada por página nenhuma).

A `agenda-saida` (envio dos avisos por e-mail, 5.3) **não está publicada**: espera o e-mail do IMED num domínio
verificado e os segredos dela.

## Nota: as 2 linhas do `importar-clinicas/lib.ts`

Nas linhas 104 e 265, o código do repositório escreve o intervalo dos acentos como texto (`/[̀-ͯ]/`). Na
publicação, a ferramenta trocou esse texto pelos dois caracteres de verdade (U+0300 e U+036F, que não aparecem na
tela). Para o programa é o mesmo intervalo: tira os acentos do mesmo jeito. O `clinicas-proximas/lib.ts` já usa os
caracteres de verdade no repositório, por isso lá não houve diferença.

## Volta

- `clinicas-proximas` versão 8 (a de antes, com `verify_jwt` ligado): `git show 1d29a1ac:supabase/implantado/clinicas-proximas/index.ts`
  e `.../lib.ts`.
- `importar-clinicas` de antes (versão 8, praticamente o commit `6c130129`): `git show 6c130129:supabase/functions/importar-clinicas/index.ts` (e `lib.ts`).
- `link-admin` versão 4 (um arquivo só): `git show 9d64ba2a:supabase/functions/link-admin/index.ts`.
- `agenda-api`: não há versão anterior. Para tirar do ar, apagar a função no painel do Supabase (nenhuma clínica tem
  integração criada); a volta do banco é `supabase/volta/20261211164816_agenda_integracao.sql`.
