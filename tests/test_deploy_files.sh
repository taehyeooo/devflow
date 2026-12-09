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
[ -n "${FAKE_SSH_FAIL:-}" ] && { echo "ssh: connect: refused" >&2; exit 255; }
exec bash -c "$*"
EOF
cat > "$FAKEBIN/scp" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do case "$1" in -i|-o) shift 2 ;; -*) shift ;; *) break ;; esac; done
src=$1; dst=${2#*:}
printf '%s\n' "$dst" >> "$FAKE_LOG/scp.log"
cp "$src" "$dst"
if [ -n "${FAKE_CORRUPT_TAR:-}" ] && [[ $dst == *.tar ]]; then   # 전송 중 파일 하나가 깨진 것처럼
  d=$(mktemp -d); tar -xf "$dst" -C "$d"
  f=$(find "$d" -type f | sort | head -1); echo "# 깨짐" >> "$f"
  (cd "$d" && COPYFILE_DISABLE=1 tar -cf "$dst" .); rm -rf "$d"
fi
EOF
cat > "$FAKEBIN/sudo" <<'EOF'
#!/usr/bin/env bash
exec "$@"
EOF
cat > "$FAKEBIN/install" <<'EOF'
#!/usr/bin/env bash
# -o/-g 는 버리고(로컬 사용자로) 나머지는 진짜 install 로
a=(); while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done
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
chmod +x "$FAKEBIN"/*
export PATH="$FAKEBIN:$PATH"

# ---------- 환경 하나 만들기 ----------
# setup [with_files] [remote 덮어쓰기]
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
teardown() { rm -f "/tmp/devflow-$(git -C "$REPO" rev-parse --short HEAD).jar"; rm -rf "$T"; }
run() { (cd "$REPO" && bash "$DEPLOY" "$@") > "$T/out" 2>&1; echo $? > "$T/code"; }
code() { cat "$T/code"; }
norm() { sed -E 's/bak-[0-9]{8}-[0-9]{6}/bak-STAMP/g; s/^\[[0-9:]+\]/[T]/; s/-[0-9]{8}-[0-9]{6}-files/-STAMP-files/g' "$@"; }

echo "(a) files 없으면 예전과 같은 흐름"
setup
OLD="$T/old"; mkdir -p "$OLD"
git -C "$ROOT" show main:scripts/deploy.sh > "$OLD/deploy.sh"; cp "$ROOT/scripts/config.sh" "$ROOT/scripts/report_html.py" "$OLD/"
(cd "$REPO" && bash "$OLD/deploy.sh" --skip-build) > "$T/old.out" 2>&1; echo $? > "$T/old.code"
mv "$FAKE_LOG/ssh.log" "$T/old.ssh"; mv "$FAKE_LOG/scp.log" "$T/old.scp"; echo "jar-v1" > "$T/server/app.jar"
run --skip-build
check "종료 코드 0" '[ "$(code)" = 0 ]'
check "ssh 명령이 예전과 같음" 'diff <(norm "$T/old.ssh") <(norm "$FAKE_LOG/ssh.log") >/dev/null'
check "scp 전송이 예전과 같음(jar 하나)" 'diff "$T/old.scp" "$FAKE_LOG/scp.log" >/dev/null'
check "출력이 예전과 같음(시각·초 제외)" 'diff <(norm "$T/old.out" | sed -E "s/[0-9]+초/N초/g; s/리포트: .*//") <(norm "$T/out" | sed -E "s/[0-9]+초/N초/g; s/리포트: .*//") >/dev/null'
check "기록에 files 항목 없음" '! tail -1 "$T/home/deploys.log" | jq -e "has(\"files\")" >/dev/null'
(cd "$REPO" && bash "$OLD/deploy.sh" --dry-run) > "$T/old.dry" 2>&1; run --dry-run
check "dry-run 출력이 예전과 같음" 'diff <(norm "$T/old.dry") <(norm "$T/out") >/dev/null'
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
check "임시 파일 정리됨" '! ls /tmp | grep -q "devflow-.*-files"'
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
