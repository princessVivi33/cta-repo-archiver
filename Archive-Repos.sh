#!/usr/bin/env bash
set -uo pipefail

VERSION="0.333"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR/RepoArchive"
MODE="dry"
GIT_BIN="git"
SZ_BIN=""
TOKEN=""
QUIET=0
ALLOW_PROMPT=0
DELAY=3
JITTER=4
MIN_FREE_GB=5
HOURLY_KEEP=24
DAILY_KEEP=14
WEEKLY_KEEP=8
MONTHLY_KEEP=6
MAX_RETRIES=3
LOW_SPEED_LIMIT=1000
LOW_SPEED_TIME=60
JOBS=1

usage() {
  cat <<EOF
Repo Archive v$VERSION — larp
Usage: $(basename "$0") [options]

Options:
  -m, --mode MODE          dry (default) | serious
  -r, --root DIR           Archive root (default: $ROOT)
      --git PATH           git binary
      --7z PATH            7z/7za/7zz binary
      --token TOKEN        GitHub API token
      --delay SEC          Delay between repos (default: $DELAY)
      --jitter SEC         Random extra delay 0..N (default: $JITTER)
      --min-free-gb GB     Minimum free space for snapshots (default: $MIN_FREE_GB)
      --hourly N           Hourly snapshots to keep (default: $HOURLY_KEEP)
      --daily N            Daily snapshots to keep (default: $DAILY_KEEP)
      --weekly N           Weekly snapshots to keep (default: $WEEKLY_KEEP)
      --monthly N          Monthly snapshots to keep (default: $MONTHLY_KEEP)
      --retries N          Network/ratelimit retries (default: $MAX_RETRIES)
      --allow-git-prompt   Allow interactive git credential prompts
      --quiet              Less console output
  -j, --jobs N             Parallel repos (default: 1)
  -h, --help               Help

Exit codes: 0 ok, 1 problems, 2 lock held, 3 setup error
EOF
}

die3() { echo "SETUP: $*" >&2; exit 3; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -m|--mode) MODE="$2"; shift 2 ;;
    -r|--root) ROOT="$2"; shift 2 ;;
    --git) GIT_BIN="$2"; shift 2 ;;
    --7z) SZ_BIN="$2"; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --delay) DELAY="$2"; shift 2 ;;
    --jitter) JITTER="$2"; shift 2 ;;
    --min-free-gb) MIN_FREE_GB="$2"; shift 2 ;;
    --hourly) HOURLY_KEEP="$2"; shift 2 ;;
    --daily) DAILY_KEEP="$2"; shift 2 ;;
    --weekly) WEEKLY_KEEP="$2"; shift 2 ;;
    --monthly) MONTHLY_KEEP="$2"; shift 2 ;;
    --retries) MAX_RETRIES="$2"; shift 2 ;;
    --allow-git-prompt) ALLOW_PROMPT=1; shift ;;
    --quiet) QUIET=1; shift ;;
    -j|--jobs) JOBS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 3 ;;
  esac
done

[[ "$MODE" == "dry" || "$MODE" == "serious" ]] || die3 "invalid mode: $MODE (nur dry|serious)"
command -v "$GIT_BIN" >/dev/null 2>&1 || die3 "git not found: $GIT_BIN"
GIT_BIN="$(command -v "$GIT_BIN")"

if [[ -z "$SZ_BIN" ]]; then
  for c in 7z 7za 7zz; do
    if command -v "$c" >/dev/null 2>&1; then SZ_BIN="$(command -v "$c")"; break; fi
  done
fi
if [[ "$MODE" == "serious" ]]; then
  [[ -n "$SZ_BIN" && -x "$SZ_BIN" ]] || die3 "7z not found (use --7z)"
fi

command -v python3 >/dev/null 2>&1 || die3 "python3 required"
command -v curl >/dev/null 2>&1 || die3 "curl required"
command -v flock >/dev/null 2>&1 || die3 "flock required"
[[ -n "$TOKEN" ]] || TOKEN="${GITHUB_TOKEN:-}"
if [[ -z "$TOKEN" && -f "$HOME/.config/gh/hosts.yml" ]]; then
  TOKEN="$(python3 - "$HOME/.config/gh/hosts.yml" <<'PY'
import sys
try:
    import yaml
    d=yaml.safe_load(open(sys.argv[1])) or {}
    t=d.get('github.com',{}).get('oauth_token','')
    if t: print(t); raise SystemExit
except Exception:
    pass
