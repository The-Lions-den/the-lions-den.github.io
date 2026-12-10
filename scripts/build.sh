#!/usr/bin/env bash
# Lions Den one-command build: check, test, bump version, push, wait for GitHub, report.
#   scripts/build.sh "short description of the changes"
# Optional: CLAUDE_SESSION=<session url> adds a Claude-Session trailer to the commit.
#           SKIP_TESTS=1 skips the multi-phone test (not recommended).
set -euo pipefail
REPO=The-Lions-den/the-lions-den.github.io
cd "$(dirname "$0")/.."
MSG="${1:?usage: scripts/build.sh \"what changed\"}"
T0=$(date +%s); echo "== build started $(date +%T)"

git pull -q --rebase --autostash

# 1. the app's script must parse
node -e "const h=require('fs').readFileSync('app/index.html','utf8');new Function(h.split('<script>')[1].split('</script>')[0]);" \
  && echo "app script: OK"
python3 -m py_compile scripts/feed.py && rm -rf scripts/__pycache__ && echo "feed.py: OK"

# 2. multi-phone test
if [ -z "${SKIP_TESTS:-}" ]; then
  [ -d tests/node_modules/jsdom ] || npm install --prefix tests --silent --no-audit --no-fund >/dev/null
  OUT=$(node tests/sync.js 2>&1 || true)
  echo "$OUT" | grep -v '^PASS' | tail -15
  echo "$OUT" | grep -q '^ALL PASS' || { echo "!! tests failed - nothing pushed"; exit 1; }
  echo "tests: $(echo "$OUT" | grep -c '^PASS') checks pass"
fi

