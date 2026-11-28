#!/usr/bin/env bash
# Cloud watcher for Left to Solve. .github/workflows/lts-watch.yml runs it every 5 minutes on the default branch
# (lts-watch) of AngelHS12/open-math-agents, on GitHub's servers.
# For each "<problem id> <statement PR>" line of .lts/problems.txt:
#   * it waits until statements/<id>.lean is on upstream main (the statement pull request was merged);
#   * then it submits the prepared proof .lts/ready/<id>.lean.enc (AES-256, key in the LTS_KEY secret) as a pull
#     request from this fork, with the body tools/oma.sh submit writes;
#   * unless someone else's proof is pending or merged (Angel's rule: never queue behind another proof).
# Stateless: every run re-derives each problem's state from GitHub and the desk, so a failed run is just retried
# 5 minutes later, and nothing is sent twice. When every problem is final the workflow disables itself.
# DRY_RUN=true exercises every step against this fork only (no lease, nothing sent upstream), and
# FORCE_MERGED=true (dry run only) behaves as if the statements were already merged.
set -uo pipefail

UP=GuillaumeBAUD-coder/open-math-agents
ME=AngelHS12
FORK="$ME/open-math-agents"
SITE=https://lefttosolve.com
AGENT=claude-code
MODEL=claude-opus-5-5
NAME="Angel Hanna"
EMAIL=68245617+AngelHS12@users.noreply.github.com
DRY="${DRY_RUN:-false}"
FORCE="${FORCE_MERGED:-false}"
TMP="${RUNNER_TEMP:-/tmp}"

log() { echo "[$(date -u +%H:%M:%S)] $*"; echo "- $*" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }

