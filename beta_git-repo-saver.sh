#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIRRORS="$SCRIPT_DIR/mirrors"
DAY="$(date +%y-%m-%d)"

usage() {
  cat <<EOF
Usage:
  $(basename "$0") [options] [repo_url ...]

Options:
  -d DIR     Mirrors root (default: $MIRRORS)
  -f FILE    URL list (default: $SCRIPT_DIR/repos.txt if no URLs given)
  -j N       Parallel jobs (default: 1)
  -h         Help

Layout:
  $MIRRORS/$DAY/<owner>__<repo>.git
  $MIRRORS/index.html   (auto-generated, offline, searchable/sortable)
EOF
}

JOBS=1
LIST_FILE=""
while getopts ":d:f:j:h" opt; do
  case "$opt" in
    d) MIRRORS="$OPTARG" ;;
    f) LIST_FILE="$OPTARG" ;;
    j) JOBS="$OPTARG" ;;
    h) usage; exit 0 ;;
    \?) echo "Unknown option: -$OPTARG" >&2; exit 2 ;;
    :) echo "Option -$OPTARG needs an argument" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

declare -a URLS=()
if [[ -z "$LIST_FILE" && $# -eq 0 && -f "$SCRIPT_DIR/repos.txt" ]]; then
  LIST_FILE="$SCRIPT_DIR/repos.txt"
fi
if [[ -n "$LIST_FILE" ]]; then
  if [[ ! -f "$LIST_FILE" && -f "$SCRIPT_DIR/$LIST_FILE" ]]; then
    LIST_FILE="$SCRIPT_DIR/$LIST_FILE"
  fi
  [[ -f "$LIST_FILE" ]] || { echo "List not found: $LIST_FILE" >&2; exit 1; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    URLS+=("$line")
  done < "$LIST_FILE"
fi
for u in "$@"; do URLS+=("$u"); done
[[ ${#URLS[@]} -gt 0 ]] || { usage >&2; exit 2; }

declare -A SEEN=()
declare -a UNIQUE=()
for u in "${URLS[@]}"; do
  [[ -z "${SEEN[$u]:-}" ]] && { SEEN[$u]=1; UNIQUE+=("$u"); }
done
URLS=("${UNIQUE[@]}")

mkdir -p "$MIRRORS/$DAY"
MIRRORS="$(cd "$MIRRORS" && pwd)"
TARGET="$MIRRORS/$DAY"

command -v git >/dev/null || { echo "git is required" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required for index.html" >&2; exit 1; }

repo_dir_name() {
  local url="$1"
  url="${url%/}"; url="${url%.git}"
  local name owner
  name="$(basename "$url")"
  owner="$(basename "$(dirname "$url")")"
  if [[ -n "$owner" && "$owner" != "." && "$owner" != "/" && "$owner" != *:* ]]; then
    echo "${owner}__${name}.git"
  else
    echo "${name}.git"
  fi
}

prev_target() {
  local d newest=""
  for d in "$MIRRORS"/[0-9][0-9]-[0-9][0-9]-[0-9][0-9]; do
    [[ -d "$d" && "$d" != "$TARGET" ]] || continue
    [[ -z "$newest" || "$d" > "$newest" ]] && newest="$d"
  done
  [[ -n "$newest" ]] || return 1
  echo "$newest"
}

log() { printf '%s\n' "$*"; }

note_issue() {
  local url="$1" msg="$2" why="$3" line
  printf '%s\t%s\t%s\t%s\n' "$(date +%y-%m-%dT%H:%M:%S)" "$why" "$url" "${msg//$'\n'/ }" >> "$MIRRORS/issues.log"
  log "[NOTE]   $why: $url"
}

sync_one() {
  local url="$1" name dir src out rc
  name="$(repo_dir_name "$url")"
  dir="$TARGET/$name"

  if [[ -d "$dir" ]]; then
    log "[UPDATE] $url -> $DAY/$name"
    git -C "$dir" remote set-url origin "$url" >/dev/null 2>&1 || true
    if out="$(git -C "$dir" remote update --prune 2>&1)"; then
      log "[OK]     $name"
    else
      rc=$?
      note_issue "$url" "$out" "FETCH_FAIL($rc)"
      log "[KEEP]   $name (alter Stand behalten)"
    fi
    return 0
  fi

  if src="$(prev_target)" && [[ -d "$src/$name" ]]; then
    log "[LINK]   $url -> $DAY/$name (hardlinks from $(basename "$src"))"
    cp -al "$src/$name" "$dir"
    git -C "$dir" remote set-url origin "$url" >/dev/null 2>&1 || true
    if out="$(git -C "$dir" remote update --prune 2>&1)"; then
      log "[OK]     $name"
    else
      rc=$?
      note_issue "$url" "$out" "FETCH_FAIL($rc)"
      log "[KEEP]   $name (alter Stand behalten)"
    fi
    return 0
  fi

  log "[CLONE]  $url -> $DAY/$name"
  if out="$(git clone --mirror "$url" "$dir" 2>&1)"; then
    log "[OK]     $name"
  else
    rc=$?
    rm -rf "$dir"
    note_issue "$url" "$out" "CLONE_FAIL($rc)"
    log "[SKIP]   $name (fehlgeschlagen, Script läuft weiter)"
  fi
}

export -f sync_one repo_dir_name prev_target log note_issue
export MIRRORS TARGET DAY

fail=0
if [[ "$JOBS" -gt 1 ]]; then
  printf '%s\n' "${URLS[@]}" | xargs -I{} -P "$JOBS" bash -c 'sync_one "$@"' _ {} || fail=1
else
  for url in "${URLS[@]}"; do
    sync_one "$url" || { echo "[FAIL] $url" >&2; fail=1; }
  done
fi

python3 - "$MIRRORS" <<'PY'
import os, sys, json, subprocess, html, datetime

root = sys.argv[1]
ip = os.path.join(root, "issues.log")
issues = {}
if os.path.isfile(ip):
    with open(ip, encoding="utf-8", errors="replace") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 3:
                issues[parts[2]] = f"{parts[1]} @ {parts[0]}"

rows = []
known_urls = set()
for day in sorted((d for d in os.listdir(root) if len(d) == 8 and d.replace("-", "").isdigit()), reverse=True):
    p = os.path.join(root, day)
    if not os.path.isdir(p):
        continue
    for name in sorted(os.listdir(p)):
        d = os.path.join(p, name)
        if not (os.path.isdir(d) and name.endswith(".git")):
            continue
        size_total = size_own = files = 0
        for base, _, fs in os.walk(d):
            for f in fs:
                try:
                    st = os.stat(os.path.join(base, f), follow_symlinks=False)
                    size_total += st.st_size
                    files += 1
                    if st.st_nlink == 1:
                        size_own += st.st_size
                except OSError:
                    pass
        url = ""
        try:
            url = subprocess.check_output(["git", "-C", d, "remote", "get-url", "origin"], text=True, stderr=subprocess.DEVNULL).strip()
        except Exception:
            pass
        last = ""
        try:
            last = subprocess.check_output(["git", "-C", d, "log", "-1", "--format=%cI", "--all"], text=True, stderr=subprocess.DEVNULL).strip()
        except Exception:
            pass
        refs = branches = tags = 0
        try:
            out = subprocess.check_output(["git", "-C", d, "for-each-ref", "--format=%(refname)"], text=True, stderr=subprocess.DEVNULL).splitlines()
            branches = sum(1 for r in out if r.startswith("refs/heads/"))
            tags = sum(1 for r in out if r.startswith("refs/tags/"))
            refs = len(out)
        except Exception:
            pass
        mtime = os.path.getmtime(d)
        issue = issues.get(url, "")
        if url:
            known_urls.add(url)
        rows.append({
            "day": day, "repo": name[:-4], "path": f"{day}/{name}", "url": url,
            "issue": issue,
            "mtime": datetime.datetime.fromtimestamp(mtime).isoformat(timespec="seconds"),
            "last": last, "size": size_total, "own": size_own, "files": files,
            "refs": refs, "branches": branches, "tags": tags,
        })

for url, issue in sorted(issues.items(), key=lambda x: x[1], reverse=True):
    if url in known_urls:
        continue
    u = url.rstrip("/").removesuffix(".git")
    repo_name = u.rsplit("/", 1)[-1]
    owner = u.rsplit("/", 2)[-2] if "/" in u.rstrip("/") else ""
    rows.append({
        "day": issue.split("@")[-1].strip(), "repo": f"{owner}__{repo_name}" if owner else repo_name,
        "path": "", "url": url, "issue": issue, "mtime": "", "last": "",
        "size": 0, "own": 0, "files": 0, "refs": 0, "branches": 0, "tags": 0,
    })

data = json.dumps(rows, ensure_ascii=False)
out = os.path.join(root, "index.html")
with open(out, "w", encoding="utf-8") as f:
    f.write(f"""<!doctype html>
<html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Git Mirrors</title>
<style>
:root{{color-scheme:dark;--bg:#0d1117;--card:#161b22;--line:#30363d;--txt:#e6edf3;--mut:#8b949e;--acc:#58a6ff}}
*{{box-sizing:border-box}}body{{margin:0;background:var(--bg);color:var(--txt);font:14px/1.5 ui-sans-serif,system-ui,-apple-system,"Segoe UI",sans-serif}}
header{{padding:24px 28px;border-bottom:1px solid var(--line);background:var(--card)}}
h1{{margin:0 0 4px;font-size:22px}}header p{{margin:0;color:var(--mut)}}
.wrap{{padding:20px 28px;max-width:1400px;margin:auto}}
.tools{{display:flex;gap:10px;flex-wrap:wrap;margin-bottom:16px}}
input,select{{background:var(--card);border:1px solid var(--line);color:var(--txt);padding:8px 10px;border-radius:6px}}
input{{flex:1;min-width:220px}}
table{{width:100%;border-collapse:collapse;background:var(--card);border:1px solid var(--line);border-radius:8px;overflow:hidden}}
th,td{{padding:9px 12px;text-align:left;border-bottom:1px solid var(--line);white-space:nowrap}}
th{{color:var(--mut);font-weight:600;cursor:pointer;user-select:none;position:sticky;top:0;background:var(--card)}}
th:hover{{color:var(--acc)}}tr:hover td{{background:#1c2128}}
a{{color:var(--acc);text-decoration:none}}a:hover{{text-decoration:underline}}
.mut{{color:var(--mut)}}.badge{{font-size:11px;padding:2px 7px;border:1px solid var(--line);border-radius:20px;color:var(--mut)}}
.stats{{display:flex;gap:18px;flex-wrap:wrap;color:var(--mut);margin-bottom:14px}}
.stat b{{color:var(--txt)}}
</style></head><body>
<header><h1>Git Mirrors</h1><p>Lokale, tagesweise Spiegel &middot; generiert: {html.escape(datetime.datetime.now().isoformat(timespec="seconds"))}</p></header>
<div class="wrap">
<div class="stats"><div class="stat">Repos: <b id="n">0</b></div><div class="stat">Tage: <b id="days">0</b></div><div class="stat">Daten gesamt: <b id="size">0</b></div><div class="stat">Eigene Daten: <b id="own">0</b></div></div>
<div class="tools"><input id="q" placeholder="Suche Repo, URL, Datum..."><select id="day"><option value="">Alle Tage</option></select><select id="sort"><option value="day">Sort: Tag (neu)</option><option value="repo">Sort: Repo</option><option value="size">Sort: Größe</option><option value="mtime">Sort: Geändert</option></select></div>
<table><thead><tr><th data-k="day">Tag</th><th data-k="repo">Repo</th><th>Quelle</th><th>Status</th><th data-k="mtime">Geändert</th><th>Letzter Commit</th><th data-k="size">Größe</th><th>Eigen</th><th>Refs</th><th>Dateien</th></tr></thead><tbody id="tb"></tbody></table>
</div>
<script>
const DATA = {data};
const fmtB = n => n>=1e9?(n/1e9).toFixed(2)+" GB":n>=1e6?(n/1e6).toFixed(1)+" MB":n>=1e3?(n/1e3).toFixed(1)+" KB":n+" B";
const esc = s => String(s??"").replace(/[&<>"']/g,c=>({{"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}}[c]));
const days = [...new Set(DATA.map(r=>r.day))].sort().reverse();
document.getElementById("days").textContent = days.length;
const sel=document.getElementById("day"); days.forEach(d=>sel.insertAdjacentHTML("beforeend",`<option>${{d}}</option>`));
let sortKey="day", desc=true;
function render(){{
  const q=document.getElementById("q").value.toLowerCase().trim(), d=sel.value, s=document.getElementById("sort").value;
  let rows=DATA.filter(r=>(!d||r.day===d)&&(!q||[r.repo,r.url,r.day,r.path].join(" ").toLowerCase().includes(q)));
  rows.sort((a,b)=>{{let x=a[s],y=b[s];if(s==="size"||s==="mtime"){{x=s==="size"?a.size:Date.parse(a.mtime);y=s==="size"?b.size:Date.parse(b.mtime)}}return (x<y?-1:x>y?1:0)*(s==="day"?-1:1)}});
  document.getElementById("n").textContent=rows.length;
  document.getElementById("size").textContent=fmtB(rows.reduce((t,r)=>t+r.size,0));
  document.getElementById("own").textContent=fmtB(rows.reduce((t,r)=>t+r.own,0));
  document.getElementById("tb").innerHTML=rows.map(r=>`<tr>
    <td><span class="badge">${{esc(r.day)}}</span></td>
    <td>${{r.path?`<a href="${{esc(r.path)}}/">${{esc(r.repo)}}</a>`:esc(r.repo)}}</td>
    <td class="mut">${{r.url?`<a href="${{esc(r.url)}}" target="_blank" rel="noopener">${{esc(r.url.replace(/^https?:\\/\\//,""))}}</a>`:"-"}}</td>
    <td>${{r.issue?`<span class="badge" style="color:#f0883e;border-color:#f0883e" title="${{esc(r.issue)}}">FEHLER</span>`:`<span class="badge">OK</span>`}}</td>
    <td>${{esc(r.mtime.replace("T"," "))}}</td>
    <td class="mut">${{esc((r.last||"-").replace("T"," ").slice(0,19))}}</td>
    <td>${{fmtB(r.size)}}</td><td class="mut">${{fmtB(r.own)}}</td>
    <td>${{r.refs}} <span class="mut">(${{r.branches}}b/${{r.tags}}t)</span></td>
    <td class="mut">${{r.files}}</td></tr>`).join("")||`<tr><td colspan="10" class="mut">Keine Einträge</td></tr>`;
}}
["q","day","sort"].forEach(id=>document.getElementById(id).addEventListener("input",render));
document.querySelectorAll("th[data-k]").forEach(th=>th.addEventListener("click",()=>{{const k=th.dataset.k;document.getElementById("sort").value=k;render()}}));
render();
</script></body></html>""")
print(f"[INDEX] {out} ({len(rows)} Einträge)")
PY

echo
echo "Backup: $TARGET"
echo "Index:  $MIRRORS/index.html"
if command -v du >/dev/null 2>&1; then echo "Heute:  $(du -sh "$TARGET" | cut -f1)"; fi
exit "$fail"