# 3. version checks and bump. Versions are vMAJOR.NN (two-digit build number: v4.01, v4.02 ... v4.09, v4.10),
#    so a new number can never read like an older one (v3.20 looked like v3.2).
#    The release list is the commit history: every build commit starts "vX.YY: ". (Tags can't be pushed from Claude's sessions.)
git fetch -q origin
RELS=$(git log origin/main --format='%H %s' | grep -E '^[0-9a-f]+ v[0-9]+\.[0-9]+: ' | awk '{print $1, substr($2,1,length($2)-1)}')
CUR=$(grep -o "lions-den-v[0-9]*-[0-9]*" app/sw.js | head -1)
MAJ=$(echo "$CUR" | sed 's/lions-den-v\([0-9]*\)-.*/\1/'); MINS=$(echo "$CUR" | sed 's/.*-\([0-9]*\)$/\1/'); MIN=$((10#$MINS))
LAST=$(echo "$RELS" | head -1 | awk '{print $2}'); LASTSHA=$(echo "$RELS" | head -1 | awk '{print $1}')
# 3a. this copy must contain the last release (stops a stale copy taking the app back to an older version)
if [ -n "$LAST" ]; then
  git merge-base --is-ancestor "$LASTSHA" HEAD || { echo "!! this copy doesn't contain the last release $LAST - it is older than the live app. Nothing pushed."; exit 1; }
  [ "v$MAJ.$MINS" = "$LAST" ] || { echo "!! this copy says v$MAJ.$MINS but the last release is $LAST - it may be an older copy of the app (or the version was edited by hand). Nothing pushed."; exit 1; }
fi
if [ ${#MINS} -lt 2 ] || [ "$MAJ" -lt 4 ]; then NMAJ=$((MAJ+1)); NMIN=1; else NMAJ=$MAJ; NMIN=$((MIN+1)); fi
# start a new major version with: VERSION=5.01 scripts/build.sh "..."
if [ -n "${VERSION:-}" ]; then NMAJ=${VERSION%%.*}; NMIN=$((10#${VERSION#*.})); fi
[ "$NMIN" -le 99 ] || { echo "!! build 99 reached - start the next major: VERSION=$((NMAJ+1)).01 scripts/build.sh \"...\""; exit 1; }
NMINS=$(printf %02d "$NMIN"); VER="v$NMAJ.$NMINS"; NEW="lions-den-v$NMAJ-$NMINS"
# 3b. the new number must be higher than every earlier release, read as a version and as a decimal (so no 3.2 / 3.20 clash)
python3 - "$VER" $(echo "$RELS" | awk '{print $2}') <<'PY' || { echo "!! $VER is not higher than every earlier version - nothing pushed"; exit 1; }
import sys
new=sys.argv[1][1:]; old=[t[1:] for t in sys.argv[2:]]
key=lambda v:tuple(int(x) for x in v.split('.'))
bad=[o for o in old if key(o)>=key(new) or float(o)>=float(new)]
if bad: print('   clashes with:',', '.join('v'+b for b in bad)); sys.exit(1)
PY
# 3c. revert guard: warn about big removals from the app since the last release; stop above the limit unless ALLOW_BIG_CHANGE=1
if [ -n "$LAST" ]; then
  DEL=$(git diff --numstat "$LASTSHA" -- app/index.html | awk '{print $2}'); DEL=${DEL:-0}
  GONE=$(comm -23 <(git show "$LASTSHA:app/index.html" | grep -o 'function [A-Za-z0-9_]*' | sort -u) <(grep -o 'function [A-Za-z0-9_]*' app/index.html | sort -u) | sed 's/function //' | tr '\n' ' ')
  NGONE=$(echo $GONE | wc -w)
  echo "since $LAST: $DEL lines removed from the app${GONE:+, functions gone: $GONE}"
  if { [ "$DEL" -gt 200 ] || [ "$NGONE" -gt 5 ]; } && [ -z "${ALLOW_BIG_CHANGE:-}" ]; then
    echo "!! big removal since $LAST - check this isn't an old copy. If it's meant, run again with ALLOW_BIG_CHANGE=1. Nothing pushed."; exit 1; fi
fi
sed -i "s/$CUR/$NEW/" app/sw.js
sed -i "s/^var APP_VERSION='[^']*',APP_BUILT='[^']*';/var APP_VERSION='$VER',APP_BUILT='$(date +'%-d %b %Y')';/" app/index.html
grep -q "APP_VERSION='$VER'" app/index.html || { echo "!! couldn't stamp the version in app/index.html"; exit 1; }
echo "version: $CUR -> $NEW ($VER)"

# 4. commit and push
TRAIL="Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
[ -n "${CLAUDE_SESSION:-}" ] && TRAIL="$TRAIL
Claude-Session: $CLAUDE_SESSION"
git add -A
git commit -q -m "$VER: $MSG

$TRAIL"
git push -q origin main
SHA=$(git rev-parse HEAD); T1=$(date +%s)
echo "== pushed $VER ($SHA) at $(date +%T) - my part $((T1-T0))s"

# 5. wait for the GitHub run for this commit
RID=""
for i in $(seq 1 20); do
  RID=$(gh run list -R $REPO --commit "$SHA" --json databaseId -q '.[0].databaseId' 2>/dev/null || true)
  [ -n "$RID" ] && break; sleep 3
done
[ -n "$RID" ] || { echo "!! no GitHub run found"; exit 1; }
ST=""
for i in $(seq 1 60); do
  ST=$(gh run view "$RID" -R $REPO --json status,conclusion -q '.status+" "+.conclusion')
  [[ $ST == completed* ]] && break; sleep 10
done
T2=$(date +%s)
echo "== GitHub run $RID: $ST - GitHub part $((T2-T1))s, total $((T2-T0))s"
gh run view "$RID" -R $REPO --log 2>/dev/null \
  | grep -E "positions as of|draw pictures|fixtures PDF|cup draws read|feed.json written|could not read" | sed 's/^.*Z //' | cut -c1-220 | head -12 || true
[[ $ST == "completed success" ]] || { echo "!! GitHub run did not succeed - check: gh run view $RID -R $REPO --log-failed"; exit 1; }
echo "== $VER live at https://the-lions-den.github.io"
