#!/bin/sh
# Placement self-test on this Mac's real folders (read-only), compared with the last saved run.
# Fails if precision drops by more than 0.02. Numbers stay on this Mac (they come from personal folders).
#   scripts/eval.sh          compare
#   scripts/eval.sh --save   compare, then make this run the new baseline
set -e
cd "$(dirname "$0")/.."
scripts/swift.sh build -c release >/dev/null
HOME_DIR="${NEATLY_HOME:-$HOME/Library/Application Support/Neatly}"
BASE="$HOME_DIR/eval-baseline.json"
OUT="$(mktemp)"
.build/release/neatly eval --per_folder 6 --limit 400 > "$OUT" 2>/dev/null
python3 - "$OUT" "$BASE" "$1" <<'PY'
import json, sys, shutil, os
out, base, flag = sys.argv[1], sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else ""
r = json.load(open(out))
line = f"precision {r['precision']:.3f}  right {r['right']}/{r['files']}  wrong {r['wrong']}  abstain {r['abstain']}"
if os.path.exists(base):
    b = json.load(open(base))
    d = r['precision'] - b['precision']
    print(f"eval: {line}  (baseline {b['precision']:.3f}, {d:+.3f})")
    failed = d < -0.02
else:
    print(f"eval: {line}  (no baseline yet)"); failed = False
if flag == "--save": shutil.copy(out, base); print("eval: saved as baseline")
for c in r['mistakes'][:8]: print(f"  wrong: {c['file'][-40:]}  want {c['expected'][-28:]}  got {c['got'][-28:]}")
sys.exit(1 if failed else 0)
PY
