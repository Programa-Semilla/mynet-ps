#!/usr/bin/env bash
# Asegura que los hooks propios de este proyecto estén registrados en `.specify/extensions.yml`.
#
#   scripts/register-project-hooks.sh [--check] [--root <directorio>]
#
# Hooks (extensiones escritas a mano en .specify/extensions/, seguidas en git; no son paquetes de spec-kit):
#   after_finish  qa    speckit.qa.roadmap-register   fila de QA y primera pasada al cerrar la funcionalidad (XIX)
#   after_tasks   jira  speckit.jira.plan             épica, historias y subtareas de Jira del spec (scripts/jira-plan.sh)
# `.specify/extensions.yml` está en git, pero spec-kit/spex lo regeneran en cada refresco
# (`/spex:init --refresh`, `specify` upgrade…), borrando estos hooks: ejecute este script después de cualquiera de
# ellos, y `--check` al empezar una funcionalidad y en cada worktree nuevo.
# Actúa sobre el repositorio donde se ejecuta (--root lo cambia) y sobre cada worktree de <repo>/.claude/worktrees/*/
# que tenga `.specify/extensions.yml`. Sin opciones añade lo que falte; idempotente (no reescribe lo que ya está,
# conserva el resto del archivo tal cual). Un hook presente pero con `enabled: false` se avisa y no se toca.
#   --check   solo informa: sale 0 si todo está registrado y activo en todos, 1 si falta o está desactivado algo
#             (o si un destino no tiene .specify/extensions.yml: ejecute `/spex:init`, ver CLAUDE.md «Git workflow»).
# Salida: una línea por destino y hook («OK», «AÑADIDO», «FALTA», «DESACTIVADO»). Sin .specify/extensions.yml el modo
# normal omite el destino (avisa) y sale 0: no hay nada que registrar hasta que spec-kit lo cree.
set -uo pipefail

check=0; root=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) check=1; shift ;;
    --root) [ $# -ge 2 ] || { echo "register-project-hooks: --root necesita un directorio" >&2; exit 2; }; root="$2"; shift 2 ;;
    -h | --help) sed -n '/^set -uo/q;2,$p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "uso: scripts/register-project-hooks.sh [--check] [--root <directorio>]" >&2; exit 2 ;;
  esac
done
if [ -z "$root" ]; then root="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2> /dev/null)" || { echo "register-project-hooks: no es un repositorio git (use --root)" >&2; exit 2; }; fi
[ -d "$root" ] || { echo "register-project-hooks: no existe $root" >&2; exit 2; }
root="$(cd "$root" && pwd)"

block_qa() {
  cat <<'YML'
  - extension: qa
    command: speckit.qa.roadmap-register
    enabled: true
    optional: false
    priority: 20
    prompt: Execute speckit.qa.roadmap-register?
    description: Register the just-shipped feature in qa/execution-roadmap.md and dispatch its first Black-Box pass (constitution XIX) - hand-authored, not an installed spec-kit package, re-check after any spec-kit or spex refresh (see CLAUDE.md)
    condition: null
YML
}
block_jira() {
  cat <<'YML'
  - extension: jira
    command: speckit.jira.plan
    enabled: true
    optional: false
    priority: 20
    prompt: Execute speckit.jira.plan?
    description: Create the Jira (RS) epic, stories and phase subtasks of the feature from spec.md and tasks.md and write their keys back (scripts/jira-plan.sh) - hand-authored, not an installed spec-kit package, re-check after any spec-kit or spex refresh (see CLAUDE.md)
    condition: null
YML
}

hook_state() { # <archivo> <gancho> <comando> → ok | disabled | missing
  awk -v hook="$2" -v cmd="$3" '
    BEGIN { state = "missing" }
    $0 ~ "^  " hook ":[[:space:]]*(\\[\\])?[[:space:]]*$" { insec = 1; next }
    insec && (/^  [A-Za-z_]+:/ || /^[A-Za-z]/) { insec = 0 }
    insec && /^  - extension:/ { cur = 0 }
    insec && $0 ~ "^    command:[[:space:]]*" cmd "[[:space:]]*$" { cur = 1; if (state == "missing") state = "disabled" }
    insec && cur && /^    enabled:[[:space:]]*true/ { state = "ok" }
    END { print state }' "$1"
}

insert_block() { # <archivo> <gancho> <bloque>: lo pone justo bajo el encabezado del gancho (lo crea si falta)
  local file="$1" hook="$2" block="$3" out; out="$(mktemp)"
  if grep -qE "^  ${hook}:[[:space:]]*(\[\])?[[:space:]]*$" "$file"; then
    BLOCK="$block" awk -v hook="$hook" '
      !done && $0 ~ "^  " hook ":[[:space:]]*(\\[\\])?[[:space:]]*$" { print "  " hook ":"; print ENVIRON["BLOCK"]; done = 1; next }
      { print }' "$file" > "$out"
  elif grep -qE '^hooks:[[:space:]]*$' "$file"; then
    BLOCK="$block" awk -v hook="$hook" '
      { print } !done && /^hooks:[[:space:]]*$/ { print "  " hook ":"; print ENVIRON["BLOCK"]; done = 1 }' "$file" > "$out"
  else
    { cat "$file"; [ -z "$(tail -c1 "$file")" ] || echo; printf 'hooks:\n  %s:\n%s\n' "$hook" "$block"; } > "$out"
  fi
  cat "$out" > "$file"; rm -f "$out"
}

targets=("$root")
for d in "$root"/.claude/worktrees/*/; do [ -d "$d" ] && targets+=("${d%/}"); done

status=0
for t in "${targets[@]}"; do
  file="$t/.specify/extensions.yml"
  label="${t#"$root"}"; label="${label#/}"; label="${label:-.}"
  if [ ! -f "$file" ]; then
    if [ "$check" = 1 ]; then echo "$label: FALTA .specify/extensions.yml"; status=1
    else echo "$label: omitido (no tiene .specify/extensions.yml)"; fi
    continue
  fi
  for spec in "after_finish qa speckit.qa.roadmap-register" "after_tasks jira speckit.jira.plan"; do
    read -r hook ext cmd <<< "$spec"
    # A hook is registered only where its extension is installed (the qa extension arrives with the QA layer);
    # REGISTER_HOOKS_ALL=1 (the tests) registers every hook regardless.
    if [ -z "${REGISTER_HOOKS_ALL:-}" ] && [ ! -f "$t/.specify/extensions/$ext/extension.yml" ]; then
      echo "$label: $hook $ext omitido (extensión no instalada)"; continue
    fi
    state="$(hook_state "$file" "$hook" "$cmd")"
    case "$state" in
      ok) echo "$label: $hook $ext OK" ;;
      disabled) echo "$label: $hook $ext DESACTIVADO (enabled: false; no se toca)"; status=1 ;;
      missing)
        if [ "$check" = 1 ]; then echo "$label: $hook $ext FALTA"; status=1
        else
          case "$ext" in qa) blk="$(block_qa)" ;; *) blk="$(block_jira)" ;; esac
          insert_block "$file" "$hook" "$blk"; echo "$label: $hook $ext AÑADIDO"; fi ;;
    esac
  done
done
exit "$status"
