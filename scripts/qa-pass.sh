#!/usr/bin/env bash
# Decisiones de la primera pasada Black-Box de /speckit-qa-roadmap-register (pasos 7 y 8), en un script probado
# (scripts/tests/qa-pass.test.sh) en vez de expresiones sueltas en la skill.
#
#   scripts/qa-pass.sh qa-ok-ready <slug> [--pending <defectos>] [--file <roadmap>]
#   scripts/qa-pass.sh branch-state <rama> <base> <slug>
#   scripts/qa-pass.sh discard-branch <rama> <base>
#   scripts/qa-pass.sh registered <slug>
#   scripts/qa-pass.sh prepare-pass <slug> <base> <rama> <worktree> <log>
#   scripts/qa-pass.sh mirror-pending <slug> <defectos> [--file <roadmap>]
#   scripts/qa-pass.sh restore-done <slug> [--pending <defectos>] [--file <roadmap>]
#
#   qa-ok-ready   sale 0 solo si la fila <slug> del roadmap (por defecto qa/execution-roadmap.md; leída con
#                 scripts/qa-roadmap.sh status) está Done y --pending está vacío; si no, imprime por qué no se avanza
#                 la etapa Jira qa-ok y sale 1 (Blocked, In progress, Not started… o reflejo pendiente).
#   branch-state  estado de una rama de pasada (local o solo en origin): «report» (tiene
#                 qa/reports/<slug>-first-pass-*.md), «unused» (local, sin commits sobre <base>, sin upstream y no
#                 publicada en origin: lo que deja un pnpm install fallido) o «work» (lo demás). No existe → 1.
#   discard-branch  borra la rama local solo si es «unused» por las mismas reglas; si no, dice por qué y sale 1.
#   registered    paso 3: ¿ya está registrada? Imprime la base de la fila y sale 0 si la fila está en
#                 origin/develop o hay un PR abierto desde qa/register-<slug> (que trae); sale 1 si no lo está, y 3
#                 si gh o git fetch fallan (nunca se toma un fallo de gh por «ya registrada»).
#   prepare-pass  paso 7b: crea <worktree> en la rama nueva <rama> desde <base>, con los hooks del repositorio, e
#                 instala allí las dependencias que pnpm qa:up necesita (pnpm install --frozen-lockfile, salida completa
#                 en <log>). Si falla quita el worktree, borra la rama sin usar (discard-branch), muestra el final del
#                 log y sale 1 sin tocar el roadmap.
#   mirror-pending  paso 8 con reflejo en Jira pendiente: una fila Done pasa a «In progress — pass finished, mirroring
#                 pending (<defectos>)» y su veredicto queda en las notas («Verdict before mirroring: «<estado>».»);
#                 una fila ya en esa forma solo cambia la lista; cualquier otra (Blocked…) conserva su estado y anota
#                 «Jira mirroring pending (<defectos>).».
#   restore-done  paso 8 sin nada pendiente: una fila en la forma de mirror-pending vuelve al último veredicto
#                 registrado si empieza por Done. Sale 0 si la fila queda Done (restaurada o ya lo estaba); 1 si no
#                 (Blocked u otro estado, sin veredicto Done registrado, o --pending no vacío), sin tocar la fila.
# Salida: 0 sí / bien; 1 no (motivo en stdout) o error; 2 argumentos; 3 gh/git remoto no disponible (registered).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
usage() { sed -n '5,11p' "${BASH_SOURCE[0]}" | sed 's/^# *//' >&2; exit 2; }

