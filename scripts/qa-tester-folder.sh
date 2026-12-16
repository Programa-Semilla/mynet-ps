#!/usr/bin/env bash
# Carpeta aislada para el tester de QA de caja negra (constitución XIX): una carpeta FUERA del repositorio, sin git, con
# solo lo que el tester puede leer (qa/, el spec.md de cada funcionalidad probada y el skill qa-blackbox), para que la
# sesión nueva que la abre no cargue el CLAUDE.md raíz, la memoria del repositorio ni el estado de git (asuntos de
# commits que nombran los arreglos). La usan speckit-qa-roadmap-register (Paso 7) y qa-watch-bugfix (Paso 3).
#
#   scripts/qa-tester-folder.sh prepare <worktree> <carpeta> <spec-slug>...
#       Crea <carpeta> (no debe existir ni estar dentro de un repositorio git o bajo un CLAUDE.md) con:
#         qa/                              copia de <worktree>/qa/
#         specs/<slug>/spec.md             por cada <spec-slug>
#         .claude/skills/qa-blackbox/      copia del skill
#         .claude/settings.json            solo los plugins chrome-devtools* del repositorio y sus marketplaces
#         tools/qa-roadmap.sh              para editar la fila del roadmap (qa/execution-roadmap.md)
#         start-target.sh                  arranca la pila local de <worktree> (pnpm qa:up) sin mostrar su código
#         CLAUDE.md                        indica leer DISPATCH.md (lo escribe el orquestador)
#   scripts/qa-tester-folder.sh collect <carpeta> <worktree>
#       Copia <carpeta>/qa/ sobre <worktree>/qa/ e imprime los archivos de qa/ que cambiaron (git status del worktree).
#       No borra nada en el worktree ni hace commit: eso lo revisa y lo hace el orquestador.
# Salida: 0 bien; 1 error (carpeta existente, dentro de un repositorio, falta un spec); 2 argumentos.
# The CLAUDE.md text quotes markdown backticks literally.
# shellcheck disable=SC2016
set -euo pipefail

usage() { sed -n '7,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { printf 'qa-tester-folder: %s\n' "$*" >&2; exit 1; }

# inside_repo <dir>: true if <dir> or an ancestor holds .git or CLAUDE.md (Claude Code loads every CLAUDE.md up the tree)
inside_repo() {
  local d="$1"
  while :; do
    if [ -e "$d/.git" ] || [ -e "$d/CLAUDE.md" ]; then printf '%s' "$d"; return 0; fi
    [ "$d" = "/" ] && return 1
    d="$(dirname "$d")"
  done
}

cmd="${1:-}"; [ -n "$cmd" ] || usage; shift

case "$cmd" in
  prepare)
    [ $# -ge 3 ] || usage
    wt="$(cd "$1" && pwd)"; folder="$2"; shift 2
    [ -d "$wt/qa" ] || die "$wt no tiene qa/"
    [ ! -e "$folder" ] || die "$folder ya existe: no se reutiliza (podría tener el trabajo de otro tester)"
    case "$folder" in /*) ;; *) die "la carpeta debe ser una ruta absoluta: $folder" ;; esac
    case "/$folder/" in */../* | */./*) die "la carpeta no puede llevar componentes «.» ni «..»: $folder" ;; esac
    existing="$(dirname "$folder")"
    while [ ! -d "$existing" ]; do existing="$(dirname "$existing")"; done
    if hit="$(inside_repo "$(cd "$existing" && pwd -P)")"; then
      die "$folder queda bajo $hit (repositorio o CLAUDE.md): elija una carpeta fuera"
    fi
    for slug in "$@"; do [ -f "$wt/specs/$slug/spec.md" ] || die "falta specs/$slug/spec.md en $wt"; done
    mkdir -p "$(dirname "$folder")"
    folder="$(cd "$(dirname "$folder")" && pwd -P)/$(basename "$folder")"
    # Second check on the physical parent actually created, before anything is copied into it.
    if hit="$(inside_repo "$(dirname "$folder")")"; then die "$folder queda bajo $hit (repositorio o CLAUDE.md): elija una carpeta fuera"; fi
    mkdir -p "$folder/specs" "$folder/.claude/skills" "$folder/tools"
    cp -a "$wt/qa" "$folder/qa"
    for slug in "$@"; do mkdir -p "$folder/specs/$slug" && cp "$wt/specs/$slug/spec.md" "$folder/specs/$slug/spec.md"; done
    cp -a "$wt/.claude/skills/qa-blackbox" "$folder/.claude/skills/qa-blackbox"
    cp "$wt/scripts/qa-roadmap.sh" "$folder/tools/qa-roadmap.sh"
    # The tester tests through a browser: its session starts outside the repository, so it gets only the browser plugins
    # of the repository's .claude/settings.json (enabledPlugins named chrome-devtools*, and their marketplaces); never
    # its hooks, permissions or implementation plugins.
    if [ -f "$wt/.claude/settings.json" ] && command -v jq >/dev/null 2>&1; then
      jq '(.enabledPlugins // {} | with_entries(select(.key | startswith("chrome-devtools")))) as $p
        | ($p | keys | map(split("@")[1])) as $m
        | {enabledPlugins: $p, extraKnownMarketplaces: (.extraKnownMarketplaces // {} | with_entries(select(.key as $k | $m | index($k))))}' \
        "$wt/.claude/settings.json" > "$folder/.claude/settings.json"
    fi
    {
      printf '#!/usr/bin/env bash\n'
      printf '# Arranca la pila local de QA (qa/config/target.yml: start_command). Detenerla con SIGINT (Ctrl-C), nunca SIGKILL.\n'
      printf '# QA_LIMITES_REALES=1 bash start-target.sh arranca con los límites por red de producción.\n'
      printf 'cd %q && exec pnpm qa:up\n' "$wt"
    } > "$folder/start-target.sh"
    chmod +x "$folder/start-target.sh"
    {
      printf '# Black-Box QA workspace\n\n'
      printf 'This folder is an isolated Black-Box QA workspace, not a code repository. Read `DISPATCH.md` and follow it.\n'
      printf 'Start the target with `bash start-target.sh` (in the background); edit roadmap rows with `bash tools/qa-roadmap.sh`.\n'
    } > "$folder/CLAUDE.md"
    printf '%s\n' "$folder"
    ;;
  collect)
    [ $# -eq 2 ] || usage
    folder="$1"; wt="$2"
    [ -d "$folder/qa" ] || die "$folder no tiene qa/"
    [ -d "$wt/qa" ] || die "$wt no tiene qa/"
    cp -a "$folder/qa/." "$wt/qa/"
    git -C "$wt" status --porcelain --untracked-files=all -- qa/
    ;;
  *) usage ;;
esac
