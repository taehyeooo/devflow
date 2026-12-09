#!/usr/bin/env bash
# 단일 서버(JAR + systemd) 배포를 한 번에: 빌드 → 진행 중 작업 확인 → 전송 → 해시 비교 → 백업 → 교체 → 재시작
# → UP 대기 → 배포 후 확인 → 기록. 트루바에서 손으로 20번 넘게 반복하던 순서를 그대로 옮겼다.
#   사용: deploy.sh [--dry-run] [--skip-build] [--checks-only]
#   --checks-only: 배포 없이 배포 후 확인만 다시 돌리고 기록한다
# "files"(선택): jar와 같이 쓰는 파일 묶음도 같은 배포 안에서 올린다 — git이 추적하는 파일만, 해시 대조·바뀐 파일만 백업·되돌리기까지.
# (트루바에서 jar만 올라가고 서버의 파이썬 분석 스크립트가 예전 버전으로 남았던 일 때문에 추가)
# 설정: ~/.config/devflow/<레포>.json 의 "deploy" (examples/config.example.json 참고)
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DIR/config.sh"
DRY=0; SKIP_BUILD=0; CHECKS_ONLY=0
for a in "$@"; do case "$a" in --dry-run) DRY=1 ;; --skip-build) SKIP_BUILD=1 ;; --checks-only) CHECKS_ONLY=1 ;; esac; done

conf=$(devflow_config)
# 처음 찾은 설정을 고정한다 — 앱 폴더로 cd한 뒤에 다시 찾으면 다른 레포의 설정을 보게 된다(첫 실사용에서 발견).
export DEVFLOW_CONFIG="$conf"
[ -f "$conf" ] && jq -e '.deploy' "$conf" >/dev/null || { echo "배포 설정이 없습니다: $conf 의 \"deploy\"" >&2; exit 1; }
d() { cfg ".deploy.$1" "${2:-}"; }
HOST=$(d host); KEY=$(expand "$(d sshKey)"); REMOTE=$(d remotePath); OWNER=$(d owner root); SERVICE=$(d service)
ARTIFACT=$(d artifact); BUILD=$(d build); HEALTH=$(d healthUrl); TIMEOUT=$(d healthTimeoutSec 240)
PRE=$(d preCheck); LOG=$(expand "$(d log "$HOME/.config/devflow/deploys.log")")
SSH=(ssh -i "$KEY" -o BatchMode=yes "$HOST")

step() { printf '\n[%s] %s\n' "$(date +%T)" "$*"; }
# 단계별 시간(초) — 어디에 시간이 드는지 기록해 회고·개선에 쓴다
declare -a TIMES=(); mark=$(date +%s)
lap() { local now; now=$(date +%s); TIMES+=("$1=$(( now - mark ))"); mark=$now; }
start=$(date +%s)
COMMIT=$(git rev-parse --short HEAD); SUBJECT=$(git log -1 --format=%s)
STAMP=$(date +%Y%m%d-%H%M%S); BACKUP="$REMOTE.bak-$STAMP"

step "배포 대상: $COMMIT $SUBJECT → $HOST:$REMOTE (서비스 $SERVICE)"
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "추적 중인 파일에 커밋하지 않은 변경이 있습니다 — 커밋된 코드만 배포합니다." >&2; exit 1
fi

