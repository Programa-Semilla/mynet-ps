#!/usr/bin/env bash
# Edita las filas de la tabla de campaña de qa/execution-roadmap.md («| # | Feature | Status | Orchestrator notes |»)
# para el hook speckit.qa.roadmap-register y /qa-watch-bugfix, de modo que sus SKILL.md no lleven programas awk (el
# arnés sustituye $0, $1… del cuerpo de un skill por sus argumentos).
#
#   scripts/qa-roadmap.sh [--file <roadmap>] register <slug> [--skipped <motivo>]
#       Añade «| N | <slug> | Not started | |» (N = mayor número + 1) sustituyendo la fila «(none yet)» o tras la última
#       fila de la tabla (otras tablas, como la leyenda, no se tocan). Con --skipped: «| — | <slug> | Skipped (<motivo>) | |».
#       Imprime el número de la fila. Idempotente: si la fila existe, no cambia nada e imprime su número.
#   scripts/qa-roadmap.sh [--file <roadmap>] status <slug>
#       Imprime el estado de la fila (sin negritas). --file - lee de stdin (p. ej. de `git show <rama>:<ruta>`).
#   scripts/qa-roadmap.sh [--file <roadmap>] notes <slug>
#       Imprime las notas de la fila (con «|» sin escapar); vacío si no tiene.
#   scripts/qa-roadmap.sh [--file <roadmap>] set-status <slug> <estado> [--note <texto>]
#       Cambia el estado y, con --note, añade el texto al final de las notas (conserva las existentes).
#   scripts/qa-roadmap.sh [--file <roadmap>] append-note <slug> <texto>
#       Añade el texto al final de las notas sin cambiar el estado.
# Por defecto --file es qa/execution-roadmap.md del directorio actual. Los «|» de los textos se escriben como «\|».
# Salida: 0 bien; 1 sin tabla o sin fila (status, notes, set-status, append-note); 2 argumentos.
set -euo pipefail

usage() { sed -n '5,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { printf 'qa-roadmap: %s\n' "$*" >&2; exit 1; }

file="qa/execution-roadmap.md"
if [ "${1:-}" = "--file" ]; then
  [ $# -ge 2 ] || usage
  file="$2"; shift 2
fi
cmd="${1:-}"; [ -n "$cmd" ] || usage; shift
slug="${1:-}"; [ -n "$slug" ] || usage; shift

status=""; note=""; mode=""
case "$cmd" in
  register)
    mode=register; status="Not started"
    if [ "${1:-}" = "--skipped" ]; then
      [ $# -ge 2 ] || usage
      status="Skipped ($2)"; shift 2
    fi ;;
  status) mode=status ;;
  notes) mode=notes ;;
  set-status)
    mode="set"; [ $# -ge 1 ] || usage; status="$1"; shift
    if [ "${1:-}" = "--note" ]; then
      [ $# -ge 2 ] || usage
      note="$2"; shift 2
    fi ;;
  append-note) mode="set"; [ $# -ge 1 ] || usage; note="$1"; shift ;;
  -h | --help) usage ;;
  *) usage ;;
esac
[ $# -eq 0 ] || usage
if [ "$file" = "-" ]; then
  [ "$mode" = status ] || [ "$mode" = notes ] || die "--file - solo vale para status y notes"
else
  [ -f "$file" ] || die "no existe $file"
fi

# One awk program for every command. Rows outside the campaign table are printed untouched. Inside it, escaped pipes
# (\|) are protected while splitting cells and restored when a row is rebuilt. Values come through ENVIRON, not -v,
# so awk does not interpret backslashes in them.
# An awk program: its $ fields are awk, not shell.
# shellcheck disable=SC2016
program='
function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
function esc(s) { gsub(/\|/, "\\|", s); return s }
function cells(line, c,   n, i) {
  gsub(/\\\|/, "\001", line)
  n = split(line, c, "|")
  for (i = 1; i <= n; i++) { c[i] = trim(c[i]); gsub(/\001/, "\\|", c[i]) }
  return n
}
function plain(s) { gsub(/\\\|/, "|", s); return s }
BEGIN { mode = ENVIRON["QA_MODE"]; slug = ENVIRON["QA_SLUG"]; status = ENVIRON["QA_STATUS"]; note = ENVIRON["QA_NOTE"] }
{ raw = $0; line = $0; cr = sub(/\r$/, "", line) ? "\r" : "" }
!found && line ~ /^\|[ \t]*#[ \t]*\|[ \t]*Feature[ \t]*\|[ \t]*Status[ \t]*\|/ { found = 1; intable = 1; out[++n] = raw; next }
intable && line !~ /^\|/ { intable = 0 }
intable && line ~ /^\|[ \t:|-]+$/ { out[++n] = raw; last = n; next }
intable {
  k = cells(line, c)
  num = c[2]; feat = plain(c[3]); st = c[4]
  if (num ~ /^[0-9]+$/ && num + 0 > max) max = num + 0
  if (num == "(none yet)") { placeholder = n + 1 }
  else if (feat == slug && !row) {
    row = n + 1; rownum = num
    if (mode == "status") { gsub(/\*/, "", st); print plain(trim(st)); exit }
    if (mode == "notes") { print plain(c[5]); exit }
    if (mode == "set") {
      if (status != "") c[4] = esc(status)
      if (note != "") c[5] = (c[5] == "" ? esc(note) : c[5] " " esc(note))
      raw = "| " c[2] " | " c[3] " | " c[4] " |" (c[5] == "" ? " |" : " " c[5] " |") cr
    }
  }
  out[++n] = raw; last = n; next
}
{ out[++n] = raw }
END {
  if (mode == "status" || mode == "notes") { if (!row) exit 1; exit 0 }
  if (!found) exit 3
  if (mode == "set") { if (!row) exit 4; for (i = 1; i <= n; i++) print out[i]; exit 0 }
  # register
  if (row) { print rownum > "/dev/stderr"; exit 5 }
  newnum = (status ~ /^Skipped/) ? "—" : (max + 1)
  newrow = "| " newnum " | " esc(slug) " | " esc(status) " | |"
  for (i = 1; i <= n; i++) {
    if (i == placeholder) { print newrow; continue }
    print out[i]
    if (i == last && !placeholder) print newrow
  }
  print newnum > "/dev/stderr"
}'

tmp="$(mktemp)"
errf="$(mktemp)"
trap 'rm -f "$tmp" "$errf"' EXIT
code=0
if [ "$file" = "-" ]; then
  QA_MODE="$mode" QA_SLUG="$slug" QA_STATUS="$status" QA_NOTE="$note" awk "$program" || code=$?
  [ "$code" = 0 ] || die "no hay fila para ${slug}"
  exit 0
fi
QA_MODE="$mode" QA_SLUG="$slug" QA_STATUS="$status" QA_NOTE="$note" awk "$program" "$file" > "$tmp" 2> "$errf" || code=$?
case "$mode:$code" in
  status:0 | notes:0) cat "$tmp" ;;
  status:* | notes:*) die "no hay fila para ${slug} en $file" ;;
  *:3) die "no se encontró la tabla «| # | Feature | Status | …» en $file" ;;
  set:4) die "no hay fila para ${slug} en $file" ;;
  set:0) cat "$tmp" > "$file" ;;
  register:5) echo "qa-roadmap: ${slug} ya está registrada (fila $(cat "$errf")); sin cambios." >&2; cat "$errf" ;;
  register:0) cat "$tmp" > "$file"; cat "$errf" ;;
  *) die "awk falló (código $code)" ;;
esac
