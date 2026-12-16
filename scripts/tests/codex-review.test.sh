#!/usr/bin/env bash
# shellcheck disable=SC2016 # literal $ in single-quoted stubs and patterns
# Prueba de scripts/codex-review.sh con un `codex` falso en el PATH: sin codex o sin sesión sale 3; un fallo o un
# tiempo agotado sale 4 (nunca se toma por limpio); el límite de uso de ChatGPT sale 4 con su mensaje; una revisión
# correcta sale 0 e imprime el veredicto; --uncommitted y --base llegan a codex tal cual; un argumento
# desconocido sale 3.
# Uso: bash scripts/tests/codex-review.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/codex-review.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
failures=0; cases=0
check() { cases=$((cases + 1)); if eval "$2"; then return 0; fi; failures=$((failures + 1)); printf 'FALLA: %s\n  salida: %s\n' "$1" "${out:-}" >&2; }
run() { code=0; out="$(PATH="$work/bin:$PATH" bash "$script" "$@" 2>&1)" || code=$?; }

fake_codex() { # $1 = login exit code, $2 = review exit code, $3 = review output
  cat > "$work/bin/codex" <<SH
#!/usr/bin/env bash
if [ "\$1" = login ]; then exit $1; fi
printf '%s\n' "\$*" > "$work/args"
printf '%s\n' "$3"
exit $2
SH
  chmod +x "$work/bin/codex"
}

# Sin codex en el PATH (un PATH mínimo sin el binario real).
code=0
# shellcheck disable=SC2034 # code is read by the eval in check
out="$(PATH="$work/empty" /bin/bash "$script" 2>&1)" || code=$?
check "sin codex: sale 3" '[ "$code" = 3 ] && grep -q "not installed" <<< "$out"'

fake_codex 1 0 ok
run
check "sin sesión: sale 3" '[ "$code" = 3 ] && grep -q "not logged in" <<< "$out"'

fake_codex 0 0 "Veredicto: sin hallazgos"
run
check "revisión correcta: sale 0 e imprime el veredicto" '[ "$code" = 0 ] && grep -q "Veredicto" <<< "$out"'
check "por defecto revisa contra develop" 'grep -q "^review --base develop$" "$work/args"'

run --base main
check "--base llega a codex" 'grep -q "^review --base main$" "$work/args"'

run --uncommitted
check "--uncommitted llega a codex" 'grep -q "^review --uncommitted$" "$work/args"'

fake_codex 0 1 "boom"
run
check "fallo de codex: sale 4, nunca limpio" '[ "$code" = 4 ] && grep -q "failed or timed out" <<< "$out"'

fake_codex 0 1 "You hit your usage limit. Please try again at 3:00 PM."
run
check "límite de uso: sale 4 con la hora de reinicio" '[ "$code" = 4 ] && grep -q "usage limit" <<< "$out" && grep -q "again at 3:00 PM" <<< "$out"'

run --nope
check "argumento desconocido: sale 3" '[ "$code" = 3 ] && grep -q usage <<< "$out"'

if [ "$failures" -gt 0 ]; then printf '%d de %d comprobaciones fallaron\n' "$failures" "$cases" >&2; exit 1; fi
printf 'codex-review.test.sh: %d comprobaciones correctas\n' "$cases"