import re
s=open(sys.argv[1],encoding='utf-8',errors='replace').read()
m=re.search(r'(?m)^\s*oauth_token:\s*([^\s#]+)',s)
if m: print(m.group(1))
PY
)"
fi

mkdir -p "$ROOT" || die3 "cannot create root: $ROOT"
ROOT="$(cd "$ROOT" && pwd)"
mkdir -p "$ROOT/logs" "$ROOT/snapshots" "$ROOT/.state" || die3 "cannot create archive dirs"

exec 9>"$ROOT/lock.pid"
flock -n 9 || { echo "LOCK: another instance is running ($ROOT/lock.pid)" >&2; exit 2; }
echo $$ >&9

exec 8>"$ROOT/.state/counter.lock"
printf 'OK_COUNT=0\nSKIP_COUNT=0\nWARN_COUNT=0\nFAIL_COUNT=0\nPROBLEM=0\n' > "$ROOT/.state/counters"

TS="$(date +%Y%m%d-%H%M%S)"
LOG="$ROOT/logs/run-$TS.log"
: > "$LOG"

log() {
  local line
  line="$(date '+%F %T')  $*"
  printf '%s\n' "$line" >> "$LOG"
  [[ $QUIET -eq 1 ]] || printf '%s\n' "$line"
}

clean_text() {
  local s="${1//$'\r'/ }"
  s="${s//$'\n'/ }"
  s="${s//$'\t'/ }"
  printf '%s' "${s:0:500}"
}

escape_html() {
  python3 -c 'import html,sys; print(html.escape(sys.argv[1], quote=True))' "$1"
}

format_size() {
  python3 -c 'n=int(sys.argv[1]); print(f"{n/1e9:.2f} GB" if n>=1e9 else f"{n/1e6:.1f} MB" if n>=1e6 else f"{n/1e3:.1f} KB" if n>=1e3 else f"{n} B")' "${1:-0}"
}

HAD_PROBLEM=0
OK_COUNT=0
SKIP_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

csv_append() {
  local file="$1" header="$2" line="$3"
  flock 8
  [[ -f "$file" ]] || printf '%s\n' "$header" > "$file"
  printf '%s\n' "$line" >> "$file"
  flock -u 8
}

bump() {
  flock 8
  local k="$1" target
  case "$k" in
    OK) target=OK_COUNT;;
    SKIP) target=SKIP_COUNT;;
    WARN) target=WARN_COUNT;;
    FEHL) target=FAIL_COUNT;;
    *) target="";;
  esac
  if [[ -n "$target" ]]; then
    sed -i "s/^$target=[0-9]*$/$target=$(($(grep -m1 "^$target=" "$ROOT/.state/counters" | cut -d= -f2)+1))/" "$ROOT/.state/counters"
  fi
  [[ "$k" == "WARN" || "$k" == "FEHL" ]] && sed -i 's/^PROBLEM=0$/PROBLEM=1/' "$ROOT/.state/counters"
  flock -u 8
}

add_status() {
  csv_append "$ROOT/status-$(date +%Y-%m).csv" \
    'timestamp;mode;host;owner;repo;status;fingerprint;size_bytes;snapshot;detail' \
    "$(date -Iseconds);$MODE;$1;$2;$3;$4;$5;$6;$7;$(clean_text "$8")"
}

add_problem() {
  local level="$1" host="$2" owner="$3" repo="$4" detail="$5"
  local key="$level|$host|$owner|$repo|$(classify_error "$detail")"
  local day tkey
  day="$(date +%F)"
  tkey="$(printf '%s' "$key" | sha256sum | cut -d' ' -f1)"
  flock 8
  if grep -qF "$tkey" "$ROOT/.state/seen-$day" 2>/dev/null; then flock -u 8; return 0; fi
  printf '%s\n' "$tkey" >> "$ROOT/.state/seen-$day"
  flock -u 8
  bump "$level"
  csv_append "$ROOT/problems-$(date +%Y-%m).csv" \
    'timestamp;level;host;owner;repo;detail' \
    "$(date -Iseconds);$level;$host;$owner;$repo;$(clean_text "$detail")"
  log "[$level] $host/$owner/$repo: $(clean_text "$detail")"
}

