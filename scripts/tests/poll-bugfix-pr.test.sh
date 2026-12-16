#!/usr/bin/env bash
# Prueba de .claude/skills/qa-watch-bugfix/scripts/poll-bugfix-pr.sh sin red: un gh falso en el PATH sirve una lista
# de PR fusionados en orden de creación (como gh pr list) y aplica --limit, --search «merged:>=…» y
# «sort:updated-desc» y --jq igual que GitHub (comprobado contra el repositorio real, external-facts.md).
#   - La base por defecto es el último mergedAt, no el del último PR creado (revisión profunda I2).
#   - Un PR creado hace mucho y fusionado ahora se ve aunque haya más de 100 PR creados después.
#   - --since con desplazamiento horario compara instantes, no texto; --since inválido sale 2.
#   - Coincidencias ordenadas por mergedAt; títulos casi iguales (fix(ci), docs: BUG-) no cuentan.
#   - mergedAt va por segundos: un fix fusionado en el mismo segundo que la base se ve; los PR que ya estaban
#     fusionados en ese segundo al empezar, o listados en --since (--since 43,42), no (revisión profunda, re-revisión
#     hallazgo 2; Codex local P2).
#   - Un listado fallido o ilegible no es «none»: --once sale 3; en segundo plano se registra y se reintenta.
# Uso: bash scripts/tests/poll-bugfix-pr.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# shellcheck disable=SC2016
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.claude/skills/qa-watch-bugfix/scripts/poll-bugfix-pr.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0

mkdir -p "$work/bin"
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh falso: «pr view N --json mergedAt --jq …» y «pr list … [--limit n] [--search q] --json … [--jq e]» sobre
# $STUB_PRS (array JSON en orden de creación descendente, con number, title, mergedAt, updatedAt).
echo "$*" >> "$STUB_LOG"
# The poll listing (--json number,title,mergedAt) can fail ($STUB_LIST_FAILS times, counted in $STUB_LOG.fails) or
# answer something that is not JSON ($STUB_LIST_GARBAGE).
case "$*" in *number,title,mergedAt*)
  fails="$(cat "$STUB_LOG.fails" 2> /dev/null || echo 0)"
  if [ "$fails" -lt "${STUB_LIST_FAILS:-0}" ]; then
    echo $((fails + 1)) > "$STUB_LOG.fails"; echo "error connecting to api.github.com" >&2; exit 1
  fi
  [ -z "${STUB_LIST_GARBAGE:-}" ] || { echo "<html>rate limited</html>"; exit 0; } ;;
esac
jq_expr="" limit=30 search="" view=""
[ "$1 $2" = "pr view" ] && view="$3"
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) jq_expr="$2"; shift 2 ;;
    --limit) limit="$2"; shift 2 ;;
    --search) search="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$view" ]; then
  out="$(jq -c --argjson n "$view" '.[] | select(.number == $n)' "$STUB_PRS")"
else
  merged_ge="$(sed -n 's/.*merged:>=\([^ ]*\).*/\1/p' <<< "$search")"
  sort_updated=0; case "$search" in *sort:updated-desc*) sort_updated=1 ;; esac
  out="$(jq -c --arg ge "$merged_ge" --argjson lim "$limit" --argjson su "$sort_updated" '
    (if $ge == "" then . else map(select((.mergedAt | fromdateiso8601) >= ($ge | fromdateiso8601))) end)
    | (if $su == 1 then sort_by(.updatedAt) | reverse else . end) | .[:$lim]' "$STUB_PRS")"
fi
if [ -n "$jq_expr" ]; then jq -r "$jq_expr" <<< "$out"; else printf '%s\n' "$out"; fi
STUB
chmod +x "$work/bin/gh"

