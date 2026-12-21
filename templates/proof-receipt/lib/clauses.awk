# clauses.awk: extract spec clauses from Dafny, Verus, or Kani (Rust) source.
#
#   awk -v lang=dafny|verus|kani -v file=PATH -f clauses.awk SOURCE
#
# Output, one record per line, tab-separated:
#   file  lang  key  kind  norm  display
# kind: requires | ensures | ret (named return values) | harness | unwind | assume | assert
# norm is the clause with all whitespace removed (comparison key); display is
# whitespace-collapsed. This is a text heuristic, not a parser: it reads
# declaration headers up to the body brace and skips bodies by brace depth.
# Only declarations that carry at least one clause are emitted.

BEGIN { bc = 0; instr = 0; depth = 0; nc = 0; state = 0; pending = ""; pattrs = ""; inattr = 0 }

function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function squash(s) { gsub(/[ \t]+/, " ", s); return trim(s) }
function nows(s) { gsub(/[ \t]+/, "", s); return s }

# Remove // and nested /* */ comments; blank string contents (keep the quotes)
# so braces inside strings do not move the depth counters.
function strip(s,    out, i, n, c, c2) {
  out = ""; n = length(s); i = 1
  while (i <= n) {
    c = substr(s, i, 1); c2 = substr(s, i, 2)
    if (bc > 0) {
      if (c2 == "/*") { bc++; i += 2; continue }
      if (c2 == "*/") { bc--; i += 2; if (bc == 0) out = out " "; continue }
      i++; continue
    }
    if (instr) {
      if (c == "\\") { i += 2; continue }
      if (c == "\"") { instr = 0; out = out c }
      i++; continue
    }
    if (c2 == "//") break
    if (c2 == "/*") { bc = 1; i += 2; continue }
    if (c == "\"") instr = 1
    out = out c; i++
  }
  return out
}

# Remove balanced groups that start with `open` and close with the bracket
# pair (o, cl), e.g. Dafny {:attr ...} or Rust #[...] / #![...].
function rmgroup(s, open, o, cl,    p, i, n, d, c, out) {
  out = ""
  while ((p = index(s, open)) > 0) {
    out = out substr(s, 1, p - 1)
    n = length(s); d = 0
    for (i = p; i <= n; i++) {
      c = substr(s, i, 1)
      if (c == o) d++
      else if (c == cl) { d--; if (d == 0) break }
    }
    s = (i > n) ? "" : substr(s, i + 1)
  }
  return out s
}

# Capture Rust attributes (for Kani) before they are removed.
function grab_attrs(s,    p, i, n, d, c) {
  while ((p = index(s, "#[")) > 0) {
    n = length(s); d = 0
    for (i = p + 1; i <= n; i++) {
      c = substr(s, i, 1)
      if (c == "[") d++
      else if (c == "]") { d--; if (d == 0) break }
    }
    pattrs = pattrs " " substr(s, p, i - p + 1)
    s = (i > n) ? "" : substr(s, i + 1)
  }
}

function is_container(l) {
  if (lang == "dafny")
    return l ~ /^[ \t]*((abstract|ghost|static|opaque|replaceable)[ \t]+)*(module|class|trait|datatype|codatatype|newtype)[ \t]/
  return l ~ /^[ \t]*(pub(\([^)]*\))?[ \t]+)?(unsafe[ \t]+)?(mod|impl|trait)([ \t<]|$)/
}