# ---------- 같이 올릴 파일(files) ----------
# 묶음 i 마다 $WORK/b<i>/ 에 local("해시<TAB>이름"), remote(서버 지금 해시), changed(바뀔 이름) 을 둔다.
NB=$(jq '.deploy.files // [] | length' "$conf")
q() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }  # 원격 셸용 작은따옴표 감싸기(공백·한글 경로)
FILES_TOTAL=0; FILES_SUMMARY=""
if [ "$NB" -gt 0 ]; then
  WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
  TOP=$(git rev-parse --show-toplevel)
  declare -a B_SRC=() B_INC=() B_REM=() B_N=()
  bf() { jq -r --argjson i "$1" ".deploy.files[\$i].$2 // empty" "$conf"; }
  nofiles() { echo "files[$1] 설정 오류: $2" >&2; exit 1; }
  i=0
  while [ "$i" -lt "$NB" ]; do
    src=$(bf "$i" src); src=${src%/}; inc=$(bf "$i" include); inc=${inc:-*}; rdir=$(bf "$i" remote); rdir=${rdir%/}
    case "$src" in ""|/*) nofiles "$i" "src는 레포 안의 상대 경로여야 합니다: '$src'" ;; esac
    case "/$src/" in */../*) nofiles "$i" "src에 '..'을 쓸 수 없습니다: $src" ;; esac
    case "$rdir" in /*) ;; *) nofiles "$i" "remote는 /로 시작하는 절대 경로여야 합니다: '$rdir'" ;; esac
    case "$rdir/" in */../*) nofiles "$i" "remote에 '..'을 쓸 수 없습니다: $rdir" ;; esac
    case "$inc" in */*) nofiles "$i" "include는 폴더 바로 아래 파일 글롭입니다(/ 없이): $inc" ;; esac
    mkdir -p "$WORK/b$i"; : > "$WORK/b$i/local"
    # git이 추적하는 파일만(추적 안 된 파일·__pycache__ 제외), 그 폴더 바로 아래만(하위 폴더 제외)
    while IFS= read -r -d '' p; do
      n=${p#"$src"/}
      case "$n" in */*|*$'\n'*|*$'\t'*) continue ;; esac
      # shellcheck disable=SC2053  # include는 글롭으로 맞춘다
      [[ $n == $inc ]] || continue
      [ -f "$TOP/$p" ] && [ ! -L "$TOP/$p" ] || continue
      printf '%s\t%s\n' "$(shasum -a 256 < "$TOP/$p" | cut -c1-64)" "$n" >> "$WORK/b$i/local"
    done < <(git -C "$TOP" ls-files -z -- ":(literal)$src")
    B_SRC[i]=$src; B_INC[i]=$inc; B_REM[i]=$rdir; B_N[i]=$(wc -l < "$WORK/b$i/local" | tr -d ' ')
    [ "${B_N[i]}" -gt 0 ] || nofiles "$i" "$src/$inc 에 git이 추적하는 파일이 없습니다"
    FILES_TOTAL=$(( FILES_TOTAL + B_N[i] ))
    i=$(( i + 1 ))
  done
fi
label() { echo "${B_SRC[$1]}/${B_INC[$1]} → ${B_REM[$1]}"; }
# 서버 폴더 바로 아래 파일의 해시 → "해시<TAB>이름". 폴더가 없으면 빈 출력(첫 배포),
# 확인할 수 없으면 2(기존 파일을 '새 파일'로 보고 백업 없이 덮어쓰면 안 되니까), ssh 실패면 1.
# 존재·목록·해시는 교체와 같은 sudo 로 본다 — ssh 사용자가 상위 폴더를 못 지나가면 [ -e ] 가 거짓이 되어
# 첫 배포로 판정했다. sudo 를 못 쓰거나, 폴더가 아닌 것이 있거나, 읽지 못하면 2.
remote_hashes() {
  local out line rc d; d=$(q "$1")
  out=$("${SSH[@]}" "sudo -n true || exit 3; if sudo -n test -d $d; then :; elif sudo -n test -e $d || sudo -n test -L $d; then exit 3; else exit 0; fi
sudo -n sh -c 'cd \"\$1\" && find . -maxdepth 1 -type f -exec sha256sum {} +' _ $d || exit 3") || {
    rc=$?; [ "$rc" = 3 ] && return 2; return 1; }
  [ -n "$out" ] || return 0
  while IFS= read -r line; do
    case "$line" in \\*) continue ;; esac   # 이름에 특수 문자가 있어 escape된 줄은 건너뜀
    printf '%s\t%s\n' "${line%%  *}" "${line#*  ./}"
  done <<< "$out"
}
# 로컬과 서버 해시가 다른(서버에 없는 것 포함) 이름: $1 서버 $2 로컬
# (첫 파일이 비어 있으면 NR==FNR 이 둘째 파일에서도 참이 되므로 FILENAME 으로 가른다 — 서버 폴더가 없는 첫 배포)
diff_names() { awk -F'\t' 'FILENAME==ARGV[1]{r[$2]=$1;next} r[$2]!=$1{print $2}' "$1" "$2"; }
# 서버에만 있는(include에 맞는) 이름: $1 묶음 번호
server_only() {
  local n
  awk -F'\t' 'FILENAME==ARGV[1]{l[$2]=1;next} !($2 in l){print $2}' "$WORK/b$1/local" "$WORK/b$1/remote" | while IFS= read -r n; do
    # if 로 쓴다: 마지막 줄이 include 에 안 맞을 때 `[[ ]] && echo` 가 1을 돌려주면 set -e·pipefail 로
    # 호출한 곳(only=$(...))에서 메시지 없이 끝난다(첫 배포가 남긴 *.bak-STAMP 때문에 두 번째 배포부터 멈췄다)
    # shellcheck disable=SC2053
    if [[ $n == ${B_INC[$1]} ]]; then echo "$n"; fi
  done
}
join_lines() { paste -sd, - | sed 's/,/, /g'; }

if [ "$DRY" = 1 ]; then
  echo "(dry-run) 빌드: ${BUILD:-없음} / 산출물: $ARTIFACT / 백업: $BACKUP / 헬스: $HEALTH"
  echo "(dry-run) 사전 확인: ${PRE:-없음} / 확인 항목: $(jq -r '[.deploy.checks[]?.name] | join(", ")' "$conf")"
  SSH=(ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=10 "$HOST")
  i=0
  while [ "$i" -lt "$NB" ]; do
    rc=0; remote_hashes "${B_REM[i]}" > "$WORK/b$i/remote" 2>/dev/null || rc=$?
    if [ "$rc" = 0 ]; then
      diff_names "$WORK/b$i/remote" "$WORK/b$i/local" > "$WORK/b$i/changed"
      echo "(dry-run) 같이 올릴 파일 [$(label "$i")]: 올릴 파일 ${B_N[i]}개, 서버와 내용이 다른 파일 $(wc -l < "$WORK/b$i/changed" | tr -d ' ')개"
      while IFS= read -r n; do
        if cut -f2 "$WORK/b$i/remote" | grep -qxF -- "$n"; then echo "    - $n (내용 다름)"; else echo "    - $n (새 파일)"; fi
      done < "$WORK/b$i/changed"
      only=$(server_only "$i" | join_lines)
      [ -z "$only" ] || echo "    · 서버에만 있음(지우지 않음): $only"
    elif [ "$rc" = 2 ]; then
      echo "(dry-run) 같이 올릴 파일 [$(label "$i")]: 올릴 파일 ${B_N[i]}개 (서버 폴더에 들어갈 수 없어 비교는 건너뜀 — 권한을 고치기 전에는 실제 배포가 멈춥니다)"
    else
      echo "(dry-run) 같이 올릴 파일 [$(label "$i")]: 올릴 파일 ${B_N[i]}개 (서버에 연결하지 못해 비교는 건너뜀)"
    fi
    i=$(( i + 1 ))
  done
  exit 0
fi

# 배포 후 확인: 확인 명령이 반복문의 입력을 먹지 않게 </dev/null, "0건"이면 grep이 1로 끝나도 멈추지 않게 || true
# (첫 실제 배포에서 세션 쿠키 확인(grep -c → 0, 종료 코드 1)에서 스크립트가 멈춰 기록이 안 남았다)
add_result() {  # $1 이름 $2 실제 $3 기대
  local name=$1 got=$2 expect=$3 r
  if [ "$got" = "$expect" ]; then echo " ✓ $name ($got)"; results+=("$name=ok"); r="정상($got)"; else echo " ✗ $name (기대 $expect, 실제 $got)"; results+=("$name=FAIL($got)"); failed=1; r="실패(기대 $expect, 실제 $got)"; fi
  CHECK_ROWS=$(jq -c --arg n "$name" --arg r "$r" '. + [[$n,$r]]' <<< "$CHECK_ROWS")
}
run_checks() {
  results=(); failed=0; CHECK_ROWS="[]"
  while IFS=$'\t' read -r name command expect; do
    [ -z "$name" ] && continue
    got=$(bash -c "$command" </dev/null 2>/dev/null | tr -d '[:space:]' || true)
    add_result "$name" "$got" "$expect"
  done < <(jq -r '.deploy.checks[]? | [.name, .cmd, .expect] | @tsv' "$conf")
  # 자동 항목: 같이 올린 파일의 서버 해시를 다시 읽어 로컬과 같은지(맞은 개수/전체)
  if [ "$NB" -gt 0 ]; then
    local i=0 same=0 got
    while [ "$i" -lt "$NB" ]; do
      if remote_hashes "${B_REM[i]}" > "$WORK/b$i/after" 2>/dev/null; then
        same=$(( same + B_N[i] - $(diff_names "$WORK/b$i/after" "$WORK/b$i/local" | wc -l) ))
      fi
      i=$(( i + 1 ))
    done
    add_result "같이 올린 파일 해시 일치(${FILES_TOTAL}개)" "$same/$FILES_TOTAL" "$FILES_TOTAL/$FILES_TOTAL"
  fi
}
write_log() {  # $1 종류(deploy|checks) $2 UP까지 초 $3 전체 초
  mkdir -p "$(dirname "$LOG")"
  jq -nc --arg at "$(date '+%F %T')" --arg kind "$1" --arg commit "$COMMIT" --arg subject "$SUBJECT" --arg hash "${LOCAL_HASH:-}" \
    --arg backup "${BACKUP:-}" --arg up "$2" --arg total "$3" --arg checks "${results[*]:-}" \
    --arg steps "${TIMES[*]:-}" --arg files "$FILES_SUMMARY" '{at:$at, kind:$kind, commit:$commit, subject:$subject, hash:$hash, backup:$backup, upSeconds:$up, totalSeconds:$total, steps:$steps, checks:$checks}
    + (if $files == "" then {} else {files:$files} end)' >> "$LOG"
  echo "$(date '+%F %T')	$1	$COMMIT	up=${2}s total=${3}s checks=${results[*]:-}${FILES_SUMMARY:+ files=$FILES_SUMMARY}" >> "$HOME/.config/devflow/usage.log"
}

if [ "$CHECKS_ONLY" = 1 ]; then
  if [ -f "$ARTIFACT" ]; then LOCAL_HASH=$(shasum -a 256 "$ARTIFACT" | cut -c1-16); fi
  BACKUP=""; step "배포 후 확인만 다시"; run_checks; write_log checks "" ""; exit $failed
fi

mark=$(date +%s)
if [ "$SKIP_BUILD" = 0 ] && [ -n "$BUILD" ]; then step "빌드: $BUILD"; bash -c "$BUILD"; fi
lap build
[ -f "$ARTIFACT" ] || { echo "산출물이 없습니다: $ARTIFACT" >&2; exit 1; }
LOCAL_HASH=$(shasum -a 256 "$ARTIFACT" | cut -c1-16)

if [ -n "$PRE" ]; then
  step "사전 확인(진행 중 작업 등): $PRE"
  bash -c "$PRE" || { echo "사전 확인 실패 — 배포를 멈춥니다." >&2; exit 1; }
fi
lap precheck

step "전송 ($(du -h "$ARTIFACT" | cut -f1))"
TMP="/tmp/devflow-$COMMIT.jar"
scp -q -i "$KEY" -o BatchMode=yes "$ARTIFACT" "$HOST:$TMP"
REMOTE_HASH=$("${SSH[@]}" "sha256sum $TMP | cut -c1-16")
[ "$LOCAL_HASH" = "$REMOTE_HASH" ] || { echo "해시 불일치: 로컬 $LOCAL_HASH / 서버 $REMOTE_HASH" >&2; exit 1; }
echo "해시 일치: $LOCAL_HASH"

# 같이 올릴 파일: 하나의 tar로 보내 서버에서 풀고 파일마다 해시를 로컬과 대조한다. 다르면 jar 교체 전에 멈춘다.
# tar 안에서는 번호 이름(b<묶음>/<줄 번호>)을 쓴다 — macOS tar는 한글 파일 이름을 NFD로 바꿔 담아
# 리눅스 서버에 다른 이름의 파일이 생긴다. 실제 이름은 교체 명령에서 따옴표로 넘긴다.
FILES_BACKUP=""; FILES_SWAP=""; FILES_ROLLBACK=""
if [ "$NB" -gt 0 ]; then
  FTMP="/tmp/devflow-$COMMIT-$STAMP-files"
  : > "$WORK/expect"; : > "$WORK/names"
  i=0
  while [ "$i" -lt "$NB" ]; do
    mkdir -p "$WORK/stage/b$i"; k=0
    while IFS=$'\t' read -r h n; do
      k=$(( k + 1 ))
      cp -p "$TOP/${B_SRC[i]}/$n" "$WORK/stage/b$i/$k"
      printf '%s\tb%s/%s\n' "$h" "$i" "$k" >> "$WORK/expect"; printf 'b%s/%s\t%s/%s\n' "$i" "$k" "${B_SRC[i]}" "$n" >> "$WORK/names"
    done < "$WORK/b$i/local"
    i=$(( i + 1 ))
  done
  (cd "$WORK/stage" && COPYFILE_DISABLE=1 tar -cf "$WORK/files.tar" .)
  echo "같이 올릴 파일 전송: ${FILES_TOTAL}개 ($(du -h "$WORK/files.tar" | cut -f1))"
  scp -q -i "$KEY" -o BatchMode=yes "$WORK/files.tar" "$HOST:$FTMP.tar"
  "${SSH[@]}" "rm -rf $FTMP && mkdir -p $FTMP && tar -xf $FTMP.tar -C $FTMP && rm -f $FTMP.tar && cd $FTMP && find . -type f -exec sha256sum {} +" \
    | while IFS= read -r line; do printf '%s\t%s\n' "${line%%  *}" "${line#*  ./}"; done | LC_ALL=C sort > "$WORK/got"
  LC_ALL=C sort "$WORK/expect" > "$WORK/expect.sorted"
  if ! cmp -s "$WORK/expect.sorted" "$WORK/got"; then
    echo "같이 올릴 파일 해시 불일치 — jar를 교체하지 않고 멈춥니다:" >&2
    awk -F'\t' 'FILENAME==ARGV[1]{nm[$1]=$2;next} FILENAME==ARGV[2]{g[$2]=$1;next}
      g[$2]!=$1{print "  " nm[$2] " (로컬 " substr($1,1,16) " / 서버 " (g[$2]==""?"없음":substr(g[$2],1,16)) ")"}' "$WORK/names" "$WORK/got" "$WORK/expect.sorted" >&2
    "${SSH[@]}" "rm -rf $FTMP" || true
    exit 1
  fi
  echo "같이 올릴 파일 해시 일치: ${FILES_TOTAL}개"
  # 서버의 지금 파일과 비교해 바뀌는 파일만 백업·교체한다(서버에만 있는 파일은 지우지 않고 보고만)
  i=0
  while [ "$i" -lt "$NB" ]; do
    rc=0; remote_hashes "${B_REM[i]}" > "$WORK/b$i/remote" || rc=$?
    if [ "$rc" != 0 ]; then
      if [ "$rc" = 2 ]; then echo "서버 폴더에 들어갈 수 없습니다(sudo 권한·폴더 여부 확인): ${B_REM[i]} — 기존 파일을 백업 없이 덮어쓸 수 있어 멈춥니다." >&2
      else echo "서버 파일 해시를 읽지 못했습니다: ${B_REM[i]}" >&2; fi
      "${SSH[@]}" "rm -rf $FTMP" || true; exit 1
    fi
    diff_names "$WORK/b$i/remote" "$WORK/b$i/local" > "$WORK/b$i/changed"
    rq=$(q "${B_REM[i]}"); oq=$(q "$OWNER")
    FILES_SWAP+="sudo test -d $rq || sudo install -d -o $oq -g $oq -m 755 $rq; "
    while IFS= read -r n; do
      dst=$(q "${B_REM[i]}/$n"); bak=$(q "${B_REM[i]}/$n.bak-$STAMP")
      k=$(n="$n" awk -F'\t' '$2==ENVIRON["n"]{print NR; exit}' "$WORK/b$i/local")
      if cut -f2 "$WORK/b$i/remote" | grep -qxF -- "$n"; then
        # 백업은 교체를 시작하기 전에 전부 끝낸다. 임시 이름으로 복사한 뒤 mv 로 확정해, 복사가 도중에
        # 실패해도 잘린 파일이 백업 이름으로 남지 않게 한다. 교체 단계에 들어갔다면 백업은 전부 있다.
        FILES_BACKUP+="sudo cp -p $dst $(q "${B_REM[i]}/$n.bak-$STAMP.tmp"); sudo mv $(q "${B_REM[i]}/$n.bak-$STAMP.tmp") $bak; "
        FILES_ROLLBACK+="sudo cp -p $bak $dst; "
        # 기존 파일의 모드(실행 비트 등)는 그대로 둔다
        FILES_SWAP+="sudo install -o $oq -g $oq -m \"\$(sudo stat -c %a $dst)\" $(q "$FTMP/b$i/$k") $dst; "
      else
        FILES_ROLLBACK+="sudo rm -f $dst; "   # 이번에 새로 생긴 파일
        FILES_SWAP+="sudo install -o $oq -g $oq -m 644 $(q "$FTMP/b$i/$k") $dst; "
      fi
    done < "$WORK/b$i/changed"
    nc=$(wc -l < "$WORK/b$i/changed" | tr -d ' ')
    echo "  [$(label "$i")] 올림 ${B_N[i]}개, 바뀜 ${nc}개$( [ "$nc" = 0 ] || echo ": $(join_lines < "$WORK/b$i/changed")")"
    only=$(server_only "$i" | join_lines)
    [ -z "$only" ] || echo "    서버에만 있음(지우지 않음): $only"
    FILES_SUMMARY+="${FILES_SUMMARY:+; }${B_SRC[i]} 올림 ${B_N[i]} 바뀜 $nc"
    i=$(( i + 1 ))
  done
  FILES_SWAP+="rm -rf $FTMP"
fi
lap transfer

step "백업 → 교체 → 재시작 (백업: $BACKUP)"
# 서버에서 하는 일은 설정으로 바꿀 수 있다(기본: 단일 파일 + systemd). {tmp} {remote} {backup} {owner} {service} 를 채워 넣는다.
fill() { local t=$1; t=${t//\{tmp\}/$TMP}; t=${t//\{remote\}/$REMOTE}; t=${t//\{backup\}/$BACKUP}; t=${t//\{owner\}/$OWNER}; t=${t//\{service\}/$SERVICE}; echo "$t"; }
# 기본 jar 백업은 backupCmd 로 따로 둔다(임시 이름 → mv 로 확정). swapCmd 를 바꿔 쓰는 설정은 그 안에서
# 백업하므로, backupCmd 를 따로 적지 않았으면 기본 백업을 덧붙이지 않는다.
# swapCmd 가 빈 문자열·null 이면 아래 SWAP 처럼 기본 swap 을 쓰므로, 판정도 값이 비어 있지 않은지로 한다.
USER_SWAP=""; [ -z "$(d swapCmd)" ] || USER_SWAP=1
if [ -n "$USER_SWAP" ]; then BKDEF=""; else BKDEF='sudo cp -p {remote} {backup}.tmp; sudo mv {backup}.tmp {backup}'; fi
JAR_BACKUP=$(fill "$(d backupCmd "$BKDEF")")
SWAP=$(fill "$(d swapCmd 'sudo install -o {owner} -g {owner} -m 644 {tmp} {remote}; rm -f {tmp}')")
RESTART=$(fill "$(d restartCmd 'sudo systemctl restart {service}')")
ROLLBACK=$(fill "$(d rollbackCmd 'sudo cp -p {backup} {remote} && sudo systemctl restart {service}')")
# 같이 올릴 파일 교체는 swapCmd와 따로 붙인다(사용자가 swapCmd를 바꿔도 겹치지 않게).
# 순서: 백업 전부(파일·jar) → 파일 교체 → jar 교체 → 재시작. 파일 쪽이 실패하면 jar는 그대로 남는다.
# 서버 명령은 단계에 들어갈 때마다 단계 이름을 echo 한다. 실패하면 마지막 단계에 맞춰 안내한다:
# 백업 단계까지는 운영 파일이 바뀌지 않았으므로 되돌리지 말라고(덜 만들어진 백업으로 덮지 않게),
# 그 뒤로는 그 단계에서 실제로 되는 되돌리기 명령을 보여 준다.
st() { echo "echo DEVFLOW_STAGE=$1; "; }
CMD="set -e; $(st backup)${FILES_BACKUP}${JAR_BACKUP:+$JAR_BACKUP; }"
if [ "$NB" -gt 0 ]; then
  CMD+="$(st swap-files)$FILES_SWAP; "
  FILES_ROLLBACK=${FILES_ROLLBACK%; }
  ROLLBACK="${FILES_ROLLBACK:+$FILES_ROLLBACK; }$ROLLBACK"
fi
CMD+="$(st swap-jar)$SWAP; $(st restart)$RESTART; echo DEVFLOW_STAGE=done"
rc=0; out=$("${SSH[@]}" "$CMD") || rc=$?
[ -z "$out" ] || grep -v '^DEVFLOW_STAGE=' <<< "$out" || true
if [ "$rc" != 0 ]; then
  stage=$(sed -n 's/^DEVFLOW_STAGE=//p' <<< "$out" | tail -1)
  [ "$rc" != 255 ] || echo "(ssh 연결 오류 — 마지막으로 확인된 단계: ${stage:-없음})" >&2
  case "$stage" in
    "") echo "서버 명령이 시작되지 않았습니다 — 서버는 바뀌지 않았습니다. 되돌리지 마세요. 원인을 고친 뒤 다시 배포하세요." >&2 ;;
    backup) echo "백업 단계에서 실패했습니다 — 운영 중인 jar·파일은 바뀌지 않았습니다. 되돌리지 마세요(덜 만들어진 백업으로 덮을 수 있습니다). 원인(디스크 공간·권한 등)을 고친 뒤 다시 배포하세요." >&2 ;;
    swap-files) echo "파일 교체 단계에서 실패했습니다 — 같이 올릴 파일 일부만 바뀌었을 수 있습니다(jar·서비스는 그대로). 되돌리기: ssh $HOST $(q "$FILES_ROLLBACK")" >&2 ;;
    swap-jar)
      # 사용자 swapCmd 는 그 안에서 스스로 백업할 수 있어, 실패했다면 백업이 잘렸을 수 있다
      if [ -n "$USER_SWAP" ]; then
        echo "사용자 교체 명령 단계에서 실패 — 백업 파일이 온전한지 먼저 확인한 뒤 되돌리기: ssh $HOST $(q "$ROLLBACK")" >&2
      else
        echo "jar 교체 단계에서 실패했습니다 — 일부만 바뀌었을 수 있습니다. 되돌리기: ssh $HOST $(q "$ROLLBACK")" >&2
      fi ;;
    *) echo "재시작 단계에서 실패했습니다 — 새 jar·파일로 바뀐 상태입니다. 되돌리기: ssh $HOST $(q "$ROLLBACK")" >&2 ;;
  esac
  exit 1
fi
restart=$(date +%s)
lap swap

step "UP 대기 (최대 ${TIMEOUT}초): $HEALTH"
until curl -s -m 5 "$HEALTH" | grep -q '"UP"'; do
  sleep 5
  if [ $(( $(date +%s) - restart )) -gt "$TIMEOUT" ]; then
    echo "UP이 되지 않았습니다. 되돌리기: ssh $HOST $(q "$ROLLBACK")" >&2
    exit 1
  fi
done
up=$(( $(date +%s) - restart )); echo "UP: 재시작 후 ${up}초"
lap up

step "배포 후 확인"
run_checks
lap checks
total=$(( $(date +%s) - start ))
write_log deploy "$up" "$total"
rp=$(jq -n --arg commit "$COMMIT" --arg subject "$SUBJECT" --arg hash "$LOCAL_HASH" --arg backup "$BACKUP" --arg host "$HOST" \
  --arg up "$up" --arg total "$total" --arg steps "${TIMES[*]:-}" --argjson rows "$CHECK_ROWS" --argjson failed "$failed" --arg files "$FILES_SUMMARY" '
  {plugin:"devflow", kind:"deploy", title:"운영 배포 \($commit)", summary:"\($subject) — 전체 \($total)초, 재시작 후 \($up)초에 UP",
   env:"운영 서버 \($host)", status:(if $failed==1 then "fail" else "ok" end),
   sections:[
    {heading:"요약", kv:([["커밋",$commit],["해시(앞 16자)",$hash],["백업",$backup],["UP까지","\($up)초"],["전체","\($total)초"]]
         + (if $files == "" then [] else [["같이 올린 파일",$files]] end))},
    {heading:"단계별 시간", bars:{unit:"초", items:[$steps|split(" ")[]|select(.!="")|split("=")|[.[0],(.[1]|tonumber)]]}},
    {heading:"배포 후 확인", table:{columns:["항목","결과"], rows:$rows}}]}' | report)
step "끝: 전체 ${total}초 (기록: $LOG, 리포트: $rp)"
exit $failed