indent() { while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$1"; }
# run <prs json> <args…>: sets $out, $code, $log
run() {
  printf '%s' "$1" > "$work/prs.json"; shift
  : > "$work/gh.log"; rm -f "$work/gh.log.fails"
  code=0
  out="$(cd "$work/repo" && STUB_PRS="$work/prs.json" STUB_LOG="$work/gh.log" PATH="$work/bin:$PATH" \
    timeout 20 bash "$script" --once "$@" 2>&1)" || code=$?
  log="$(cat "$work/gh.log")"
}
check() {
  cases=$((cases + 1))
  if eval "$2"; then echo "ok   $1"; else
    echo "FAIL $1: no se cumple: $2"; indent "code: $code
out: $out
gh: $log"; failures=$((failures + 1))
  fi
}
git init -q "$work/repo"
pr() { # number title mergedAt [updatedAt]
  jq -nc --argjson n "$1" --arg t "$2" --arg m "$3" --arg u "${4:-$3}" '{number: $n, title: $t, mergedAt: $m, updatedAt: $u}'
}
list() { jq -sc . ; }

# 1. Base por defecto: el PR creado último (#20) se fusionó antes que #10 (creado antes, fusionado después). La base es
#    el mergedAt de #10, así que #10 ya estaba fusionado al empezar y no se informa.
prs="$( { pr 20 "feat: nueva" 2026-11-20T10:00:00Z; pr 10 "fix: arregla BUG-X-001" 2026-11-20T11:00:00Z; } | list)"
run "$prs"
check "base por defecto = último mergedAt, no el del último PR creado: nada nuevo" '[ "$code" = 1 ] && grep -q "after 2026-11-20T11:00:00Z" <<< "$out"'

# 2. Un fix creado hace mucho (el más antiguo) y fusionado tras la base, con 120 PR creados después: se ve.
prs="$( { for i in $(seq 200 -1 81); do pr "$i" "feat: f$i" 2026-11-19T08:00:00Z; done
          pr 5 "fix: largo BUG-X-002" 2026-11-20T12:00:00Z; } | list)"
run "$prs" --since 2026-11-20T09:00:00Z
check "fix creado antes de 120 PR y fusionado tras --since: FOUND" '[ "$code" = 0 ] && grep -q "^#5 2026-11-20T12:00:00Z fix: largo" <<< "$out"'
check "el sondeo pide a GitHub los PR fusionados desde --since (merged:>=)" 'grep -q "merged:>=2026-11-20T09:00:00Z" <<< "$log"'

# 3. --since con desplazamiento: 10:00-06:00 = 16:00Z; un fix fusionado a las 12:00Z es anterior y no cuenta.
prs="$( { pr 7 "fix: antes" 2026-11-20T12:00:00Z; pr 6 "fix: viejo" 2026-11-19T12:00:00Z; } | list)"
run "$prs" --since 2026-11-20T10:00:00-06:00
check "--since con desplazamiento compara instantes: 12:00Z < 16:00Z, nada" '[ "$code" = 1 ] && ! grep -q "^#7" <<< "$out"'
prs="$( { pr 8 "fix: después" 2026-11-20T16:00:01Z; pr 7 "fix: igual" 2026-11-20T16:00:00Z; } | list)"
run "$prs" --since 2026-11-20T10:00:00-06:00
check "--since con desplazamiento: estrictamente después (16:00:01Z sí, 16:00:00Z no)" '[ "$code" = 0 ] && grep -q "^#8 " <<< "$out" && ! grep -q "^#7 " <<< "$out"'
run "$prs" --since "ayer por la tarde"
check "--since inválido: sale 2 sin esperar" '[ "$code" = 2 ]'

# 4. Orden por mergedAt y títulos casi iguales.
prs="$( { pr 30 "fix: segundo" 2026-11-20T15:00:00Z; pr 31 "Fix: primero" 2026-11-20T14:00:00Z
          pr 32 "fix(ci): no" 2026-11-20T14:30:00Z; pr 33 "docs: cita BUG-X-003" 2026-11-20T14:40:00Z
          pr 34 "feat: corrige BUG-X-004" 2026-11-20T14:50:00Z; } | list)"
run "$prs" --since 2026-11-20T13:00:00Z
check "coincidencias en orden de mergedAt" '[ "$(grep "^#" <<< "$out" | cut -d" " -f1 | tr "\n" " ")" = "#31 #34 #30 " ]'
check "fix(ci) y docs con BUG- no cuentan" '! grep -qE "^#3[23] " <<< "$out"'

