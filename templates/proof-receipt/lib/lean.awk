# lean.awk: extract theorem statements from Lean 4 source.
#
#   LC_ALL=C awk -v file=PATH -f lean.awk SOURCE
#
# Output (tab-separated): file  lean  FULL.NAME  statement  norm  display
# FULL.NAME is the namespace-qualified name. The statement is everything after
# the name up to `:=`, ` where`, or a leading `|` at bracket depth 0.
# A text heuristic, not a parser: covers `theorem` and `lemma`, not Prop-valued
# `def` or `instance`.

BEGIN { bc = 0; instr = 0; ns = 0; state = 0 }

function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function squash(s) { gsub(/[ \t]+/, " ", s); return trim(s) }

function strip(s,    out, i, n, c, c2) {
  out = ""; n = length(s); i = 1
  while (i <= n) {
    c = substr(s, i, 1); c2 = substr(s, i, 2)
    if (bc > 0) {
      if (c2 == "/-") { bc++; i += 2; continue }
      if (c2 == "-/") { bc--; i += 2; if (bc == 0) out = out " "; continue }
      i++; continue
    }
    if (instr) {
      if (c == "\\") { i += 2; continue }
      if (c == "\"") { instr = 0; out = out c }
      i++; continue
    }
    if (c2 == "--") break
    if (c2 == "/-") { bc = 1; i += 2; continue }
    if (c == "\"") instr = 1
    out = out c; i++
  }
  return out
}

function rmattrs(s,    i, n, d, c) {
  while (s ~ /^[ \t]*@\[/) {
    sub(/^[ \t]*/, "", s); n = length(s); d = 0
    for (i = 2; i <= n; i++) {
      c = substr(s, i, 1)
      if (c == "[") d++
      else if (c == "]") { d--; if (d == 0) break }
    }
    s = (i > n) ? "" : substr(s, i + 1)
  }
  return s
}

function prefix(    i, s) {
  s = ""
  for (i = 1; i <= ns; i++) if (nsn[i] != "") s = s nsn[i] "."
  return s
}

function finish(    disp, norm) {
  disp = squash(stmt)
  norm = disp; gsub(/[ \t]+/, "", norm)
  printf "%s\tlean\t%s\tstatement\t%s\t%s\n", file, fname, norm, disp
  state = 0
}

{
  line = strip($0)
  if (state == 0) {
    t = rmattrs(line)
    if (t ~ /^[ \t]*namespace[ \t]+[^ \t]/) {
      sub(/^[ \t]*namespace[ \t]+/, "", t); sub(/[ \t].*$/, "", t)
      ns++; nsn[ns] = t; next
    }
    if (t ~ /^[ \t]*((noncomputable|public|private)[ \t]+)*section([ \t]|$)/ || t ~ /^[ \t]*mutual([ \t]|$)/) { ns++; nsn[ns] = ""; next }
    if (t ~ /^[ \t]*end([ \t]|$)/) { if (ns > 0) ns--; next }
    if (t ~ /^[ \t]*((private|protected|noncomputable|nonrec|unsafe|partial|public)[ \t]+)*(theorem|lemma)[ \t]+[^ \t]/) {
      sub(/^[ \t]*((private|protected|noncomputable|nonrec|unsafe|partial|public)[ \t]+)*(theorem|lemma)[ \t]+/, "", t)
      for (j = 1; j <= length(t) && index(" \t({[:", substr(t, j, 1)) == 0; j++) ;
      nm = substr(t, 1, j - 1)
      rest = substr(t, j)
      if (nm ~ /^_root_\./) fname = substr(nm, 8)
      else fname = prefix() nm
      stmt = ""; pd = 0; state = 1; first = 1
      line = rest
    } else next
  }
  # state 1: accumulate the statement until its terminator
  if (!first && pd == 0 && line ~ /^[ \t]*\|/) { finish(); next }
  first = 0
  n = length(line)
  for (i = 1; i <= n; i++) {
    c = substr(line, i, 1)
    if (c == "(" || c == "[" || c == "{") pd++
    else if (c == ")" || c == "]" || c == "}") pd--
    else if (pd == 0 && substr(line, i, 2) == ":=") { finish(); next }
    else if (pd == 0 && substr(line, i, 5) == "where" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t]/) && substr(line, i + 5, 1) !~ /[A-Za-z0-9_.']/) { finish(); next }
    stmt = stmt c
  }
  stmt = stmt " "
}

END { if (state == 1) finish() }
