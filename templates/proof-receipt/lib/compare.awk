# compare.awk: diff spec records (from clauses.awk / lean.awk) at base vs head.
#
#   awk -F'\t' -f compare.awk BASE.tsv HEAD.tsv
#
# Output (tab-separated): CATEGORY  file  key  detail
# Blocking for binding: REMOVED WEAKENED REWRITTEN CHANGED TRIVIAL
# Informational:        STRENGTHENED GENERALIZED NEW UNWIND ADVISORY
# Spec-review list:     REVIEW (head clauses of every new or changed declaration)

BEGIN { FS = OFS = "\t"; SUBSEP = "\034" }

FILENAME == ARGV[1] { side = "b" }
FILENAME != ARGV[1] { side = "h" }
{
  fk = $1 SUBSEP $2 SUBSEP $3
  allk[fk] = 1
  if (side == "b") { inb[fk] = 1; bn[fk]++; bkind[fk, bn[fk]] = $4; bnorm[fk, bn[fk]] = $5; bdisp[fk, bn[fk]] = $6; bhas[fk, $4, $5] = 1 }
  else             { inh[fk] = 1; hn[fk]++; hkind[fk, hn[fk]] = $4; hnorm[fk, hn[fk]] = $5; hdisp[fk, hn[fk]] = $6; hhas[fk, $4, $5] = 1 }
}

function say(cat, fk, detail,    p) {
  split(fk, p, SUBSEP)
  print cat, p[1], p[3], detail
}

function trivial(kind, norm) {
  if (kind == "statement") return (norm ~ /:True$/)
  if (kind == "ensures") return (norm == "true")
  if (kind == "assert") return (norm == "assert!(true)" || norm == "kani::assert(true)")
  return 0
}

function review(fk,    i, k) {
  for (i = 1; i <= hn[fk]; i++) {
    k = hkind[fk, i]
    if (k == "ret" || k == "harness" || k == "unwind") continue
    say("REVIEW", fk, k ": " hdisp[fk, i])
  }
}

function retcheck(fk,    i, j, rets, nr, r, hit, d) {
  rets = ""
  for (i = 1; i <= hn[fk]; i++) if (hkind[fk, i] == "ret") rets = hdisp[fk, i]
  if (rets == "") return
  nr = split(rets, r, " ")
  for (i = 1; i <= hn[fk]; i++) {
    if (hkind[fk, i] != "ensures" || bhas[fk, "ensures", hnorm[fk, i]]) continue
    d = hdisp[fk, i]; hit = (d ~ /old\(/)
    for (j = 1; j <= nr && !hit; j++) if (d ~ ("(^|[^A-Za-z0-9_])" r[j] "([^A-Za-z0-9_]|$)")) hit = 1
    if (!hit) say("ADVISORY", fk, "ensures does not mention the return value (" rets ") or old(): " d)
  }
}

END {
  for (fk in allk) {
    if (inb[fk] && !inh[fk]) {
      for (i = 1; i <= bn[fk]; i++) if (bkind[fk, i] != "ret") say("REMOVED", fk, bkind[fk, i] ": " bdisp[fk, i])
      continue
    }
    if (!inb[fk]) {
      say("NEW", fk, "new declaration")
      for (i = 1; i <= hn[fk]; i++) if (trivial(hkind[fk, i], hnorm[fk, i])) say("TRIVIAL", fk, hkind[fk, i] ": " hdisp[fk, i])
      review(fk); retcheck(fk)
      continue
    }
    changed = 0
    # statements (Lean): direction of change cannot be decided mechanically
    for (i = 1; i <= bn[fk]; i++) if (bkind[fk, i] == "statement" && !hhas[fk, "statement", bnorm[fk, i]]) {
      for (j = 1; j <= hn[fk]; j++) if (hkind[fk, j] == "statement") say("CHANGED", fk, "statement was: " bdisp[fk, i] "  now: " hdisp[fk, j])
      changed = 1
    }
    # postconditions and harness assertions: dropping one weakens the spec
    for (pass = 1; pass <= 2; pass++) {
      kind = (pass == 1) ? "ensures" : "assert"
      nd = na = 0
      for (i = 1; i <= bn[fk]; i++) if (bkind[fk, i] == kind && !hhas[fk, kind, bnorm[fk, i]]) dropped[++nd] = bdisp[fk, i]
      for (i = 1; i <= hn[fk]; i++) if (hkind[fk, i] == kind && !bhas[fk, kind, hnorm[fk, i]]) added[++na] = hdisp[fk, i]
      if (nd && !na) for (i = 1; i <= nd; i++) say("WEAKENED", fk, kind " dropped: " dropped[i])
      if (nd && na) {
        for (i = 1; i <= nd; i++) say("REWRITTEN", fk, kind " was: " dropped[i])
        for (i = 1; i <= na; i++) say("REWRITTEN", fk, kind " now: " added[i])
      }
      if (!nd && na) for (i = 1; i <= na; i++) say("STRENGTHENED", fk, kind " added: " added[i])
      if (nd || na) changed = 1
    }
    # preconditions and input assumptions: adding one narrows what is proved
    for (pass = 1; pass <= 2; pass++) {
      kind = (pass == 1) ? "requires" : "assume"
      nd = na = 0
      for (i = 1; i <= bn[fk]; i++) if (bkind[fk, i] == kind && !hhas[fk, kind, bnorm[fk, i]]) dropped[++nd] = bdisp[fk, i]
      for (i = 1; i <= hn[fk]; i++) if (hkind[fk, i] == kind && !bhas[fk, kind, hnorm[fk, i]]) added[++na] = hdisp[fk, i]
      if (na && !nd) for (i = 1; i <= na; i++) say("WEAKENED", fk, kind " added (narrows what is proved): " added[i])
      if (nd && na) {
        for (i = 1; i <= nd; i++) say("REWRITTEN", fk, kind " was: " dropped[i])
        for (i = 1; i <= na; i++) say("REWRITTEN", fk, kind " now: " added[i])
      }
      if (nd && !na) for (i = 1; i <= nd; i++) say("GENERALIZED", fk, kind " removed: " dropped[i])
      if (nd || na) changed = 1
    }
    bu = hu = ""
    for (i = 1; i <= bn[fk]; i++) if (bkind[fk, i] == "unwind") bu = bdisp[fk, i]
    for (i = 1; i <= hn[fk]; i++) if (hkind[fk, i] == "unwind") hu = hdisp[fk, i]
    if (bu != hu) say("UNWIND", fk, "unwind bound " (bu == "" ? "default" : bu) " -> " (hu == "" ? "default" : hu) "; sound only if unwinding assertions pass")
    if (changed) {
      for (i = 1; i <= hn[fk]; i++) if (trivial(hkind[fk, i], hnorm[fk, i])) say("TRIVIAL", fk, hkind[fk, i] ": " hdisp[fk, i])
      review(fk); retcheck(fk)
    }
  }
}