# 5. --since número de PR: su mergedAt es la base.
prs="$( { pr 41 "fix: nuevo" 2026-11-20T18:00:00Z; pr 40 "fix: base" 2026-11-20T17:00:00Z; } | list)"
run "$prs" --since 40
check "--since <PR#>: base = mergedAt de ese PR" '[ "$code" = 0 ] && grep -q "^#41 " <<< "$out" && ! grep -q "^#40 " <<< "$out"'

# 6. Empate de segundo con la base: --since <PR#> excluye ese PR, no los demás fusionados en el mismo segundo.
prs="$( { pr 43 "fix: mismo segundo" 2026-11-20T17:00:00Z; pr 42 "fix: base" 2026-11-20T17:00:00Z
          pr 44 "fix: anterior" 2026-11-20T16:59:59Z; } | list)"
run "$prs" --since 42
check "--since <PR#>: un fix fusionado en el mismo segundo que la base se ve" '[ "$code" = 0 ] && grep -q "^#43 " <<< "$out" && ! grep -qE "^#4[24] " <<< "$out"'
# Codex PR6 P2: el conjunto ya visto sobrevive al reinicio porque se pasa entero: --since acepta una lista de PR
# (--since 43,42). Cada PR listado está visto; la base es el último mergedAt entre ellos; cualquier otro PR de ese
# segundo o posterior se informa (por mergedAt y número). Un número menor no listado NO se da por visto (Codex local P2:
# #42 sin procesar, fusionado en el mismo segundo que la base #43, se perdía en silencio).
prs="$( { pr 45 "fix: después en el segundo" 2026-11-20T17:00:00Z; pr 43 "fix: mismo segundo" 2026-11-20T17:00:00Z
          pr 42 "fix: base" 2026-11-20T17:00:00Z; } | list)"
run "$prs" --since 43
check "--since <PR#>: un PR de número menor en el segundo de la base sin listar se informa (#42, luego #45)" '[ "$code" = 0 ] && [ "$(grep "^#" <<< "$out" | cut -d" " -f1 | tr "\n" " ")" = "#42 #45 " ]'
run "$prs" --since 43,42
check "--since 43,42: los dos listados están vistos, solo #45" '[ "$code" = 0 ] && grep -q "^#45 " <<< "$out" && ! grep -qE "^#4[23] " <<< "$out"'
run "$prs" --since 42
check "--since <PR#>: empate de segundo en orden de número (#43 antes que #45)" '[ "$code" = 0 ] && [ "$(grep "^#" <<< "$out" | cut -d" " -f1 | tr "\n" " ")" = "#43 #45 " ]'
prs="$( { pr 43 "fix: mismo segundo" 2026-11-20T17:00:00Z; pr 42 "fix: base" 2026-11-20T17:00:00Z; } | list)"
run "$prs" --since 43,42
check "--since 43,42 con los dos en el mismo segundo: nada (no alterna)" '[ "$code" = 1 ]'
run "$prs" --since 42,43
check "--since 42,43: el orden de la lista no importa, nada" '[ "$code" = 1 ]'
# La base es el último mergedAt entre los listados, no el del primero.
prs="$( { pr 47 "fix: tras la base" 2026-11-20T17:00:01Z; pr 46 "fix: entre medias" 2026-11-20T16:30:00Z
          pr 43 "fix: mismo segundo" 2026-11-20T17:00:00Z; pr 40 "fix: base vieja" 2026-11-20T16:00:00Z; } | list)"
run "$prs" --since 40,43
check "--since 40,43: base = último mergedAt de la lista (17:00:00Z), solo #47" '[ "$code" = 0 ] && grep -q "after 2026-11-20T17:00:00Z" <<< "$out" && grep -q "^#47 " <<< "$out" && ! grep -qE "^#4[036] " <<< "$out"'
run "$prs" --since 43,
check "--since con una lista mal formada: sale 2" '[ "$code" = 2 ]'
# Base por defecto con dos PR fusionados en el último segundo: los dos ya estaban al empezar, nada.
prs="$( { pr 51 "fix: a" 2026-11-20T19:00:00Z; pr 50 "fix: b" 2026-11-20T19:00:00Z; pr 49 "fix: c" 2026-11-20T18:00:00Z; } | list)"
run "$prs"
check "base por defecto: los PR del mismo segundo que la base ya estaban, nada" '[ "$code" = 1 ] && grep -q "after 2026-11-20T19:00:00Z" <<< "$out"'

