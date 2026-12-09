#!/usr/bin/env bash
# Compuerta de QA de caja negra para una publicación (constitución XIX): un PR a `main` no se fusiona mientras
#   1. alguna fila de qa/execution-roadmap.md esté «Not started» o «In progress», o
#   2. algún defecto de qa/defects/ tenga `severity` Critical o High con `status` Open o InProgress, o
#   3. algún defecto confirmado y abierto (status Open o InProgress, severity distinta de Info) no esté reflejado
#      como bug en Jira (`jira_issue` vacío; scripts/qa-jira-bug.sh lo rellena): la fila no puede estar «Done» sin
#      ese reflejo. Un `github_issue` heredado (defectos anteriores al cambio a Jira) también cuenta como reflejo.
# Falla cerrado: un defecto sin frontmatter legible, sin `severity` o sin `status` también la hace fallar.
#
# Uso: bash scripts/qa-release-gate.sh [--root <directorio con qa/>]
#   --root  raíz donde buscar qa/ (por defecto, la raíz del repositorio que contiene este script; las pruebas
#           de scripts/tests/ la apuntan a fixtures temporales)
# Salida: 0 si pasa; 1 si hay infractores (los lista); 2 si los argumentos o qa/execution-roadmap.md faltan.
# CI la ejecuta solo en los PR cuya base es `main` (.github/workflows/qa-release-gate.yml).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      [ $# -ge 2 ] || { echo "qa-release-gate: falta el valor de --root" >&2; exit 2; }
      root="$2"; shift 2 ;;
    -h | --help) sed -n '2,13p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "qa-release-gate: argumento desconocido: $1" >&2; exit 2 ;;
  esac
done

roadmap="$root/qa/execution-roadmap.md"
defects_dir="$root/qa/defects"
[ -f "$roadmap" ] || { echo "qa-release-gate: no existe $roadmap" >&2; exit 2; }

offenders=()

# --- 1. Roadmap rows -------------------------------------------------------------------------------------------
# Only the campaign table counts: the one whose header is «| # | Feature | Status | …». Any other table (a legend,
# notes) is ignored. Escaped pipes (\|) inside a cell do not split it. Status is the third cell, with bold
# markers stripped; it matches by prefix, case-insensitively («**In progress** since …» is still In progress).
rows_seen=0
while IFS=$'\037' read -r kind num feature status; do
  case "$kind" in
    ROW) rows_seen=$((rows_seen + 1)) ;;
    BAD) offenders+=("roadmap: fila #${num} (${feature}) con estado «${status}»"); rows_seen=$((rows_seen + 1)) ;;
    NOHEADER) offenders+=("roadmap: no se encontró la tabla «| # | Feature | Status | …» en qa/execution-roadmap.md") ;;
  esac
done < <(
  awk '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    { sub(/\r$/, "") }
    !intable && !found && /^\|[ \t]*#[ \t]*\|[ \t]*Feature[ \t]*\|[ \t]*Status[ \t]*\|/ { intable = 1; found = 1; next }
    intable && !/^\|/ { intable = 0; next }
    intable && /^\|[ \t:|-]+$/ { next }
    intable {
      line = $0
      gsub(/\\\|/, "\001", line)
      n = split(line, c, "|")
      num = trim(c[2]); feature = trim(c[3]); status = trim(c[4])
      gsub(/\*/, "", status); status = trim(status)
      gsub(/\001/, "|", feature); gsub(/\001/, "|", status)
      if (num == "(none yet)" || (num == "" && feature == "" && status == "")) next
      s = tolower(status)
      if (index(s, "not started") == 1 || index(s, "in progress") == 1) kind = "BAD"; else kind = "ROW"
      printf "%s\037%s\037%s\037%s\n", kind, num, feature, status
    }
    END { if (!found) printf "NOHEADER\037\037\037\n" }
  ' "$roadmap"
)

# --- 2 and 3. Defects ------------------------------------------------------------------------------------------
# Every qa/defects/*.md except README.md (qa/CLAUDE.md names them <PREFIX>-NNN.md, usually BUG-…). The frontmatter
# is the block between a first line «---» and the next «---». Values may be quoted, carry a trailing «# comment»
# or CRLF line ends; keys and values compare case-insensitively.
fm_value() { # <file> <key>: prints the value of <key> in the frontmatter, or nothing
  awk -v key="$2" -v q="'" '
    { sub(/\r$/, "") }
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    {
      line = $0
      if (match(tolower(line), "^[ \t]*" key "[ \t]*:")) {
        v = substr(line, RLENGTH + 1)
        sub(/[ \t]+#.*$/, "", v)
        gsub(/^[ \t]+|[ \t]+$/, "", v)
        if (v ~ /^".*"$/ || v ~ ("^" q ".*" q "$")) v = substr(v, 2, length(v) - 2)
        print v; exit
      }
    }
  ' "$1"
}

defects_seen=0
if [ -d "$defects_dir" ]; then
  shopt -s nullglob
  for file in "$defects_dir"/*.md; do
    name="$(basename "$file")"
    [ "$name" = "README.md" ] && continue
    defects_seen=$((defects_seen + 1))
    rel="qa/defects/$name"
    severity="$(fm_value "$file" severity)"
    status="$(fm_value "$file" status)"
    issue="$(fm_value "$file" jira_issue)"
    legacy_issue="$(fm_value "$file" github_issue)"
    id="$(fm_value "$file" id)"
    id="${id:-${name%.md}}"
    if [ -z "$severity" ] || [ -z "$status" ]; then
      offenders+=("defecto ${rel}: frontmatter sin severity o status legibles (qa/CLAUDE.md, «Defect format»)")
      continue
    fi
    sev_l="$(printf '%s' "$severity" | tr '[:upper:]' '[:lower:]')"
    st_l="$(printf '%s' "$status" | tr '[:upper:]' '[:lower:]')"
    open=0
    case "$st_l" in open | inprogress | "in progress") open=1 ;; esac
    [ "$open" = 1 ] || continue
    case "$sev_l" in
      critical | high) offenders+=("defecto ${id} (${rel}): ${severity}, ${status}") ;;
    esac
    mirrored=0
    for value in "$issue" "$legacy_issue"; do
      case "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')" in "" | "~" | null) ;; *) mirrored=1 ;; esac
    done
    if [ "$sev_l" != "info" ] && [ "$mirrored" = 0 ]; then
      offenders+=("defecto ${id} (${rel}): ${severity}, ${status}, sin bug en Jira (jira_issue vacío)")
    fi
  done
  shopt -u nullglob
fi

if [ "${#offenders[@]}" -gt 0 ]; then
  echo "✖ Compuerta de QA de caja negra (constitución XIX): ${#offenders[@]} infractor(es); este PR a main no se fusiona:"
  printf '  - %s\n' "${offenders[@]}"
  echo "Termina la pasada de cada fila pendiente (/qa-blackbox), refleja cada defecto como bug en Jira"
  echo "(scripts/qa-jira-bug.sh) y corrige o retriaja los defectos Critical/High abiertos (qa/CLAUDE.md, «Defect lifecycle»)."
  exit 1
fi

if [ "$rows_seen" -eq 0 ]; then
  echo "✔ Compuerta de QA: el roadmap no tiene filas todavía («(none yet)»); nada que bloquear. ${defects_seen} defecto(s) revisado(s)."
else
  echo "✔ Compuerta de QA: ${rows_seen} fila(s) del roadmap sin pasada pendiente y ${defects_seen} defecto(s) sin bloqueantes abiertos."
fi