function container_name(l,    t, d, i, c) {
  t = l
  if (lang == "dafny") {
    sub(/^[ \t]*((abstract|ghost|static|opaque|replaceable)[ \t]+)*(module|class|trait|datatype|codatatype|newtype)[ \t]+/, "", t)
    sub(/^refines[ \t]+/, "", t)
    match(t, /^[A-Za-z_][A-Za-z0-9_'?.]*/)
    return RSTART ? substr(t, 1, RLENGTH) : "?"
  }
  sub(/^[ \t]*(pub(\([^)]*\))?[ \t]+)?(unsafe[ \t]+)?/, "", t)
  sub(/\{.*$/, "", t); sub(/[ \t]where[ \t].*$/, "", t)
  if (t ~ /^impl[ \t]*</) {
    t = substr(t, index(t, "<")); d = 0
    for (i = 1; i <= length(t); i++) {
      c = substr(t, i, 1)
      if (c == "<") d++
      else if (c == ">" && substr(t, i - 1, 1) != "-") { d--; if (d == 0) break }
    }
    t = "impl " substr(t, i + 1)
  }
  sub(/^(mod|trait|impl)[ \t]+/, "", t)
  sub(/^[ \t]*/, "", t)
  return squash(t)
}

function is_decl(l) {
  if (lang == "dafny")
    return l ~ /^[ \t]*((ghost|static|twostate|least|greatest|opaque|abstract|nonghost|inductive)[ \t]+)*(method|function|lemma|predicate|constructor|iterator|copredicate|colemma)([ \t(<]|$)/
  return l ~ /^[ \t]*(pub(\([^)]*\))?[ \t]+)?((open|closed|uninterp|broadcast|axiom|const|unsafe|async|default)[ \t]+)*((spec|proof|exec)(\([a-z_]+\))?[ \t]+)?fn[ \t]+[A-Za-z_]/
}

function decl_name(l,    t) {
  t = l
  if (lang == "dafny") {
    sub(/^[ \t]*((ghost|static|twostate|least|greatest|opaque|abstract|nonghost|inductive)[ \t]+)*(method|function|lemma|predicate|constructor|iterator|copredicate|colemma)/, "", t)
    sub(/^[ \t]+method([ \t]|$)/, " ", t)
    t = trim(t)
    match(t, /^[A-Za-z_][A-Za-z0-9_'?]*/)
    return RSTART ? substr(t, 1, RLENGTH) : "constructor"
  }
  sub(/^.*fn[ \t]+/, "", t)
  match(t, /^[A-Za-z_][A-Za-z0-9_]*/)
  return substr(t, 1, RLENGTH)
}

function cpath(    i, s, sep) {
  sep = (lang == "dafny") ? "." : "::"
  s = ""
  for (i = 1; i <= nc; i++) s = s cname[i] sep
  return s
}

function cpop() { while (nc > 0 && cdepth[nc] > depth) nc-- }

# Is the `{` that follows this accumulated signature the body brace?
function body_brace(sig,    t, lc) {
  t = sig; sub(/[ \t]+$/, "", t)
  if (t == "") return 1
  lc = substr(t, length(t), 1)
  if (lc == "*") return (t ~ /(decreases|reads|modifies)[ \t]*\*$/)
  if (t ~ /(=>|\|\||&&)$/) return 0
  if (index("=<!&+-/%(:[", lc) > 0) return 0
  if (t ~ /(^|[^A-Za-z0-9_])in$/) return 0
  return 1
}

function rec(key, kind, text) {
  text = squash(text)
  sub(/[ \t]*[;,]$/, "", text)
  if (text == "") return
  printf "%s\t%s\t%s\t%s\t%s\t%s\n", file, lang, key, kind, nows(text), text
}

# Split a header into keyword sections at paren depth 0 and emit clauses.
function emit(    s, n, i, c, pd, tf, kw, kws, seg, segk, nseg, j, w, best, bl, header, k, key, rets, t, parts, np, q, cur, attrs, m, body) {
  s = sig; n = length(s); pd = 0; nseg = 0
  segk[0] = "header"; seg[0] = ""
  if (lang == "dafny") kws = "yield requires|yield ensures|requires|ensures|modifies|reads|decreases|returns|yields"
  else kws = "requires|ensures|recommends|decreases|returns|opens_invariants|no_unwind|via|when|default_ensures"
  np = split(kws, kw, "|")
  i = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "(" || c == "[" || c == "{") pd++
    else if (c == ")" || c == "]" || c == "}") pd--
    if (pd == 0 && (i == 1 || substr(s, i - 1, 1) ~ /[^A-Za-z0-9_'.]/)) {
      best = ""; bl = 0
      for (j = 1; j <= np; j++) {
        w = kw[j]
        if (substr(s, i, length(w)) == w && substr(s, i + length(w), 1) !~ /[A-Za-z0-9_']/) { best = w; bl = length(w); break }
      }
      if (best != "") { nseg++; segk[nseg] = best; seg[nseg] = ""; i += bl; continue }
    }
    seg[nseg] = seg[nseg] c
    i++
  }
  header = seg[0]
  key = cpath() name
  keycount[key]++
  if (keycount[key] > 1) key = key "#" keycount[key]
  k = 0
  # named return values
  rets = ""
  if (lang == "dafny") {
    for (j = 1; j <= nseg; j++) if (segk[j] == "returns") {
      t = seg[j]
      while (match(t, /[A-Za-z_][A-Za-z0-9_']*[ \t]*:/)) {
        q = substr(t, RSTART, RLENGTH); sub(/[ \t]*:$/, "", q)
        if (q != "ghost") rets = rets " " q
        t = substr(t, RSTART + RLENGTH)
        sub(/^[^,]*/, "", t)
      }
    }
    if (match(header, /\)[ \t]*:[ \t]*\([ \t]*[A-Za-z_][A-Za-z0-9_']*[ \t]*:/)) {
      q = substr(header, RSTART, RLENGTH); sub(/^\)[ \t]*:[ \t]*\([ \t]*/, "", q); sub(/[ \t]*:$/, "", q)
      rets = rets " " q
    }
  } else if (match(header, /->[ \t]*\([ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*:/)) {
    q = substr(header, RSTART, RLENGTH); sub(/^->[ \t]*\([ \t]*/, "", q); sub(/[ \t]*:$/, "", q)
    rets = q
  }
  for (j = 1; j <= nseg; j++) {
    t = segk[j]
    if (t == "yield requires") t = "requires"
    if (t == "yield ensures" || t == "default_ensures") t = "ensures"
    if (lang != "dafny" && t == "returns") { seg[j] = "returns " seg[j]; t = "ensures" }
    if (t != "requires" && t != "ensures") continue
    if (lang == "dafny") { rec(key, t, seg[j]); k++; continue }
    # Verus: comma-separated clause list; protect commas in forall|..| binders
    cur = seg[j]
    while (match(cur, /(forall|exists|choose)[ \t]*\|[^|]*,[^|]*\|/)) {
      q = substr(cur, RSTART, RLENGTH); gsub(/,/, "\001", q)
      cur = substr(cur, 1, RSTART - 1) q substr(cur, RSTART + RLENGTH)
    }
    pd = 0; w = ""; tf = 0
    for (i = 1; i <= length(cur); i++) {
      c = substr(cur, i, 1)
      if (c == "(" || c == "[" || c == "{") pd++
      else if (c == ")" || c == "]" || c == "}") pd--
      else if (c == "<" && (tf > 0 || substr(cur, i - 2, 2) == "::")) tf++
      else if (c == ">" && tf > 0) tf--
      if (c == "," && pd == 0 && tf == 0) { gsub(/\001/, ",", w); rec(key, t, w); if (trim(w) != "") k++; w = ""; continue }
      w = w c
    }
    gsub(/\001/, ",", w); if (trim(w) != "") { rec(key, t, w); k++ }
  }
  if (lang == "kani") {
    attrs = dattrs
    while (match(attrs, /kani::(requires|ensures)\(/)) {
      t = substr(attrs, RSTART + 6, RLENGTH - 7)
      attrs = substr(attrs, RSTART + RLENGTH - 1)
      pd = 0; w = ""
      for (i = 1; i <= length(attrs); i++) {
        c = substr(attrs, i, 1)
        if (c == "(") { pd++; if (pd == 1) continue }
        else if (c == ")") { pd--; if (pd == 0) break }
        w = w c
      }
      rec(key, t, w); k++
      attrs = substr(attrs, i + 1)
    }
    if (dattrs ~ /kani::proof/) {
      rec(key, "harness", "present"); k++
      if (match(dattrs, /kani::unwind\([ \t]*[0-9]+/)) {
        q = substr(dattrs, RSTART, RLENGTH); sub(/^kani::unwind\([ \t]*/, "", q)
        rec(key, "unwind", q)
      }
      body = hbody
      while (match(body, /(kani::assume|kani::any_where|kani::assert|assert_eq!|assert_ne!|assert!)[ \t]*\(/)) {
        m = substr(body, RSTART, RLENGTH); sub(/[ \t]*\($/, "", m)
        t = (m ~ /assume|any_where/) ? "assume" : "assert"
        body = substr(body, RSTART + RLENGTH - 1)
        pd = 0; w = ""
        for (i = 1; i <= length(body); i++) {
          c = substr(body, i, 1)
          if (c == "(") { pd++; if (pd == 1) continue }
          else if (c == ")") { pd--; if (pd == 0) break }
          w = w c
        }
        rec(key, t, m "(" squash(w) ")")
        body = substr(body, i + 1)
      }
    }
  }
  if (k > 0 && rets != "") rec(key, "ret", rets)
}

{
  raw = $0
  line = strip(raw)
  gsub(/'[{}]'/, "'c'", line)
  if (lang == "dafny") line = rmgroup(line, "{:", "{", "}")
  else {
    if (lang == "kani" && state == 0) {
      if (inattr) { pattrs = pattrs " " line; if (line ~ /\][ \t]*$/) inattr = 0; line = "" }
      else {
        grab_attrs(line)
        if (line ~ /#\[/ && line !~ /\]/) { inattr = 1; pattrs = pattrs " " line; line = "" }
      }
    }
    line = rmgroup(rmgroup(line, "#![", "[", "]"), "#[", "[", "]")
  }

  if (state == 1 && lang == "dafny" && (is_decl(line) || is_container(line))) { emit(); state = 0 }
  if (state == 0) {
    if (is_container(line)) pending = container_name(line)
    if (is_decl(line)) {
      name = decl_name(line); sig = ""; pd = 0; state = 1
      dattrs = pattrs; pattrs = ""; hbody = ""
    }
  }

  n = length(line)
  for (i = 1; i <= n; i++) {
    c = substr(line, i, 1)
    if (state == 0) {
      if (c == "{") { depth++; if (pending != "") { nc++; cname[nc] = pending; cdepth[nc] = depth; pending = "" } }
      else if (c == "}") { depth--; cpop(); pattrs = "" }
      else if (c == ";") { pending = ""; pattrs = "" }
      continue
    }
    if (state == 1) {
      if (c == "{" && pd == 0 && body_brace(sig)) { state = 2; bodyd = depth; depth++; continue }
      if (c == "(" || c == "[" || c == "{") pd++
      else if (c == ")" || c == "]") pd--
      else if (c == "}") {
        if (pd > 0) pd--
        else { emit(); state = 0; depth--; cpop(); continue }
      }
      else if (c == ";" && pd == 0 && lang != "dafny") { emit(); state = 0; continue }
      sig = sig c
      continue
    }
    # state 2: inside a body
    if (c == "{") depth++
    else if (c == "}") { depth--; if (depth == bodyd) { emit(); state = 0; continue } }
    if (lang == "kani") hbody = hbody c
  }
  if (state == 1) sig = sig " "
  if (state == 2 && lang == "kani") hbody = hbody " "
}

END { if (state == 1) emit() }