# 7. A failed or unreadable listing is not «none» (pre-push Codex P2): --once exits 3; the background watch logs it and
#    retries.
prs="$( { pr 61 "fix: tras el fallo" 2026-11-20T21:00:00Z; pr 60 "fix: base" 2026-11-20T20:00:00Z; } | list)"
STUB_LIST_FAILS=1 run "$prs" --since 60
check "--once con el listado fallido: sale 3, no «none»" '[ "$code" = 3 ] && ! grep -qx "none" <<< "$out" && grep -q "listing" <<< "$out"'
STUB_LIST_GARBAGE=1 run "$prs" --since 60
check "--once con una respuesta ilegible: sale 3, no «none»" '[ "$code" = 3 ] && ! grep -qx "none" <<< "$out"'
printf '%s' "$prs" > "$work/prs.json"; : > "$work/gh.log"; rm -f "$work/gh.log.fails"; code=0
out="$(cd "$work/repo" && STUB_LIST_FAILS=1 STUB_PRS="$work/prs.json" STUB_LOG="$work/gh.log" PATH="$work/bin:$PATH" \
  timeout 20 bash "$script" --since 60 --interval 1 2>&1)" || code=$?
check "en segundo plano, un listado fallido se registra y se reintenta hasta FOUND" '[ "$code" = 0 ] && grep -q "listing failed" <<< "$out" && grep -q "^#61 " <<< "$out"'

# 8. Codex PR6 P2: sin GNU date (macOS: BSD date no tiene -d) --since ISO y el mergedAt de GitHub se siguen leyendo.
mkdir -p "$work/bsd"
real_date="$(command -v date)"
cat > "$work/bsd/date" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in -d|--date*) echo "date: illegal option -- d" >&2; exit 1 ;; esac; done
exec "$real_date" "\$@"
STUB
chmod +x "$work/bsd/date"
run_bsd() { # como run, con el date de BSD delante en el PATH
  printf '%s' "$1" > "$work/prs.json"; shift
  : > "$work/gh.log"; rm -f "$work/gh.log.fails"; code=0
  out="$(cd "$work/repo" && STUB_PRS="$work/prs.json" STUB_LOG="$work/gh.log" PATH="$work/bsd:$work/bin:$PATH" \
    timeout 20 bash "$script" --once "$@" 2>&1)" || code=$?
  log="$(cat "$work/gh.log")"
}
prs="$( { pr 8 "fix: después" 2026-11-20T16:00:01Z; pr 7 "fix: igual" 2026-11-20T16:00:00Z; } | list)"
run_bsd "$prs" --since 2026-11-20T10:00:00-06:00
check "sin date -d: --since con desplazamiento se convierte a UTC (16:00:01Z sí, 16:00:00Z no)" '[ "$code" = 0 ] && grep -q "after 2026-11-20T16:00:00Z" <<< "$out" && grep -q "^#8 " <<< "$out" && ! grep -q "^#7 " <<< "$out"'
run_bsd "$prs" --since 2026-11-20T21:30:00.250+05:30
check "sin date -d: fracción y desplazamiento positivo (+05:30)" '[ "$code" = 0 ] && grep -q "after 2026-11-20T16:00:00Z" <<< "$out"'
run_bsd "$prs" --since 7
check "sin date -d: --since <PR#> lee el mergedAt de GitHub" '[ "$code" = 0 ] && grep -q "^#8 " <<< "$out"'
run_bsd "$prs" --since "ayer por la tarde"
check "sin date -d: --since inválido sigue saliendo 2" '[ "$code" = 2 ]'

echo "${cases} casos, ${failures} fallo(s)"
[ "$failures" -eq 0 ]