published() { # <branch>: 0 published on origin, 1 not, 2 unknown (origin unreachable)
  local heads
  heads="$(git ls-remote --heads origin "refs/heads/$1" 2> /dev/null)" || return 2
  awk -v ref="refs/heads/$1" '$2 == ref { found = 1 } END { exit !found }' <<< "$heads"
}
why_kept() { # <branch> <base>: prints why the local branch is not «unused»; nothing when it is
  local ahead state=0
  ahead="$(git rev-list --count "$2..refs/heads/$1")"
  [ "$ahead" = 0 ] || { echo "tiene ${ahead} commit(s) sobre ${2}"; return; }
  [ -z "$(git config --get "branch.$1.remote" || true)" ] || { echo "tiene upstream configurado"; return; }
  published "$1" || state=$?
  case "$state" in
    0) echo "está publicada en origin" ;;
    2) echo "no se pudo consultar origin" ;;
  esac
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  qa-ok-ready)
    slug="${1:-}"; case "$slug" in "" | -*) usage ;; esac; shift
    pending=""; file="qa/execution-roadmap.md"
    while [ $# -gt 0 ]; do
      case "$1" in
        --pending) [ $# -ge 2 ] || usage; pending="$2"; shift 2 ;;
        --file) [ $# -ge 2 ] || usage; file="$2"; shift 2 ;;
        *) usage ;;
      esac
    done
    if ! status="$(bash "$here/qa-roadmap.sh" --file "$file" status "$slug" 2>&1)"; then
      echo "la fila de ${slug} no se pudo leer en ${file}: ${status}"; exit 1
    fi
    if ! [[ "$status" =~ ^Done($|[[:space:]]) ]]; then
      echo "la fila de ${slug} está «${status}», no Done"; exit 1
    fi
    if [ -n "$pending" ]; then
      echo "reflejo en Jira pendiente (${pending})"; exit 1
    fi
    ;;
  branch-state)
    [ $# = 3 ] || usage; branch="$1"; base="$2"; slug="$3"
    git rev-parse -q --verify "$base^{commit}" > /dev/null || { echo "no existe la base $base"; exit 1; }
    ref=""; state=0
    if git show-ref -q --verify "refs/heads/$branch"; then ref="refs/heads/$branch"
    else
      published "$branch" || state=$?
      if [ "$state" = 0 ]; then
        if git show-ref -q --verify "refs/remotes/origin/$branch"; then ref="refs/remotes/origin/$branch"
        else git fetch -q origin "refs/heads/$branch" 2> /dev/null && ref="$(git rev-parse FETCH_HEAD)"
        fi
      fi
    fi
    [ -n "$ref" ] || { echo "no existe la rama $branch"; exit 1; }
    if git ls-tree -r --name-only "$ref" -- qa/reports/ \
      | awk -v p="qa/reports/${slug}-first-pass-" 'index($0, p) == 1 && substr($0, length(p) + 1) !~ /\// && /\.md$/ { f = 1 } END { exit !f }'; then
      echo report
    elif [ "$ref" = "refs/heads/$branch" ] && [ -z "$(why_kept "$branch" "$base")" ]; then
      echo unused
    else
      echo work
    fi
    ;;
  discard-branch)
    [ $# = 2 ] || usage; branch="$1"; base="$2"
    git show-ref -q --verify "refs/heads/$branch" || { echo "no existe la rama local $branch"; exit 1; }
    git rev-parse -q --verify "$base^{commit}" > /dev/null || { echo "no existe la base $base"; exit 1; }
    reason="$(why_kept "$branch" "$base")"
    [ -z "$reason" ] || { echo "se conserva $branch: $reason"; exit 1; }
    git branch -q -D "$branch"
    echo "rama $branch borrada (sin commits sobre $base, nunca publicada)"
    ;;
  registered)
    [ $# = 1 ] || usage; slug="$1"; case "$slug" in "" | -*) usage ;; esac
    if git show origin/develop:qa/execution-roadmap.md 2> /dev/null \
      | bash "$here/qa-roadmap.sh" --file - status "$slug" > /dev/null 2>&1; then
      echo origin/develop; exit 0
    fi
    reg="qa/register-${slug}"
    if ! open="$(gh pr list --state open --base develop --head "$reg" --json number --jq 'length' 2>&1)"; then
      echo "gh pr list falló; no se puede saber si ${slug} ya está registrada: ${open}" >&2; exit 3
    fi
    [[ "$open" =~ ^[0-9]+$ ]] || { echo "gh pr list no devolvió un número («${open}»)" >&2; exit 3; }
    if [ "$open" = 0 ]; then echo "${slug} no está registrada" >&2; exit 1; fi
    git fetch -q origin "refs/heads/${reg}:refs/remotes/origin/${reg}" 2> /dev/null \
      || { echo "hay un PR abierto desde ${reg} pero git fetch de esa rama falló" >&2; exit 3; }
    echo "origin/${reg}"
    ;;
  prepare-pass)
    [ $# = 5 ] || usage; slug="$1"; base="$2"; branch="$3"; wt="$4"; log="$5"
    git worktree add -q -b "$branch" "$wt" "$base" || { echo "no se pudo crear el worktree $wt"; exit 1; }
    # Best effort and in order: worktree out, then discard-branch; neither failure skips the next step or the message.
    undo() {
      git worktree remove --force "$wt" \
        || echo "no se pudo quitar el worktree $wt (quítalo a mano: git worktree remove --force $wt)"
      bash "${BASH_SOURCE[0]}" discard-branch "$branch" "$base" || true
    }
    if ! git -C "$wt" config core.hooksPath .githooks; then
      kept="$(undo)"
      echo "no se pudieron configurar los hooks en ${wt}; ${kept//$'\n'/; }"
      exit 1
    fi
    if ! (cd "$wt" && "${PNPM:-pnpm}" install --frozen-lockfile) > "$log" 2>&1; then
      tail -n 20 "$log"
      kept="$(undo)"
      echo "pnpm install falló en ${branch} (log completo: ${log}); ${kept//$'\n'/; }"
      exit 1
    fi
    echo "rama ${branch} preparada en ${wt} (log: ${log})"
    ;;
  mirror-pending | restore-done)
    slug="${1:-}"; case "$slug" in "" | -*) usage ;; esac; shift
    pending=""; file="qa/execution-roadmap.md"
    if [ "$cmd" = mirror-pending ]; then
      pending="${1:-}"; [ -n "$pending" ] || usage; shift
    fi
    while [ $# -gt 0 ]; do
      case "$1" in
        --pending) if [ "$cmd" != restore-done ] || [ $# -lt 2 ]; then usage; fi; pending="$2"; shift 2 ;;
        --file) [ $# -ge 2 ] || usage; file="$2"; shift 2 ;;
        *) usage ;;
      esac
    done
    roadmap() { bash "$here/qa-roadmap.sh" --file "$file" "$@"; }
    status="$(roadmap status "$slug")" || exit 1
    waiting="In progress — pass finished, mirroring pending"
    marker="Verdict before mirroring: «"
    if [ "$cmd" = mirror-pending ]; then
      if [[ "$status" =~ ^Done($|[[:space:]]) ]]; then
        roadmap set-status "$slug" "${waiting} (${pending})" --note "${marker}${status}»."
      elif [[ "$status" == "$waiting"* ]]; then
        roadmap set-status "$slug" "${waiting} (${pending})"
      else
        roadmap append-note "$slug" "Jira mirroring pending (${pending})."
      fi
      roadmap status "$slug"
      exit 0
    fi
    [ -z "$pending" ] || { echo "reflejo en Jira pendiente (${pending}); la fila sigue «${status}»"; exit 1; }
    [[ "$status" =~ ^Done($|[[:space:]]) ]] && exit 0
    [[ "$status" == "$waiting"* ]] || { echo "la fila de ${slug} está «${status}»; no se promueve a Done"; exit 1; }
    notes="$(roadmap notes "$slug")" || exit 1
    [[ "$notes" == *"$marker"* ]] || { echo "la fila de ${slug} no tiene un veredicto registrado; sigue «${status}»"; exit 1; }
    verdict="${notes##*"$marker"}"; verdict="${verdict%%»*}"
    [[ "$verdict" =~ ^Done($|[[:space:]]) ]] \
      || { echo "el veredicto registrado de ${slug} es «${verdict}», no Done; sigue «${status}»"; exit 1; }
    roadmap set-status "$slug" "$verdict" --note "Jira mirroring completed; verdict restored."
    echo "$verdict"
    ;;
  -h | --help) sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) usage ;;
esac
