#!/usr/bin/env bash
# Prueba de scripts/register-project-hooks.sh sobre árboles temporales: --check informa sin escribir; el modo normal añade
# los hooks qa (after_finish) y jira (after_tasks) al repositorio y a cada worktree de .claude/worktrees/*/, conserva el
# resto del archivo, es idempotente, cubre gancho con lista vacía, gancho ausente y archivo sin `hooks:`, avisa de un
# hook desactivado sin tocarlo, y no confunde otro hook con el mismo nombre de comando en otra sección.
# Uso: bash scripts/tests/register-project-hooks.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# shellcheck disable=SC2016,SC2034
set -euo pipefail
export REGISTER_HOOKS_ALL=1

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/register-project-hooks.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0; cases=0
check() { cases=$((cases + 1)); if eval "$2"; then return 0; fi; failures=$((failures + 1)); printf 'FALLA: %s\n  salida: %s\n' "$1" "${out:-}" >&2; }
run() { code=0; out="$("$script" "$@" 2>&1)" || code=$?; }
valid_yaml() { # valida si hay un intérprete (yq o PyYAML); si no, no hay nada que comprobar
  if command -v yq > /dev/null 2>&1; then yq '.' "$1" > /dev/null 2>&1
  elif python3 -c 'import yaml' > /dev/null 2>&1; then python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$1"
  else return 0; fi
}

base_yaml() { cat <<'YML'
installed:
- git
- spex
settings:
  auto_execute_hooks: true
hooks:
  after_specify:
  - extension: spex
    command: speckit.spex.flow-state
    enabled: true
    optional: false
    priority: 10
    prompt: Execute speckit.spex.flow-state?
    description: Mark specification complete in flow state
    condition: null
  after_tasks:
  - extension: spex
    command: speckit.spex.flow-state
    enabled: true
    optional: false
    priority: 10
    prompt: Execute speckit.spex.flow-state?
    description: Clear running state after task generation
    condition: null
  after_finish:
  - extension: spex
    command: speckit.spex.flow-state
    enabled: true
    optional: false
    priority: 10
    prompt: Execute speckit.spex.flow-state?
    description: Remove flow state file after feature completion
    condition: null
  before_plan: []
YML
}
mkrepo() { rm -rf "$work/r"; mkdir -p "$work/r/.specify" "$work/r/.claude/worktrees/w1/.specify" "$work/r/.claude/worktrees/w2/.specify"
  base_yaml > "$work/r/.specify/extensions.yml"; base_yaml > "$work/r/.claude/worktrees/w1/.specify/extensions.yml"; base_yaml > "$work/r/.claude/worktrees/w2/.specify/extensions.yml"; }
sum() { find "$work/r" -type f -exec md5sum {} + | sort; }

mkrepo; before="$(sum)"
run --check --root "$work/r"
check "--check: sale 1, informa FALTA en el repo y en cada worktree y no escribe" '[ "$code" = 1 ] && [ "$(grep -c FALTA <<< "$out")" = 6 ] && [ "$(sum)" = "$before" ]'
for l in . .claude/worktrees/w1 .claude/worktrees/w2; do
  check "--check: $l informa after_finish qa FALTA" 'grep -qxF "$l: after_finish qa FALTA" <<< "$out"'
done

run --root "$work/r"
check "normal: añade los dos hooks en los tres destinos" '[ "$code" = 0 ] && [ "$(grep -c AÑADIDO <<< "$out")" = 6 ] && [ "$(grep -c "after_finish qa AÑADIDO" <<< "$out")" = 3 ]'
for f in "$work/r/.specify/extensions.yml" "$work/r/.claude/worktrees/w1/.specify/extensions.yml" "$work/r/.claude/worktrees/w2/.specify/extensions.yml"; do
  check "$f: jira en after_tasks y qa en after_finish, una vez cada uno, YAML válido" '[ "$(grep -c "command: speckit.jira.plan" "$f")" = 1 ] && [ "$(grep -c "command: speckit.qa.roadmap-register" "$f")" = 1 ] && awk "/^  after_tasks:/{s=1;next} /^  [a-z_]+:/{s=0} s&&/speckit.jira.plan/{f=1} END{exit !f}" "$f" && awk "/^  after_finish:/{s=1;next} /^  [a-z_]+:/{s=0} s&&/speckit.qa.roadmap-register/{f=1} END{exit !f}" "$f" && valid_yaml "$f"'
  check "$f: qa va antes de la entrada spex flow-state de after_finish" 'awk "/^  after_finish:/{s=1;next} /^  [a-z_]+:/{s=0} s&&/speckit.qa.roadmap-register/&&!q{q=NR} s&&/speckit.spex.flow-state/&&!p{p=NR} END{exit !(q&&p&&q<p)}" "$f"'
done
check "se conserva el resto del archivo (el hook de spex sigue en after_tasks y after_finish)" '[ "$(grep -c "command: speckit.spex.flow-state" "$work/r/.specify/extensions.yml")" = 3 ] && grep -q "^  before_plan: \[\]" "$work/r/.specify/extensions.yml"'