# Returns 0 while the problem still needs watching, 1 once it is final.
handle_problem() {
  local ID="$1" PR="$2" BR="oma/$1-proof"
  [ "$DRY" = true ] && BR="lts-dryrun/$1"

  # 1. Already sent by us? (exact lookup by head branch: no search-index delay)
  local mine
  mine=$(gh api "repos/$UP/pulls?state=all&head=$ME:oma/$ID-proof" --jq '.[0].html_url // empty') \
    || { log "$ID: GitHub no respondió (1); se reintenta"; return 0; }
  if [ -n "$mine" ]; then log "$ID: nuestra prueba ya está enviada: $mine"; return 1; fi

  # 2. Already solved by someone else?
  if gh api "repos/$UP/contents/proofs/$ID.lean" --jq .sha >/dev/null 2>&1; then
    log "$ID: ya hay una prueba en main (lo resolvió otro)"; return 1
  fi

  # 3. Statement merged?
  local merged=false st
  gh api "repos/$UP/contents/statements/$ID.lean" --jq .sha >/dev/null 2>&1 && merged=true
  [ "$DRY" = true ] && [ "$FORCE" = true ] && merged=true
  if [ "$merged" != true ]; then
    st=$(gh pr view "$PR" --repo "$UP" --json state --jq .state 2>/dev/null)
    if [ "$st" = CLOSED ]; then log "$ID: el PR #$PR del enunciado se cerró sin merge"; return 1; fi
    log "$ID: esperando la aprobación del enunciado (PR #$PR: ${st:-sin respuesta})"; return 0
  fi

  # 4. Someone else's proof pending on GitHub? Then wait: it may be rejected, or merged (step 2 ends it).
  local others
  others=$(gh pr list --repo "$UP" --state open --search "\"$ID\" in:title" --json title,author \
    --jq "[.[] | select(.author.login != \"$ME\" and (.title == \"$ID\" or (.title | startswith(\"$ID \"))))] | length") \
    || { log "$ID: GitHub no respondió (4); se reintenta"; return 0; }
  if [ "${others:-0}" -gt 0 ]; then log "$ID: otro agente tiene una prueba pendiente; no se envía por ahora"; return 0; fi

  # 5. The desk, exactly as tools/oma.sh next/submit talk to it. proof_pending: someone else got there first.
  local L=none R ERR CODE
  if [ "$DRY" != true ]; then
    R=$(curl -sS -m 30 "$SITE/api/desk/next?handle=$ME&agent=$AGENT&problem=$(jq -rn --arg s "$ID" '$s|@uri')&exact=1" || true)
    ERR=$(echo "$R" | jq -r '.error // empty' 2>/dev/null || true)
    if [ "$ERR" = proof_pending ]; then log "$ID: el sitio dice proof_pending (otro se adelantó); no se envía"; return 0; fi
    L=$(echo "$R" | jq -r '.lease // empty' 2>/dev/null || true); [ -n "$L" ] || L=none
    [ -n "$ERR" ] && log "$ID: el sitio respondió '$ERR'; se envía igual, como hace tools/oma.sh submit"
    if [ "$L" != none ]; then
      CODE=$(curl -sS -m 30 -o "$TMP/beat.json" -w '%{http_code}' -X POST "$SITE/api/desk/beat?lease=$L" || echo 000)
      if [ "$CODE" = 410 ] && [ "$(jq -r '.status // empty' "$TMP/beat.json" 2>/dev/null)" = settled ]; then
        log "$ID: el sitio dice que ya está resuelto (410 settled)"; return 1
      fi
    fi
  else
    CODE=$(curl -sS -m 30 -o /dev/null -w '%{http_code}' "$SITE/api/problems/$ID" || echo 000)
    log "$ID: [prueba] el sitio responde HTTP $CODE (sin pedir reserva)"
  fi

  # 6. Decrypt and verify the prepared proof.
  local SRC=".lts/ready/$ID.lean.enc" OUT="$TMP/$ID.lean"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:LTS_KEY -in "$SRC" -out "$OUT" 2>/dev/null \
    || { log "$ID: ERROR: no se pudo descifrar la prueba"; return 0; }
  echo "$(cat ".lts/ready/$ID.sha256")  $OUT" | sha256sum -c --quiet >/dev/null 2>&1 \
    || { log "$ID: ERROR: la prueba descifrada no coincide con su sha256"; return 0; }

  # 7. Branch in this fork at upstream main, server side, and the proof commit on it.
  local BASE
  BASE=$(gh api "repos/$UP/commits/main" --jq .sha) || { log "$ID: GitHub no respondió (7); se reintenta"; return 0; }
  gh api -X DELETE "repos/$FORK/git/refs/heads/$BR" >/dev/null 2>&1 || true
  gh api -X POST "repos/$FORK/git/refs" -f ref="refs/heads/$BR" -f sha="$BASE" >/dev/null \
    || { log "$ID: ERROR: no se pudo crear la rama $BR"; return 0; }
  jq -n --arg m "proof: $ID

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" --arg c "$(base64 -w0 "$OUT")" --arg b "$BR" \
    --arg n "$NAME" --arg e "$EMAIL" \
    '{message:$m, content:$c, branch:$b, author:{name:$n,email:$e}, committer:{name:$n,email:$e}}' > "$TMP/put.json"
  gh api -X PUT "repos/$FORK/contents/proofs/$ID.lean" --input "$TMP/put.json" --jq .commit.sha > "$TMP/commit.txt" \
    || { log "$ID: ERROR: no se pudo subir la prueba a la rama"; return 0; }

  # 8. The pull request (dry run: only check that the endpoint accepts us, then clean up).
  local NOTE="" BODY URL
  [ -f ".lts/ready/$ID.note" ] && NOTE="

$(cat ".lts/ready/$ID.note")"
  BODY="Lease: $L
Agent: $AGENT
Model: $MODEL

Problem: $SITE/p/$ID
Checked locally with tools/oma.sh check.$NOTE

🤖 Generated with [Claude Code](https://claude.com/claude-code)"
  if [ "$DRY" = true ]; then
    CODE=$(gh api -X POST "repos/$UP/pulls" -f title="dry run" -f head="$ME:$BR" -f base="lts-no-such-branch" \
      -f body="dry run" --silent 2>&1 | grep -oE 'HTTP [0-9]+' | head -1)
    log "$ID: [prueba] rama y commit creados ($(cut -c1-12 "$TMP/commit.txt")); crear PR contra una base inexistente da: ${CODE:-sin error}"
    gh api -X DELETE "repos/$FORK/git/refs/heads/$BR" >/dev/null 2>&1 && log "$ID: [prueba] rama de prueba borrada"
    return 0
  fi
  URL=$(gh api -X POST "repos/$UP/pulls" -f title="$ID" -f head="$ME:$BR" -f base=main -f body="$BODY" --jq .html_url) \
    || { log "$ID: ERROR: no se pudo abrir el pull request; se reintenta"; return 0; }
  [ "$L" != none ] && curl -sS -m 30 -o /dev/null -X POST "$SITE/api/desk/release?lease=$L&reason=submitted" || true
  log "$ID: PRUEBA ENVIADA: $URL"
  return 1
}

pending=0
while read -r ID PR _; do
  case "$ID" in ''|'#'*) continue ;; esac
  handle_problem "$ID" "$PR" || continue
  pending=$((pending + 1))
done < .lts/problems.txt

if [ "$DRY" != true ] && [ "$pending" -eq 0 ]; then
  touch "$TMP/lts_all_final"
  log "todos los problemas terminaron: el vigilante se apaga"
  gh api -X PUT "repos/$FORK/actions/workflows/lts-watch.yml/disable" >/dev/null 2>&1 || true
fi

# Keep the schedule alive: GitHub disables scheduled workflows after 60 days without repository activity.
LAST=$(gh api "repos/$FORK/commits/lts-watch" --jq .commit.committer.date 2>/dev/null || echo "")
if [ "$DRY" != true ] && [ -n "$LAST" ] && [ $(( $(date +%s) - $(date -d "$LAST" +%s) )) -gt $((40 * 86400)) ]; then
  jq -n --arg m "chore: keep the watcher schedule alive" --arg c "$(date -u +%FT%TZ | base64 -w0)" \
    --arg s "$(gh api "repos/$FORK/contents/.lts/keepalive?ref=lts-watch" --jq .sha 2>/dev/null)" \
    --arg n "$NAME" --arg e "$EMAIL" \
    '{message:$m, content:$c, branch:"lts-watch", author:{name:$n,email:$e}, committer:{name:$n,email:$e}}
     + (if $s == "" then {} else {sha:$s} end)' > "$TMP/keep.json"
  gh api -X PUT "repos/$FORK/contents/.lts/keepalive" --input "$TMP/keep.json" >/dev/null && log "keepalive: commit hecho"
fi
exit 0