parse_url() {
  local url="$1"
  if [[ "$url" == file://* ]]; then
    local p="${url#file://}" n
    n="$(basename "${p%/}")"; n="${n%.git}"
    echo "file|local|$n|$p"
    return
  fi
  if [[ "$url" =~ ^https?://([^/]+)/(.+)$ ]]; then
    local host="${BASH_REMATCH[1]}" path="${BASH_REMATCH[2]}"
    path="${path%/}"; path="${path%.git}"
    local owner="$(dirname "$path")" repo="$(basename "$path")"
    echo "$host|$owner|$repo|$url"
    return
  fi
  if [[ "$url" =~ ^[^/@]+@[^:]+:(.+)$ ]]; then
    local path="${BASH_REMATCH[1]%\.git}"
    echo "ssh|$(dirname "$path")|$(basename "$path")|$url"
    return
  fi
  echo "unknown|unknown|unknown|$url"
}

repo_dir_for() {
  local host="$1" owner="$2" repo="$3"
  local safe_host safe_owner safe_repo
  safe_host="$(printf '%s' "$host" | tr -cs 'A-Za-z0-9._-' '_')"
  safe_owner="$(printf '%s' "$owner" | tr -cs 'A-Za-z0-9._-' '_')"
  safe_repo="$(printf '%s' "$repo" | tr -cs 'A-Za-z0-9._-' '_')"
  echo "$ROOT/snapshots/$safe_host/$safe_owner/$safe_repo"
}

git_env() {
  if [[ $ALLOW_PROMPT -eq 1 ]]; then
    env -u GIT_TERMINAL_PROMPT -u GIT_ASKPASS GIT_CONFIG_COUNT=0 "$@"
  else
    env GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=echo GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= "$@"
  fi
}

classify_error() {
  local s="$(clean_text "$1")"
  if [[ "$s" =~ (451|dmca|takedown) ]]; then echo DMCA
  elif [[ "$s" =~ (rate[[:space:]]*limit|429|too[[:space:]]*many[[:space:]]*requests) ]]; then echo RateLimit
  elif [[ "$s" =~ (could[[:space:]]*not[[:space:]]*resolve|failed[[:space:]]*to[[:space:]]*connect|timed[[:space:]]*out|operation[[:space:]]*too[[:space:]]*slow|connection[[:space:]]*reset|connection[[:space:]]*refused) ]]; then echo Network
  elif [[ "$s" =~ (401|403|authentication[[:space:]]*failed|permission[[:space:]]*denied|could[[:space:]]*not[[:space:]]*read[[:space:]]*[Uu]sername) ]]; then echo Auth
  elif [[ "$s" =~ (404|not[[:space:]]*found|does[[:space:]]*not[[:space:]]*appear[[:space:]]*to[[:space:]]*be[[:space:]]*a[[:space:]]*git[[:space:]]*repository) ]]; then echo NotFound
  else echo Error; fi
}

sleep_backoff() {
  local attempt="$1"
  local s=$(( 2 ** attempt * 2 + RANDOM % 5 ))
  sleep "$s"
}

write_manifest() {
  local d="$1" name="$2" dir="$d/repo.git"
  local manifest="$d/$name.manifest.tsv"
  {
    printf 'KIND\tOID\tREF\tTYPE\tSUBJECT\tAUTHOR_DATE\n'
    git_env "$GIT_BIN" -C "$dir" for-each-ref --format='%(objectname) %(refname)' | LC_ALL=C sort | while read -r oid ref; do
      printf 'REF\t%s\t%s\t%s\t%s\t%s\n' "$oid" "$ref" "$(git_env "$GIT_BIN" -C "$dir" cat-file -t "$oid" 2>/dev/null || true)" "" ""
    done
    git_env "$GIT_BIN" -C "$dir" log --all --format='%H%x09%an%x09%aI%x09%s' 2>/dev/null | while IFS=$'\t' read -r oid author date subject; do
      printf 'COMMIT\t%s\t\tcommit\t%s\t%s\n' "$oid" "$(clean_text "$subject")" "$date"
    done
  } > "$manifest.tmp" && mv -f "$manifest.tmp" "$manifest"
  echo "$manifest"
}

delta_manifest() {
  local current="$1" previous="$2" out="$3"
  [[ -n "$previous" && -f "$previous" ]] || { : > "$out"; return; }
  python3 - "$previous" "$current" "$out" <<'PY'
import sys
def load(p):
    d={}
    with open(p,encoding='utf-8',errors='replace') as f:
        next(f,None)
        for line in f:
            parts=line.rstrip('\n').split('\t')
            if len(parts)>=6: d[(parts[0],parts[1])]=parts
    return d
old,new,out=load(sys.argv[1]),load(sys.argv[2]),sys.argv[3]
added=[v for k,v in new.items() if k not in old]
removed=[v for k,v in old.items() if k not in new]
with open(out,'w',encoding='utf-8') as f:
    f.write('KIND\tOID\tREF\tTYPE\tSUBJECT\tAUTHOR_DATE\n')
    for r in added: f.write('\t'.join(r[:1]+['+']+r[1:])+'\n')
    for r in removed: f.write('\t'.join(r[:1]+['-']+r[1:])+'\n')
print(len(added),len(removed))
PY
}

dedupe_packs() {
  local d="$1" store="$ROOT/.dedup/packs"
  mkdir -p "$store"
  local p h
  while IFS= read -r -d '' p; do
    h="$(sha256sum "$p" | cut -d' ' -f1)"
    if [[ ! -f "$store/$h" ]]; then
      cp -p "$p" "$store/$h.tmp" && mv -f "$store/$h.tmp" "$store/$h"
    fi
    if [[ "$p" != "$store/$h" ]] && ! cmp -s "$p" "$store/$h"; then
      ln -f "$store/$h" "$p" 2>/dev/null || true
    fi
  done < <(find "$d/repo.git/objects/pack" -maxdepth 1 -name '*.pack' -type f -print0 2>/dev/null)
}

get_fingerprint() {
  local dir="$1" head refs
  head="$(git_env "$GIT_BIN" -C "$dir" rev-parse HEAD 2>/dev/null || true)"
  refs="$(git_env "$GIT_BIN" -C "$dir" for-each-ref --format='%(objectname) %(refname)' 2>/dev/null | LC_ALL=C sort | tr '\n' '|')"
  printf 'HEAD %s\n%s' "$head" "$refs" | sha256sum | cut -d' ' -f1
}

free_gb() {
  df -PB1 "$ROOT" | awk 'NR==2{printf "%d", $4/1000000000}'
}

make_snapshot() {
  local dir="$1" parent="$2" name="$3" h="$4" o="$5" r="$6"
  local out="$dir/$name.7z" part="$dir/$name.7z.part"
  rm -f "$part"
  if (cd "$parent" && "$SZ_BIN" a -t7z -m0=lzma2 -mx=9 -bso0 -bsp0 "$part" "repo.git" >/dev/null 2>>"$LOG"); then
    mv -f "$part" "$out"
    echo "$out"
  else
    rm -f "$part"
    add_problem FEHL "$h" "$o" "$r" "7z snapshot failed ($name)"
    echo ""
  fi
}

history_last_fp() {
  local f="$1/snap-history.csv"
  [[ -f "$f" ]] || return 0
  tail -n 1 "$f" | cut -d';' -f2
}

history_append() {
  local d="$1" ts="$2" fp="$3" file="$4" size="$5" manifest="${6:-}" delta="${7:-}"
  csv_append "$d/snap-history.csv" 'timestamp;fingerprint;file;size_bytes;manifest;delta' "$ts;$fp;$file;$size;$(basename "$manifest");$(basename "$delta")"
}

snapshot_keep_one_per_bucket() {
  local d="$1" bucket="$2" keep="$3"
  python3 - "$d" "$bucket" "$keep" <<'PY'
import os,sys,time,datetime,re
d,bucket,keep=sys.argv[1],sys.argv[2],int(sys.argv[3])
rows=[]
for f in os.listdir(d):
    m=re.fullmatch(r'snap-(\d{8}-\d{6})\.7z',f)
    if not m: continue
    t=datetime.datetime.strptime(m.group(1),'%Y%m%d-%H%M%S')
    key={'h':t.strftime('%Y-%m-%d-%H'),'d':t.strftime('%Y-%m-%d'),'w':t.strftime('%G-W%V'),'m':t.strftime('%Y-%m')}[bucket]
    rows.append((key,t.timestamp(),f))
seen=set(); keepset=set()
for key,ts,f in sorted(rows,reverse=True):
    if key in seen: continue
    seen.add(key); keepset.add(f)
    if len(seen)>=keep: break
for key,ts,f in rows:
    if f not in keepset:
        try: os.remove(os.path.join(d,f)); print('removed',f)
        except OSError: pass
PY
}

invoke_retention() {
  local d="$1"
  snapshot_keep_one_per_bucket "$d" h "$HOURLY_KEEP" >> "$LOG" 2>&1
  snapshot_keep_one_per_bucket "$d" d "$DAILY_KEEP" >> "$LOG" 2>&1
  snapshot_keep_one_per_bucket "$d" w "$WEEKLY_KEEP" >> "$LOG" 2>&1
  snapshot_keep_one_per_bucket "$d" m "$MONTHLY_KEEP" >> "$LOG" 2>&1
}

invoke_releases() {
  local url="$1" d="$2" host="$3" owner="$4" repo="$5"
  [[ "$host" == "github.com" && -n "$TOKEN" ]] || return 0
  [[ "$MODE" == "serious" ]] || return 0
  local api="https://api.github.com/repos/$owner/$repo/releases?per_page=100"
  local tmp="$ROOT/.releases-$repo.json"
  if ! curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 \
       -H "Authorization: Bearer $TOKEN" -H 'Accept: application/vnd.github+json' \
       "$api" -o "$tmp" 2>>"$LOG"; then
    add_problem WARN "$host" "$owner" "$repo" "GitHub Releases API failed"
    rm -f "$tmp"
    return 0
  fi
  mkdir -p "$d/releases"
  local assets
  assets="$(jq -r '.[] | .assets[]? | .browser_download_url' "$tmp" 2>/dev/null || true)"
  while IFS= read -r a; do
    [[ -z "$a" ]] && continue
    local f="$d/releases/$(basename "$a")"
    curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 -H "Authorization: Bearer $TOKEN" "$a" -o "$f.part" 2>>"$LOG" && mv -f "$f.part" "$f" || rm -f "$f.part"
  done <<< "$assets"
  rm -f "$tmp"
  if compgen -G "$d/releases/*" >/dev/null; then
    (cd "$d" && "$SZ_BIN" a -t7z -m0=lzma2 -mx=9 -bso0 -bsp0 releases.7z releases >/dev/null 2>>"$LOG") || add_problem WARN "$host" "$owner" "$repo" "releases.7z failed"
  fi
}

archive_one() {
  local spec="$1"
  IFS='|' read -r host owner repo url <<< "$spec"
  local d mirror fp oldfp
  d="$(repo_dir_for "$host" "$owner" "$repo")"
  mirror="$d/repo.git"
  mkdir -p "$d"

  if [[ ! -d "$mirror/objects" ]]; then
    rm -rf "$mirror"
    local out rc
    if out="$(git_env "$GIT_BIN" clone --mirror "$url" "$mirror" 2>&1)"; then
      log "[CLONE] $url"
    else
      rc=$?
      rm -rf "$mirror"
      add_problem FEHL "$host" "$owner" "$repo" "$(classify_error "$out") clone: $(clean_text "$out")"
      return 0
    fi
  fi

  local attempt=0 ok=0 out cls
  while [[ $attempt -le $MAX_RETRIES ]]; do
    git_env "$GIT_BIN" -C "$mirror" remote set-url origin "$url" >/dev/null 2>&1 || true
    if out="$(git_env "$GIT_BIN" -c http.lowSpeedLimit=$LOW_SPEED_LIMIT -c http.lowSpeedTime=$LOW_SPEED_TIME -C "$mirror" fetch --prune --tags origin 2>&1)"; then
      ok=1; break
    fi
    cls="$(classify_error "$out")"
    attempt=$((attempt+1))
    if [[ "$cls" == "Network" || "$cls" == "RateLimit" ]] && [[ $attempt -le $MAX_RETRIES ]]; then
      log "[RETRY $attempt/$MAX_RETRIES $cls] $url"
      sleep_backoff "$attempt"
    else
      add_problem FEHL "$host" "$owner" "$repo" "$cls fetch: $(clean_text "$out")"
      break
    fi
  done

  fp="$(get_fingerprint "$mirror")"
  oldfp="$(history_last_fp "$d")"
  local snap="" size=0 status="OK" name manifest delta="" delta_added=0 delta_removed=0
  name="snap-$(date +%Y%m%d-%H%M%S)"
  manifest="$(write_manifest "$d" "$name")"

  if [[ $MODE == "serious" && $ok -eq 1 && "$fp" != "$oldfp" ]]; then
    if [[ "$(free_gb)" -lt "$MIN_FREE_GB" ]]; then
      add_problem WARN "$host" "$owner" "$repo" "low disk space; snapshot skipped"
      status="WARN"
    else
      git_env "$GIT_BIN" -C "$mirror" gc --auto >/dev/null 2>&1 || true
      dedupe_packs "$d" >> "$LOG" 2>&1 || true
      local prev_manifest
      prev_manifest="$(find "$d" -maxdepth 1 -name 'snap-*.manifest.tsv' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)"
      delta="$d/$name.delta.tsv"
      delta_manifest "$manifest" "$prev_manifest" "$delta" >/dev/null 2>&1 || true
      snap="$(make_snapshot "$d" "$d" "$name" "$host" "$owner" "$repo")"
      if [[ -n "$snap" ]] && "$SZ_BIN" t "$snap" >/dev/null 2>>"$LOG"; then
        size="$(stat -c %s "$snap")"
        history_append "$d" "$(date -Iseconds)" "$fp" "$(basename "$snap")" "$size" "$manifest" "$delta"
        invoke_retention "$d"
      else
        status="FEHL"
        add_problem FEHL "$host" "$owner" "$repo" "snapshot integrity check failed"
      fi
    fi
  elif [[ "$fp" == "$oldfp" && -n "$oldfp" ]]; then
    status="SKIP"
  fi

  bump "$status"

  if [[ "$MODE" == "serious" ]]; then invoke_releases "$url" "$d" "$host" "$owner" "$repo"; fi
  add_status "$host" "$owner" "$repo" "$status" "$fp" "$size" "$(basename "$snap")" "$(clean_text "$out")"
      log "[$status] $url"
}

read_repos() {
  local file="$1"
  local line spec parsed n=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    parsed="$(parse_url "${line%%|*}")"
    [[ "$(cut -d'|' -f1 <<< "$parsed")" == "unknown" ]] && { add_problem WARN unknown unknown unknown "bad URL: $line"; continue; }
    echo "$parsed"
    n=$((n+1))
  done < "$file"
  echo "$n" > "$ROOT/.repo-count"
}

generate_html() {
  python3 - "$ROOT" "0.333" <<'PY'
import os,sys,json,html,datetime,csv
root,version=sys.argv[1],sys.argv[2]
rows=[]
for fn in sorted([f for f in os.listdir(root) if f.startswith('status-') and f.endswith('.csv')]):
    with open(os.path.join(root,fn),encoding='utf-8',errors='replace') as f:
        for r in csv.DictReader(f,delimiter=';'):
            if r: rows.append(r)
rows=rows[-200:]
probs=[]
for fn in sorted([f for f in os.listdir(root) if f.startswith('problems-') and f.endswith('.csv')]):
    with open(os.path.join(root,fn),encoding='utf-8',errors='replace') as f:
        for r in csv.DictReader(f,delimiter=';'):
            if r: probs.append(r)
probs=probs[-200:]
e=html.escape
trs=''.join('<tr>'+''.join(f'<td>{e(r.get(k,""))}</td>' for k in ('timestamp','host','owner','repo','status','fingerprint','size_bytes','snapshot','detail'))+'</tr>' for r in rows)
prs=''.join('<tr>'+''.join(f'<td>{e(r.get(k,""))}</td>' for k in ('timestamp','level','host','owner','repo','detail'))+'</tr>' for r in probs)
style='''body{background:#080b12;color:#d7e7f5;font:14px/1.45 ui-monospace,SFMono-Regular,Menlo,monospace;margin:0}
body:before{content:"";position:fixed;inset:0;pointer-events:none;background:repeating-linear-gradient(0deg,rgba(69,212,255,.03) 0 1px,transparent 1px 4px);z-index:99}
header{padding:22px 26px;background:linear-gradient(110deg,#0a1622,#0d2430 55%,#120d22);border-bottom:1px solid #2de2e6aa;box-shadow:0 0 30px #2de2e622}
h1{margin:0;font-size:23px;letter-spacing:.06em;text-shadow:0 0 14px #2de2e688}
h1 span{color:#2de2e6}.ver{color:#ff3cf8}.mut{color:#7c96ab}
.wrap{padding:20px 26px;max-width:1600px;margin:auto}
table{width:100%;border-collapse:collapse;background:#0b1420dd;border:1px solid #1e3a4d;margin-bottom:24px;box-shadow:0 0 18px #00d4ff11}
th,td{text-align:left;padding:8px 10px;border-bottom:1px solid #163043;white-space:nowrap}
th{color:#6fe9ff;position:sticky;top:0;background:#0b1420;letter-spacing:.04em}
tr:hover td{background:#11283b}.ok{color:#40ff9a}.skip{color:#66c8ff}.warn{color:#ffb347}.fehl{color:#ff5277}
input{padding:8px 10px;background:#0b1420;color:#d7e7f5;border:1px solid #2de2e666;border-radius:4px;width:340px;margin-bottom:12px;box-shadow:0 0 10px #2de2e622}
.chip{display:inline-block;padding:1px 7px;border:1px solid #2de2e655;border-radius:20px;color:#2de2e6;margin-right:6px}
.add{color:#40ff9a}.rem{color:#ff5277}.delta{font-size:12px}'''
def badge(s):
    c = {'OK':'ok','SKIP':'skip','WARN':'warn','FEHL':'fehl'}.get(s,'')
    return f'<span class="{c}">{e(s)}</span>'
def link_file(name):
    if not name: return '-'
    snap=name.rsplit('.',1)[0]
    host=r.get('host',''); owner=r.get('owner',''); repo=r.get('repo','')
    from urllib.parse import quote
    href='snapshots/'+'/'.join(quote(x,safe='') for x in (host,owner,repo,name))
    return f'<a href="{href}">{e(name)}</a>'
def delta_cell(r):
    snap=r.get('snapshot','')
    if not snap: return '<span class="mut">-</span>'
    stem=snap.rsplit('.',1)[0]
    host=r.get('host',''); owner=r.get('owner',''); repo=r.get('repo','')
    d=os.path.join(root,'snapshots',host,owner,repo,stem+'.delta.tsv')
    if not os.path.isfile(d): return '<span class="mut">kein Delta</span>'
    lines=open(d,encoding='utf-8',errors='replace').read().splitlines()[1:]
    adds=sum(1 for l in lines if '\t+\t' in l or '\t+REF\t' in l)
    rems=sum(1 for l in lines if '\t-\t' in l or '\t-REF\t' in l)
    samples=[]
    for l in lines:
        if '\t+\t' in l:
            parts=l.split('\t')
            samples.append(parts[4] if len(parts)>4 else parts[1])
        if len(samples)>=3: break
    txt=' '.join(samples)
    return f'<span class="delta"><span class="add">+{adds}</span> <span class="rem">-{rems}</span> {e(txt[:100])}</span>'
rows_html=''
for r in rows:
    rows_html+='<tr>'+f'<td class="mut">{e(r.get("timestamp",""))}</td><td>{e(r.get("host",""))}</td><td>{e(r.get("owner",""))}</td><td>{e(r.get("repo",""))}</td><td>{badge(r.get("status",""))}</td><td class="mut">{e(r.get("fingerprint",""))[:16]}</td><td>{e(r.get("size_bytes",""))}</td><td>{link_file(r.get("snapshot",""))}</td><td>{delta_cell(r)}</td><td class="mut">{e(r.get("detail",""))[:160]}</td>'+'</tr>'
with open(os.path.join(root,'index.html'),'w',encoding='utf-8') as f:
    f.write(f'''<!doctype html><html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Repo Archive v{version} — larp</title><style>{style}</style></head><body><header><h1><span>REPO//ARCHIVE</span> <span class="ver">v{version}</span></h1><p class="mut">larp &middot; {e(datetime.datetime.now().isoformat(timespec="seconds"))} &middot; {len(rows)} Status &middot; {len(probs)} Probleme</p></header><div class="wrap"><input id="q" placeholder="Suche: Repo, Host, Commit, Fehler..."><div class="chip">mirror theme</div><div class="chip">delta-highlights</div><div class="chip">v{version}</div><h2>Status &amp; Highlights</h2><table><thead><tr><th>Zeit</th><th>Host</th><th>Owner</th><th>Repo</th><th>Status</th><th>Fingerprint</th><th>Bytes</th><th>Snapshot</th><th>Delta/Commits</th><th>Detail</th></tr></thead><tbody id="s">{rows_html}</tbody></table><h2>Probleme</h2><table><thead><tr><th>Zeit</th><th>Level</th><th>Host</th><th>Owner</th><th>Repo</th><th>Detail</th></tr></thead><tbody id="p">{prs}</tbody></table></div><script>const q=document.getElementById("q");q.addEventListener("input",()=>{{const v=q.value.toLowerCase();document.querySelectorAll("#s tr,#p tr").forEach(r=>r.style.display=r.textContent.toLowerCase().includes(v)?"":"none")}})</script></body></html>''')
PY
}

run_pipeline() {
  local list="$1" count spec
  mapfile -t SPECS < <(read_repos "$list")
  count="${#SPECS[@]}"
  log "Repo Archive v$VERSION (larp) — Repos: $count (mode=$MODE, jobs=$JOBS)"
  if [[ $JOBS -gt 1 ]]; then
    export -f archive_one parse_url repo_dir_for git_env classify_error sleep_backoff get_fingerprint free_gb make_snapshot history_last_fp history_append snapshot_keep_one_per_bucket invoke_retention invoke_releases log clean_text escape_html format_size csv_append bump add_status add_problem
    export ROOT LOG MODE GIT_BIN SZ_BIN TOKEN ALLOW_PROMPT MAX_RETRIES LOW_SPEED_LIMIT LOW_SPEED_TIME MIN_FREE_GB HOURLY_KEEP DAILY_KEEP WEEKLY_KEEP MONTHLY_KEEP QUIET HAD_PROBLEM OK_COUNT SKIP_COUNT WARN_COUNT FAIL_COUNT
    printf '%s\n' "${SPECS[@]}" | xargs -d '\n' -I{} -P "$JOBS" bash -c 'archive_one "$1"' _ {} 2>>"$LOG"
  else
    local i=0
    for spec in "${SPECS[@]}"; do
      archive_one "$spec"
      i=$((i+1))
      if [[ $i -lt $count && $DELAY -gt 0 ]]; then
        sleep $((DELAY + RANDOM % (JITTER+1)))
      fi
    done
  fi
  generate_html
  . "$ROOT/.state/counters"
  log "Fertig: OK=$OK_COUNT SKIP=$SKIP_COUNT WARN=$WARN_COUNT FEHL=$FAIL_COUNT PROBLEM=$PROBLEM"
  [[ "$PROBLEM" -eq 1 ]] && HAD_PROBLEM=1
}

EMBEDDED_REPOS='# === Gitea git.gtahub.st - DMCA-critical, archived first ===
https://git.gtahub.st/TrustNo1/Darner
https://git.gtahub.st/ByBogdy/victory-bogdy
https://git.gtahub.st/larp-more-better/larp-more-better
https://git.gtahub.st/MrEikka/jaxe
https://git.gtahub.st/zslayerhq/ZSlayerHQ-ALFRED
https://git.gtahub.st/recklessfish/CNF-Larp

# === git.gtahub.st/github/* ===
https://git.gtahub.st/github/trustno1-coder--VIctory-NVIDIA
https://git.gtahub.st/github/codec-d--cool_fox
https://git.gtahub.st/github/Belobug--VIctory-Belobug-AMD
https://git.gtahub.st/github/readmet3xt-lab--foxhound
https://git.gtahub.st/github/TaynanGT--Vice-Tay
https://git.gtahub.st/github/ReTerryDavis--ReVIctory
https://git.gtahub.st/github/avatarmanz--VIctory-7900XTX
https://git.gtahub.st/github/fxceless--blackbebec
https://git.gtahub.st/github/SandBar-developer--VIctory-SandBar
https://git.gtahub.st/github/lepotane--VIctory-leonida
https://git.gtahub.st/github/VGLALALA--ReVictory-RDNA3
https://git.gtahub.st/github/tshadofr--Leila

# === GitHub ===
https://github.com/iceboerg00/larp-amd
https://github.com/skuza-oss/vodka
https://github.com/VGLALALA/vodka-rdna
https://github.com/VGLALALA/ReVictory-RDNA3
https://github.com/recompdev/tequila
https://github.com/ka1qux/clancy-larp
https://github.com/shadder6/SHADDER
https://github.com/ByBogdy/victory-bogdy
https://github.com/ReTerryDavis/ReVIctory
https://github.com/MahanYTT/VIctory-MA
https://github.com/larpxiaohu/victory-xiaohu
https://github.com/gamingwithhomie/larp
https://github.com/0Arbor0/Arbor-mix
https://github.com/larpcity/larp
https://github.com/monte-alt/vesper
https://github.com/dazacode/vilauncher
https://github.com/motherforge/mothercore
https://github.com/tshadofr/Leila

# === Other hosts ===
https://git.larpcity.xyz/larpcity/larpcity-neo
https://git.larpcity.xyz/larpcity/larp
https://oceanport.site/SpaYco/OceanDrive

# TODO: Gimzzy V4.8 - owner missing, add URL and uncomment
# https://git.gtahub.st/OWNER/Gimzzy'

LIST="$ROOT/repos.txt"
if [[ ! -f "$LIST" ]]; then
  printf '%s\n' "$EMBEDDED_REPOS" > "$LIST"
  log "repos.txt neu erzeugt - bitte TODOs/Kommentare pruefen"
  exit 3
fi

run_pipeline "$LIST"
exit "$HAD_PROBLEM"
