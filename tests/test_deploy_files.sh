#!/usr/bin/env bash
# deploy.sh 의 "같이 올릴 파일(files)" 테스트. 실제 서버·네트워크에 접속하지 않는다:
# 가짜 ssh·scp·sudo·install·systemctl·curl 을 PATH 앞에 두고, "서버"는 로컬 임시 폴더로 흉내 낸다.
#   사용: bash tests/test_deploy_files.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY="$ROOT/scripts/deploy.sh"
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# ---------- 가짜 명령 ----------
FAKEBIN=$(mktemp -d)
cat > "$FAKEBIN/ssh" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -i|-o) shift 2 ;; -*) shift ;; *) break ;; esac; done
shift  # host
printf '%s\n' "$*" >> "$FAKE_LOG/ssh.log"
n=$(( $(cat "$FAKE_LOG/ssh.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_LOG/ssh.n"
[ -n "${FAKE_SSH_FAIL:-}" ] && { echo "ssh: connect: refused" >&2; exit 255; }
[ "${FAKE_SSH_FAIL_AT:-}" = "$n" ] && { echo "ssh: connection reset (가짜, ${n}번째)" >&2; exit 255; }
exec bash -c "$*"
EOF
cat > "$FAKEBIN/scp" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -i|-o) shift 2 ;; -*) shift ;; *) break ;; esac; done
src=$1; dst=${2#*:}
printf '%s\n' "$dst" >> "$FAKE_LOG/scp.log"
n=$(( $(cat "$FAKE_LOG/scp.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_LOG/scp.n"
[ "${FAKE_SCP_FAIL_AT:-}" = "$n" ] && { echo "scp: lost connection (가짜, ${n}번째)" >&2; exit 1; }
cp "$src" "$dst"
if [ -n "${FAKE_CORRUPT_TAR:-}" ] && [[ $dst == *.tar ]]; then   # 전송 중 파일 하나가 깨진 것처럼
  d=$(mktemp -d); tar -xf "$dst" -C "$d"
  f=$(find "$d" -type f | sort | head -1); echo "# 깨짐" >> "$f"
  (cd "$d" && COPYFILE_DISABLE=1 tar -cf "$dst" .); rm -rf "$d"
fi
EOF
cat > "$FAKEBIN/sudo" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = -n ] && shift
# FAKE_SUDO_FAIL: sudo 를 쓸 수 없는 서버(비밀번호 필요 등)
[ -n "${FAKE_SUDO_FAIL:-}" ] && { echo "sudo: a password is required (가짜)" >&2; exit 1; }
# FAKE_LOCKED_DIR: ssh 사용자는 못 지나가지만 root 는 지나가는 폴더 — sudo 로 부를 때만 잠깐 열어 root 를 흉내
if [ -n "${FAKE_LOCKED_DIR:-}" ]; then chmod 755 "$FAKE_LOCKED_DIR"; "$@"; rc=$?; chmod 000 "$FAKE_LOCKED_DIR"; exit $rc; fi
exec "$@"
EOF
cat > "$FAKEBIN/cp" <<'EOF'
#!/usr/bin/env bash
# FAKE_CP_FAIL_ON: 대상 경로에 이 글자가 들어 있으면 앞부분만 쓰고 실패(디스크 부족으로 백업이 잘린 것처럼)
last=${!#}
if [ -n "${FAKE_CP_FAIL_ON:-}" ] && [[ $last == *"$FAKE_CP_FAIL_ON"* ]]; then
  head -c 3 "${@: -2:1}" > "$last"; echo "cp: 가짜 실패(디스크 부족)" >&2; exit 1
fi
exec /bin/cp "$@"
EOF
cat > "$FAKEBIN/install" <<'EOF'
#!/usr/bin/env bash
# -o/-g 는 버리고(로컬 사용자로) 나머지는 진짜 install 로
a=(); while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done
# FAKE_INSTALL_FAIL_ON: 대상 경로에 이 글자가 들어 있으면 실패(교체 도중 실패 흉내)
if [ -n "${FAKE_INSTALL_FAIL_ON:-}" ] && [[ ${a[${#a[@]}-1]} == *"$FAKE_INSTALL_FAIL_ON"* ]]; then echo "install: 가짜 실패" >&2; exit 1; fi
exec /usr/bin/install "${a[@]}"
EOF
cat > "$FAKEBIN/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG/systemctl.log"
EOF
cat > "$FAKEBIN/curl" <<'EOF'
#!/usr/bin/env bash
if [ -n "${FAKE_DOWN:-}" ]; then echo '{"status":"DOWN"}'; else echo '{"status":"UP"}'; fi
EOF
if ! command -v sha256sum >/dev/null; then
  printf '#!/usr/bin/env bash\nexec shasum -a 256 "$@"\n' > "$FAKEBIN/sha256sum"
fi
if ! stat -c %a / >/dev/null 2>&1; then   # macOS: 서버(GNU)의 stat -c %a 를 BSD stat 으로
  printf '#!/usr/bin/env bash\nif [ "$1" = -c ] && [ "$2" = %%a ]; then shift 2; exec /usr/bin/stat -f %%Lp "$@"; fi\nexec /usr/bin/stat "$@"\n' > "$FAKEBIN/stat"
fi
chmod +x "$FAKEBIN"/*
export PATH="$FAKEBIN:$PATH"

# ---------- 환경 하나 만들기 ----------
# setup [with_files] [remote 덮어쓰기] — remote 를 덮어쓰면 그 폴더는 만들지 않는다(첫 배포)
setup() {
  T=$(mktemp -d)
  export HOME="$T/home" FAKE_LOG="$T/log" FLOW_REPORT_DIR="$T/reports"
  mkdir -p "$HOME/.config/devflow" "$FAKE_LOG" "$T/server"   # 실제 사용 환경처럼 설정 폴더는 있음
  REPO="$T/repo"; mkdir -p "$REPO/pipeline-test/sub" "$REPO/build"
  (
    cd "$REPO" && git init -q && git config user.email t@example.com && git config user.name t
    echo "print('a')" > pipeline-test/a.py
    echo "print('b new')" > pipeline-test/b.py
    echo "print('공백')" > "pipeline-test/공백 이름.py"
    echo "print('sub')" > pipeline-test/sub/c.py
    echo "메모" > pipeline-test/notes.txt
    printf 'build/\n' > .gitignore
    git add -A && git commit -qm init
    echo "print('untracked')" > pipeline-test/u.py              # 추적 안 됨
    mkdir -p pipeline-test/__pycache__ && echo x > pipeline-test/__pycache__/a.cpython.pyc
    echo "jar-v2" > build/app.jar
  )
  RDIR="$T/서버 폴더/pipeline-test"   # 공백·한글 경로
  mkdir -p "$RDIR"
  echo "print('a')" > "$RDIR/a.py"              # 같음
  echo "print('b old')" > "$RDIR/b.py"          # 다름
  echo "print('old')" > "$RDIR/old.py"          # 서버에만 있음
  [ -z "${2:-}" ] || RDIR=$2                     # 다른 remote: 그 폴더는 서버에 없음
  echo "jar-v1" > "$T/server/app.jar"
  local files='[]'
  if [ "${1:-}" = with_files ]; then
    files=$(jq -nc --arg r "${2:-$RDIR}" '[{src:"pipeline-test", include:"*.py", remote:$r}]')
  fi
  export DEVFLOW_CONFIG="$T/config.json"
  jq -n --arg remote "$T/server/app.jar" --arg log "$T/home/deploys.log" --argjson files "$files" --arg with "${1:-}" '
    {deploy: ({host:"ubuntu@203.0.113.10", sshKey:"~/.ssh/none", remotePath:$remote, owner:"myapp", service:"my-app",
      artifact:"build/app.jar", build:"", healthUrl:"https://example.com/actuator/health", healthTimeoutSec:0,
      checks:[{name:"항상 ok", cmd:"echo ok", expect:"ok"}], log:$log}
      + (if $with == "with_files" then {files:$files} else {} end))}' > "$DEVFLOW_CONFIG"
}
# 가짜 서버의 /tmp 자리는 실제 /tmp 라 남은 jar 도 지운다
# (전송 실패 테스트는 서버 임시 폴더 /tmp/devflow-<커밋>-<STAMP>-files 를 남기므로 그것도)
teardown() { local c; c=$(git -C "$REPO" rev-parse --short HEAD); rm -rf "/tmp/devflow-$c.jar" "/tmp/devflow-$c-"*-files*; rm -rf "$T"; }
run() { (cd "$REPO" && bash "$DEPLOY" "$@") > "$T/out" 2>&1; echo $? > "$T/code"; }
code() { cat "$T/code"; }
mode() { stat -c %a "$1" 2>/dev/null || /usr/bin/stat -f %Lp "$1"; }
# 출력에 나온 마지막 되돌리기 명령을 가짜 ssh 로 실제 실행한다
# 종료 코드는 $T/rollback.rc 에(되돌리기가 그 단계에서 실제로 성공해야 한다)
rollback() { local rb rc=0; rb=$(grep "되돌리기: " "$T/out" | tail -1 | sed 's/.*되돌리기: //'); [ -n "$rb" ] || return 1; (eval "$rb") > "$T/rollback.out" 2>&1 || rc=$?; echo "$rc" > "$T/rollback.rc"; }
rollback_ok() { [ "$(cat "$T/rollback.rc")" = 0 ] && [ ! -s "$T/rollback.out" ]; }
# 서버가 하나도 안 바뀌었는지(jar·b.py·새 파일·재시작)
untouched() { [ "$(cat "$T/server/app.jar")" = jar-v1 ] && [ "$(cat "$RDIR/b.py")" = "print('b old')" ] && [ ! -e "$RDIR/공백 이름.py" ] && [ ! -s "$FAKE_LOG/systemctl.log" ]; }
norm() { sed -E 's/bak-[0-9]{8}-[0-9]{6}/bak-STAMP/g; s/^\[[0-9:]+\]/[T]/; s/-[0-9]{8}-[0-9]{6}-files/-STAMP-files/g' "$@"; }

echo "(a) files 없으면 예전과 같은 흐름 — 기준은 files 추가 전(3d067a0) 스크립트로 뽑아 고정한 기대값"
# 시각·초·크기·임시 경로·커밋 해시는 자리표시로 바꿔 비교한다
fixed() { sed -e "s|$T|@T|g" -e "s|$C|@C|g" | norm | sed -E 's/[0-9]+초/N초/g; s/, 리포트: .*/)/; s/전송 \([^)]*\)/전송 (SIZE)/'; }
setup
C=$(git -C "$REPO" rev-parse --short HEAD)
run --skip-build
check "종료 코드 0" '[ "$(code)" = 0 ]'
# 서버 명령만 일부러 바뀜: 백업을 임시 이름으로 만든 뒤 mv 로 확정하고, 실패 안내를 단계별로 하려고 단계 이름을 echo 한다
check "ssh 명령: 예전 순서 그대로 + 백업 원자적 확정·단계 표시" 'diff <(cat <<"EOF"
sha256sum /tmp/devflow-@C.jar | cut -c1-16
set -e; echo DEVFLOW_STAGE=backup; sudo cp -p @T/server/app.jar @T/server/app.jar.bak-STAMP.tmp; sudo mv @T/server/app.jar.bak-STAMP.tmp @T/server/app.jar.bak-STAMP; echo DEVFLOW_STAGE=swap-jar; sudo install -o myapp -g myapp -m 644 /tmp/devflow-@C.jar @T/server/app.jar; rm -f /tmp/devflow-@C.jar; echo DEVFLOW_STAGE=restart; sudo systemctl restart my-app; echo DEVFLOW_STAGE=done
EOF
) <(fixed < "$FAKE_LOG/ssh.log")'
check "scp 전송이 예전과 같음(jar 하나)" '[ "$(fixed < "$FAKE_LOG/scp.log")" = "/tmp/devflow-@C.jar" ]'
check "출력이 예전과 같음(시각·초 제외)" 'diff <(cat <<"EOF"

[T] 배포 대상: @C init → ubuntu@203.0.113.10:@T/server/app.jar (서비스 my-app)

[T] 전송 (SIZE)
해시 일치: a86d821ac2192f1f

[T] 백업 → 교체 → 재시작 (백업: @T/server/app.jar.bak-STAMP)

[T] UP 대기 (최대 N초): https://example.com/actuator/health
UP: 재시작 후 N초

[T] 배포 후 확인
 ✓ 항상 ok (ok)

[T] 끝: 전체 N초 (기록: @T/home/deploys.log)
EOF
) <(fixed < "$T/out")'
check "기록에 files 항목 없음" '! tail -1 "$T/home/deploys.log" | jq -e "has(\"files\")" >/dev/null'
run --dry-run
check "dry-run 출력이 예전과 같음" 'diff <(cat <<"EOF"

[T] 배포 대상: @C init → ubuntu@203.0.113.10:@T/server/app.jar (서비스 my-app)
(dry-run) 빌드: 없음 / 산출물: build/app.jar / 백업: @T/server/app.jar.bak-STAMP / 헬스: https://example.com/actuator/health
(dry-run) 사전 확인: 없음 / 확인 항목: 항상 ok
EOF
) <(fixed < "$T/out")'
teardown

echo "(b)(c)(e) 실제 배포 — 추적 파일만, 바뀐 파일만 백업, 확인 항목"
setup with_files
run --skip-build
check "종료 코드 0" '[ "$(code)" = 0 ]' || cat "$T/out"
check "jar 교체됨" '[ "$(cat "$T/server/app.jar")" = jar-v2 ]'
check "b.py 새 내용" '[ "$(cat "$RDIR/b.py")" = "print('"'"'b new'"'"')" ]'
check "공백·한글 이름 파일 올라감" '[ -f "$RDIR/공백 이름.py" ]'
check "(b) 추적 안 된 u.py 안 올라감" '[ ! -e "$RDIR/u.py" ]'
check "(b) 하위 폴더 sub/c.py 안 올라감" '[ ! -e "$RDIR/sub" ] && [ ! -e "$RDIR/c.py" ]'
check "(b) include 밖 notes.txt 안 올라감" '[ ! -e "$RDIR/notes.txt" ]'
check "(b) __pycache__ 안 올라감" '[ ! -e "$RDIR/__pycache__" ]'
check "(c) 바뀐 b.py 만 백업" '[ "$(ls "$RDIR" | grep -c "\.bak-")" = 1 ] && ls "$RDIR" | grep -q "^b\.py\.bak-"'
check "(c) 백업에는 예전 내용" '[ "$(cat "$RDIR"/b.py.bak-*)" = "print('"'"'b old'"'"')" ]'
check "(c) 같은 a.py 는 백업 없음" '! ls "$RDIR" | grep -q "^a\.py\.bak-"'
check "서버에만 있는 old.py 는 지우지 않음" '[ -f "$RDIR/old.py" ]'
check "서버에만 있는 파일을 보고함" 'grep -q "old.py" "$T/out"'
check "jar 백업 STAMP 와 파일 백업 STAMP 가 같음" 's=$(ls "$T/server" | sed -n "s/^app.jar.bak-//p"); [ -n "$s" ] && [ -f "$RDIR/b.py.bak-$s" ]'
check "파일 교체는 재시작 전에 같은 ssh 명령 안에서" 'grep "systemctl restart" "$FAKE_LOG/ssh.log" | grep -q "b.py"'
check "임시 파일 정리됨" '! ls /tmp | grep -q "devflow-$(git -C "$REPO" rev-parse --short HEAD)-.*-files"'
check "(e) 결과에 해시 확인 항목" 'grep -q "같이 올린 파일 해시 일치(3개)" "$T/out"'
check "(e) 기록(log)에 확인 항목·파일 수" 'tail -1 "$T/home/deploys.log" | jq -e ".checks | contains(\"같이 올린 파일 해시 일치(3개)=ok\")" >/dev/null && tail -1 "$T/home/deploys.log" | jq -e ".files | contains(\"올림 3\") and contains(\"바뀜 2\")" >/dev/null'
check "(e) 리포트에 같이 올린 파일" 'grep -rq "같이 올린 파일" "$T/reports"'

echo "(6) --checks-only 도 해시 확인"
run --checks-only
check "checks-only 통과" '[ "$(code)" = 0 ] && grep -q "같이 올린 파일 해시 일치(3개)" "$T/out"'
echo "print('손으로 바꿈')" > "$RDIR/a.py"
run --checks-only
check "서버 파일이 달라지면 checks-only 실패" '[ "$(code)" != 0 ] && grep -q "✗ 같이 올린 파일 해시 일치" "$T/out"'
teardown

echo "(d) 전송된 파일 해시가 다르면 jar 교체 전에 멈춤"
setup with_files
FAKE_CORRUPT_TAR=1 run --skip-build
check "종료 코드 0 아님" '[ "$(code)" != 0 ]'
check "jar 그대로" '[ "$(cat "$T/server/app.jar")" = jar-v1 ]'
check "재시작 안 함" '[ ! -s "$FAKE_LOG/systemctl.log" ]'
check "서버 파일 그대로" '[ "$(cat "$RDIR/b.py")" = "print('"'"'b old'"'"')" ]'
check "불일치 안내" 'grep -q "해시 불일치" "$T/out"'
teardown

echo "(4) UP 실패 시 되돌리기 안내에 파일 복원"
setup with_files
FAKE_DOWN=1 run --skip-build
check "UP 실패로 멈춤" '[ "$(code)" != 0 ]'
check "되돌리기에 b.py 복원" 'grep "되돌리기" "$T/out" | grep -q "b.py.bak-"'
check "되돌리기에 같은 a.py 는 없음" '! grep "되돌리기" "$T/out" | grep -q "a.py"'
check "되돌리기 전: jar·b.py 새것, 새 파일 있음" '[ "$(cat "$T/server/app.jar")" = jar-v2 ] && [ "$(cat "$RDIR/b.py")" = "print('"'"'b new'"'"')" ] && [ -f "$RDIR/공백 이름.py" ]'
rollback
check "되돌리기 명령 종료 코드 0·오류 없음" 'rollback_ok'
check "되돌리기 실행 → jar v1" '[ "$(cat "$T/server/app.jar")" = jar-v1 ]'
check "되돌리기 실행 → b.py 예전 내용" '[ "$(cat "$RDIR/b.py")" = "print('"'"'b old'"'"')" ]'
check "되돌리기 실행 → 이번에 생긴 파일 삭제" '[ ! -e "$RDIR/공백 이름.py" ]'
check "되돌리기 실행 → a.py·old.py 그대로" '[ "$(cat "$RDIR/a.py")" = "print('"'"'a'"'"')" ] && [ -f "$RDIR/old.py" ]'
check "되돌리기 실행 → 다시 재시작" '[ "$(grep -c "restart my-app" "$FAKE_LOG/systemctl.log")" = 2 ]'
teardown

echo "(1) 두 번 연속 배포 — 첫 배포가 남긴 *.bak-STAMP 가 서버에 있어도 끝까지"
setup with_files
run --skip-build
check "첫 배포 종료 코드 0" '[ "$(code)" = 0 ]'
rm -f "$RDIR/old.py"   # 서버에만 있는 파일이 .bak 뿐이게(include 에 안 맞는 이름만)
sleep 1                # STAMP 가 달라지게
(cd "$REPO" && echo "print('b newer')" > pipeline-test/b.py && git commit -qam b2 && echo jar-v3 > build/app.jar)
run --dry-run
check "두 번째 dry-run 종료 코드 0" '[ "$(code)" = 0 ] && grep -q "서버와 내용이 다른 파일 1개" "$T/out"'
run --skip-build
check "두 번째 배포 종료 코드 0" '[ "$(code)" = 0 ]' 
check "두 번째 배포: jar·b.py 새 내용" '[ "$(cat "$T/server/app.jar")" = jar-v3 ] && [ "$(cat "$RDIR/b.py")" = "print('"'"'b newer'"'"')" ]'
check "두 번째 배포: b.py 백업 2개" '[ "$(ls "$RDIR" | grep -c "^b\.py\.bak-")" = 2 ]'
check "두 번째 배포: .bak 은 서버에만 있음으로 보고하지 않음(include 밖)" '! grep -q "서버에만 있음.*bak" "$T/out"'
teardown

echo "(첫 배포) 서버에 폴더가 없으면 만들고 전부 새 파일로"
setup with_files "$T/새 서버/pipeline-test"
run --dry-run
check "dry-run: 다른 파일 3개, 전부 새 파일" '[ "$(code)" = 0 ] && grep -q "서버와 내용이 다른 파일 3개" "$T/out" && [ "$(grep -c "(새 파일)" "$T/out")" = 3 ]'
run --skip-build
check "종료 코드 0" '[ "$(code)" = 0 ]'
check "폴더가 만들어지고 3개 올라감" '[ -d "$RDIR" ] && [ -f "$RDIR/a.py" ] && [ -f "$RDIR/b.py" ] && [ -f "$RDIR/공백 이름.py" ]'
check "백업 없음" '! ls "$RDIR" | grep -q "\.bak-"'
check "해시 확인 통과" 'grep -q "✓ 같이 올린 파일 해시 일치(3개)" "$T/out"'
teardown

echo "(3) 서버 폴더가 있는데 들어갈 수 없으면(권한) 백업 없이 덮어쓰지 않고 멈춤"
setup with_files
chmod 000 "$RDIR"
run --dry-run; cp "$T/out" "$T/dry.out"
run --skip-build
chmod 755 "$RDIR"
check "dry-run 은 들어갈 수 없다고 알림" 'grep -q "들어갈 수 없" "$T/dry.out" && ! grep -q "연결하지 못해" "$T/dry.out"'
check "배포 종료 코드 0 아님" '[ "$(code)" != 0 ]'
check "들어갈 수 없다는 안내" 'grep -q "들어갈 수 없" "$T/out"'
check "교체 명령을 보내지 않음" '! grep -q "install" "$FAKE_LOG/ssh.log"'
check "서버 그대로(jar·파일·재시작 없음)" 'untouched'
teardown

echo "(2) 파일 교체 도중 실패 → jar 는 그대로, 되돌리기 안내, 안내대로 되돌리면 원상 복구"
setup with_files
FAKE_INSTALL_FAIL_ON="공백 이름.py" run --skip-build
check "종료 코드 0 아님" '[ "$(code)" != 0 ]'
check "jar 그대로(파일 교체가 jar 교체보다 먼저)" '[ "$(cat "$T/server/app.jar")" = jar-v1 ]'
check "재시작 안 함" '[ ! -s "$FAKE_LOG/systemctl.log" ]'
check "되돌리기 안내" 'grep -q "되돌리기: ssh " "$T/out"'
check "파일 교체 단계에서 실패했다고 알림" 'grep -q "파일 교체 단계에서 실패" "$T/out"'
check "되돌리기에 jar·재시작은 없음(jar 는 아직 그대로)" '! grep "되돌리기: ssh " "$T/out" | grep -q "app.jar" && ! grep "되돌리기: ssh " "$T/out" | grep -q "systemctl"'
check "되돌리기 전: b.py 새 내용·백업 있음" '[ "$(cat "$RDIR/b.py")" = "print('"'"'b new'"'"')" ] && [ -f "$RDIR"/b.py.bak-* ]'
rollback
check "되돌리기 명령 종료 코드 0·오류 없음" 'rollback_ok'
check "되돌리기 실행 → b.py 예전 내용" '[ "$(cat "$RDIR/b.py")" = "print('"'"'b old'"'"')" ]'
check "되돌리기 실행 → 새 파일 없음, jar v1" '[ ! -e "$RDIR/공백 이름.py" ] && [ "$(cat "$T/server/app.jar")" = jar-v1 ]'
teardown

echo "(2) 재시작 실패 → 되돌리기 안내(jar+파일)"
setup with_files
jq '.deploy.restartCmd = "false"' "$DEVFLOW_CONFIG" > "$T/c2" && mv "$T/c2" "$DEVFLOW_CONFIG"
run --skip-build
check "종료 코드 0 아님" '[ "$(code)" != 0 ]'
check "되돌리기 안내에 jar·b.py" 'grep "되돌리기: ssh " "$T/out" | grep -q "app.jar.bak-" && grep "되돌리기: ssh " "$T/out" | grep -q "b.py.bak-"'
check "재시작 단계에서 실패했다고 알림" 'grep -q "재시작 단계에서 실패" "$T/out"'
rollback
check "되돌리기 명령 종료 코드 0·오류 없음" 'rollback_ok'
check "되돌리기 실행 → jar v1·b.py 예전·새 파일 없음" '[ "$(cat "$T/server/app.jar")" = jar-v1 ] && [ "$(cat "$RDIR/b.py")" = "print('"'"'b old'"'"')" ] && [ ! -e "$RDIR/공백 이름.py" ]'
teardown

echo "(N2) 백업 단계에서 실패(백업이 잘림) → 서버 그대로, 되돌리지 말라고 안내, 잘린 백업은 백업 이름으로 남지 않음"
setup with_files
FAKE_CP_FAIL_ON="b.py.bak-" run --skip-build
check "종료 코드 0 아님" '[ "$(code)" != 0 ]'
check "백업 단계에서 실패·되돌리지 말라는 안내" 'grep -q "백업 단계에서 실패" "$T/out" && grep -q "되돌리지 마세요" "$T/out"'
check "되돌리기 명령을 보여 주지 않음" '! grep -q "되돌리기: ssh " "$T/out"'
check "서버 그대로(jar·파일·재시작 없음)" 'untouched'
check "잘린 백업이 b.py.bak-STAMP 이름으로 남지 않음" '! ls "$RDIR" | grep -qE "^b\.py\.bak-[0-9]{8}-[0-9]{6}$"'
teardown
setup
FAKE_CP_FAIL_ON="app.jar.bak-" run --skip-build
check "files 없을 때도: 백업 단계 실패 안내·되돌리기 없음" '[ "$(code)" != 0 ] && grep -q "백업 단계에서 실패" "$T/out" && ! grep -q "되돌리기: ssh " "$T/out"'
check "files 없을 때도: jar 그대로·재시작 없음·잘린 jar 백업 없음" '[ "$(cat "$T/server/app.jar")" = jar-v1 ] && [ ! -s "$FAKE_LOG/systemctl.log" ] && ! ls "$T/server" | grep -qE "^app\.jar\.bak-[0-9]{8}-[0-9]{6}$"'
teardown
setup
jq '.deploy.restartCmd = "false"' "$DEVFLOW_CONFIG" > "$T/c2" && mv "$T/c2" "$DEVFLOW_CONFIG"
run --skip-build
check "files 없을 때 재시작 실패: 단계 안내·되돌리기 성공" 'grep -q "재시작 단계에서 실패" "$T/out" && rollback && rollback_ok && [ "$(cat "$T/server/app.jar")" = jar-v1 ]'
teardown

echo "(N1) 상위 폴더를 ssh 사용자가 못 지나가도 sudo 로 확인 — 첫 배포로 보지 않고 바뀐 파일을 백업"
setup with_files
P="$T/서버 폴더"; chmod 000 "$P"
FAKE_LOCKED_DIR="$P" run --dry-run; cp "$T/out" "$T/dry.out"
FAKE_LOCKED_DIR="$P" run --skip-build
chmod 755 "$P"
check "dry-run: b.py 는 내용 다름(새 파일 아님), 다른 파일 2개" 'grep -q "b.py (내용 다름)" "$T/dry.out" && grep -q "서버와 내용이 다른 파일 2개" "$T/dry.out"'
check "배포 종료 코드 0" '[ "$(code)" = 0 ]'
check "b.py 백업에 예전 내용" '[ "$(cat "$RDIR"/b.py.bak-*)" = "print('"'"'b old'"'"')" ]'
check "같은 a.py 는 백업 없음" '! ls "$RDIR" | grep -q "^a\.py\.bak-"'
teardown
echo "(N1) sudo 로도 확인하지 못하면 멈춤"
setup with_files
FAKE_SUDO_FAIL=1 run --dry-run; cp "$T/out" "$T/dry.out"
FAKE_SUDO_FAIL=1 run --skip-build
check "dry-run 은 들어갈 수 없다고 알림" 'grep -q "들어갈 수 없" "$T/dry.out"'
check "배포 멈춤·교체 명령 안 보냄·서버 그대로" '[ "$(code)" != 0 ] && grep -q "들어갈 수 없" "$T/out" && ! grep -q "install" "$FAKE_LOG/ssh.log" && untouched'
teardown
echo "(N1) remote 가 폴더가 아니라 파일이면 멈춤"
setup with_files
echo x > "$T/remote-file"
jq --arg r "$T/remote-file" '.deploy.files[0].remote = $r' "$DEVFLOW_CONFIG" > "$T/c2" && mv "$T/c2" "$DEVFLOW_CONFIG"
run --skip-build
check "멈춤·파일 그대로" '[ "$(code)" != 0 ] && grep -q "들어갈 수 없" "$T/out" && [ "$(cat "$T/remote-file")" = x ] && [ "$(cat "$T/server/app.jar")" = jar-v1 ]'
teardown

echo "(전송 실패) scp·ssh 가 중간에 실패하면 서버를 바꾸지 않고 멈춤"
for f in "SCP_FAIL_AT=1 jar 전송" "SCP_FAIL_AT=2 파일 묶음 전송" "SSH_FAIL_AT=1 jar 해시" "SSH_FAIL_AT=2 묶음 풀기·해시" "SSH_FAIL_AT=3 서버 파일 해시 읽기"; do
  setup with_files
  kv=${f%% *}
  env "FAKE_$kv" bash -c 'cd "$1" && bash "$2" --skip-build' _ "$REPO" "$DEPLOY" > "$T/out" 2>&1; echo $? > "$T/code"
  check "${f#* } 실패: 종료 코드 0 아님·서버 그대로" '[ "$(code)" != 0 ] && untouched'
  [ "$kv" = SSH_FAIL_AT=3 ] && check "서버 파일 해시 읽기 실패 안내" 'grep -q "서버 파일 해시를 읽지 못했습니다" "$T/out"'
  teardown
done

echo "(5) 교체한 파일의 실행 비트 유지(새 파일은 644)"
setup with_files
chmod 755 "$RDIR/b.py"
run --skip-build
check "종료 코드 0" '[ "$(code)" = 0 ]'
check "b.py 는 755 그대로" '[ "$(mode "$RDIR/b.py")" = 755 ]'
check "새 파일은 644" '[ "$(mode "$RDIR/공백 이름.py")" = 644 ]'
teardown

echo "(f) dry-run 이 서버와 다른 파일 목록을 보여 줌"
setup with_files
run --dry-run
check "종료 코드 0" '[ "$(code)" = 0 ]'
check "올릴 파일 3개" 'grep -q "올릴 파일 3개" "$T/out"'
check "다른 파일 2개" 'grep -q "서버와 내용이 다른 파일 2개" "$T/out"'
check "b.py·공백 이름.py 목록" 'grep -q "b.py" "$T/out" && grep -q "공백 이름.py" "$T/out"'
check "같은 a.py 는 목록에 없음" '! grep -q "a\.py" "$T/out"'
check "dry-run 은 서버를 바꾸지 않음" '[ "$(cat "$RDIR/b.py")" = "print('"'"'b old'"'"')" ] && [ "$(cat "$T/server/app.jar")" = jar-v1 ]'
FAKE_SSH_FAIL=1 run --dry-run
check "ssh 가 안 되면 개수만" '[ "$(code)" = 0 ] && grep -q "올릴 파일 3개" "$T/out" && ! grep -q "다른 파일 2개" "$T/out"'
teardown

echo "swapCmd 를 바꾼 경우에도 파일 교체는 따로 붙음"
setup with_files
jq '.deploy.swapCmd = "cp {tmp} {remote} && rm -f {tmp}"' "$DEVFLOW_CONFIG" > "$T/c2" && mv "$T/c2" "$DEVFLOW_CONFIG"
run --skip-build
check "종료 코드 0" '[ "$(code)" = 0 ]'
check "jar·파일 모두 교체" '[ "$(cat "$T/server/app.jar")" = jar-v2 ] && [ "$(cat "$RDIR/b.py")" = "print('"'"'b new'"'"')" ]'
teardown

echo "(M1) swapCmd 가 없거나 빈 문자열·null 이면 기본 jar 백업을 만든다(files 없을 때)"
for sc in 없음 '""' null; do
  setup
  [ "$sc" = 없음 ] || { jq --argjson v "$sc" '.deploy.swapCmd = $v' "$DEVFLOW_CONFIG" > "$T/c2" && mv "$T/c2" "$DEVFLOW_CONFIG"; }
  run --skip-build
  check "swapCmd $sc: 종료 코드 0·jar 교체" '[ "$(code)" = 0 ] && [ "$(cat "$T/server/app.jar")" = jar-v2 ]'
  check "swapCmd $sc: jar 백업에 예전 내용" '[ "$(cat "$T/server"/app.jar.bak-* 2>/dev/null)" = jar-v1 ]'
  teardown
done

echo "(M2) jar 교체 단계 실패 — 기본 설정은 되돌리기 안내, 사용자 swapCmd 는 백업부터 확인하라고 안내"
setup
FAKE_INSTALL_FAIL_ON="app.jar" run --skip-build
check "기본 swapCmd: jar 교체 단계 안내·되돌리기 성공" '[ "$(code)" != 0 ] && grep -q "jar 교체 단계에서 실패" "$T/out" && ! grep -q "사용자 교체 명령" "$T/out" && rollback && rollback_ok && [ "$(cat "$T/server/app.jar")" = jar-v1 ]'
teardown
for wf in "" with_files; do
  setup $wf
  jq '.deploy.swapCmd = "sudo cp -p {remote} {backup}; sudo install -o {owner} -g {owner} -m 644 {tmp} {remote}"' "$DEVFLOW_CONFIG" > "$T/c2" && mv "$T/c2" "$DEVFLOW_CONFIG"
  FAKE_CP_FAIL_ON="app.jar.bak-" run --skip-build
  check "사용자 swapCmd 실패(${wf:-files 없음}): 종료 코드 0 아님·jar 그대로" '[ "$(code)" != 0 ] && [ "$(cat "$T/server/app.jar")" = jar-v1 ]'
  check "사용자 swapCmd 실패(${wf:-files 없음}): 백업부터 확인하라는 안내" 'grep -q "사용자 교체 명령 단계에서 실패 — 백업 파일이 온전한지 먼저 확인한 뒤 되돌리기: ssh " "$T/out"'
  check "사용자 swapCmd 실패(${wf:-files 없음}): 바로 되돌리라는 jar 교체 안내 없음" '! grep -q "jar 교체 단계에서 실패" "$T/out"'
  teardown
done

echo "(g) 원격 경로 검사"
setup with_files "/opt/app/../etc"
run --dry-run
check "'..' 거부" '[ "$(code)" != 0 ] && grep -q "\.\." "$T/out" && [ ! -s "$FAKE_LOG/ssh.log" ]'
teardown
setup with_files "opt/pipeline-test"
run --skip-build
check "상대 경로 거부(서버 접속 전)" '[ "$(code)" != 0 ] && [ ! -s "$FAKE_LOG/ssh.log" ] && [ ! -s "$FAKE_LOG/scp.log" ]'
teardown

rm -rf "$FAKEBIN"
echo; echo "통과 $PASS · 실패 $FAIL"
[ "$FAIL" = 0 ]
