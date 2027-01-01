#!/usr/bin/env bash
# Mantém o projeto do Supabase ativo: abre o site e faz consultas ao banco.
# Só lê: não cria, não altera, não apaga e não vê dado nenhum das solicitações.
set -euo pipefail

SITE_URL="${SITE_URL:?Informe o endereço do site em SITE_URL}"
SITE_URL="${SITE_URL%/}"

buscar() {
  curl --fail --silent --show-error --max-time 30 --retry 3 --retry-delay 20 --retry-all-errors "$@"
}

# 1. Abre o site, como um visitante
buscar -o /dev/null "$SITE_URL/"
echo "Site aberto: $SITE_URL"

# 2. Usa o mesmo endereço e a mesma chave pública que o site usa
config="$(buscar "$SITE_URL/config.js")"
url="$(sed -n 's/^[[:space:]]*url:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"$config")"
chave="$(sed -n 's/^[[:space:]]*chave:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"$config")"
if [[ -z "$url" || -z "$chave" ]]; then
  echo "Não encontrei url ou chave em config.js" >&2
  exit 1
fi

# 3. Consulta o banco (função no_ar, em supabase/schema.sql)
for rodada in 1 2 3; do
  resposta="$(buscar -X POST "$url/rest/v1/rpc/no_ar" -H "apikey: $chave" -H "Content-Type: application/json" -d '{}')"
  [[ "$resposta" == "true" ]] || { echo "Resposta inesperada do banco: $resposta" >&2; exit 1; }
  echo "Consulta ao banco OK ($rodada de 3)"
  [[ "$rodada" == 3 ]] || sleep "${PAUSA:-20}"
done

echo "Pronto: Supabase movimentado em $(date -u '+%d/%m/%Y %H:%M') UTC"