after="$(sum)"; run --root "$work/r"
check "segunda ejecución: todo OK y los archivos no cambian (idempotente)" '[ "$code" = 0 ] && [ "$(grep -c " OK" <<< "$out")" = 6 ] && [ "$(grep -c "after_finish qa OK" <<< "$out")" = 3 ] && [ "$(sum)" = "$after" ]'
run --check --root "$work/r"
check "--check tras registrar: sale 0" '[ "$code" = 0 ] && ! grep -q FALTA <<< "$out"'

# gancho con lista vacía, gancho ausente y sin sección hooks
mkrepo; sed -i 's/^  after_tasks:$/  after_tasks: []/; /^  after_tasks: \[\]$/,/^  after_finish:$/{/^  after_tasks: \[\]$/!{/^  after_finish:$/!d}}' "$work/r/.specify/extensions.yml"
run --root "$work/r"; f="$work/r/.specify/extensions.yml"
check "after_tasks: [] se sustituye por la lista con el hook" '! grep -q "after_tasks: \[\]" "$f" && grep -q "command: speckit.jira.plan" "$f" && valid_yaml "$f"'
mkrepo; sed -i '/^  after_finish:$/,/^  before_plan/{/^  before_plan/!d}' "$work/r/.specify/extensions.yml"
run --root "$work/r"; f="$work/r/.specify/extensions.yml"
check "after_finish ausente: se crea bajo hooks con el hook qa" 'grep -q "^  after_finish:" "$f" && grep -q "command: speckit.qa.roadmap-register" "$f" && valid_yaml "$f"'
printf 'installed: []\n' > "$work/r/.specify/extensions.yml"
run --root "$work/r"
check "archivo sin sección hooks: se crea con los dos hooks" '[ "$code" = 0 ] && grep -q "^hooks:" "$f" && grep -q "command: speckit.jira.plan" "$f" && grep -q "command: speckit.qa.roadmap-register" "$f" && valid_yaml "$f"'

# el mismo comando en otra sección no cuenta
mkrepo; f="$work/r/.specify/extensions.yml"
sed -i 's/^  before_plan: \[\]$/  before_plan:\n  - extension: jira\n    command: speckit.jira.plan\n    enabled: true/' "$f"
run --check --root "$work/r"
check "speckit.jira.plan bajo before_plan no cuenta como after_tasks" '[ "$code" = 1 ] && grep -q "^.: after_tasks jira FALTA" <<< "$out"'

# hook desactivado
mkrepo; run --root "$work/r"; sed -i '/command: speckit.jira.plan/{n;s/enabled: true/enabled: false/}' "$work/r/.specify/extensions.yml"; before="$(sum)"
run --root "$work/r"
check "hook desactivado: se avisa, no se reactiva y sale 1" '[ "$code" = 1 ] && grep -q "after_tasks jira DESACTIVADO" <<< "$out" && [ "$(sum)" = "$before" ]'

# hook qa desactivado
mkrepo; run --root "$work/r"; sed -i '/command: speckit.qa.roadmap-register/{n;s/enabled: true/enabled: false/}' "$work/r/.specify/extensions.yml"; before="$(sum)"
run --root "$work/r"
check "hook qa desactivado: se avisa, no se reactiva y sale 1" '[ "$code" = 1 ] && grep -q "^.: after_finish qa DESACTIVADO" <<< "$out" && [ "$(sum)" = "$before" ]'

# --check entre worktrees: el repo está registrado pero a un worktree le falta el hook qa
mkrepo; run --root "$work/r"; sed -i '/^  - extension: qa$/,/^    condition: null$/d' "$work/r/.claude/worktrees/w1/.specify/extensions.yml"; before="$(sum)"
run --check --root "$work/r"
check "--check: un worktree sin el hook qa hace salir 1 y solo él informa FALTA" '[ "$code" = 1 ] && [ "$(grep -c FALTA <<< "$out")" = 1 ] && grep -qxF ".claude/worktrees/w1: after_finish qa FALTA" <<< "$out" && [ "$(sum)" = "$before" ]'

# destino sin extensions.yml
mkrepo; rm "$work/r/.claude/worktrees/w2/.specify/extensions.yml"
run --root "$work/r"
check "worktree sin extensions.yml: se omite y sale 0" '[ "$code" = 0 ] && grep -q "w2: omitido" <<< "$out"'
run --check --root "$work/r"
check "--check con un worktree sin extensions.yml: sale 1" '[ "$code" = 1 ] && grep -q "w2: FALTA .specify/extensions.yml" <<< "$out"'

# argumentos
rc="$("$script" --rara > /dev/null 2>&1; echo $?)"; check "opción desconocida: sale 2" '[ "$rc" = 2 ]'
rc="$("$script" --root "$work/no-existe" > /dev/null 2>&1; echo $?)"; check "--root inexistente: sale 2" '[ "$rc" = 2 ]'
check "--help imprime solo la cabecera" '[ "$("$script" --help 2>&1 | grep -c "^set -uo")" = 0 ]'


if [ "$failures" -gt 0 ]; then printf '%d de %d comprobaciones fallaron\n' "$failures" "$cases" >&2; exit 1; fi
printf 'register-project-hooks: %d comprobaciones correctas\n' "$cases"
