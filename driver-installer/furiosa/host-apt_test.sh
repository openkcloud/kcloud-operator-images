#!/usr/bin/env bash
# ============================================================
# host-apt_test.sh: Furiosa entrypoint.sh 의 호스트 apt 사용 시험 — 잠금 대기, DKMS 빌드 범위, APT 저장소(FURIOSA_APT_REPO)
# 상세: 함수 정의만 source(ENTRYPOINT_LIB_ONLY=1)한다. apt_lock_wait_and_fix 의 실제 본문을 가짜 fuser·ps·sleep·dpkg 로
#       로컬에서 돌려 시간 제한·사유(잡은 프로세스)·세 잠금 파일 각각의 대기·잠금을 지우거나 apt 를 멈추지 않는지 보고,
#       root 로 실행하면 거부한다(본문을 이 기계에서 그대로 돌리므로). DKMS 빌드 블록(실행부)은
#       sed 로 뽑아 eval 해 이 드라이버 모듈만 빌드하는지 본다. 저장소 등록은 ns·curl·gpg 를 가짜로 두고 호스트에 쓰는 파일
#       내용을 임시 디렉터리에 받아 본다. host 접촉 없이 도는 순수 bash 시험이다.
# 생성일: 2026-11-29
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 변수 대입은 source 한 entrypoint.sh 의 함수·블록이 읽는다(이 파일에선 미참조로 보인다).
set -uo pipefail
# 호스트 스크립트 본문을 이 기계에서 그대로 돌리므로 root 로는 실행하지 않는다 — 본문이 잘못 바뀌면 실제 잠금 파일을 지울 수 있다.
[[ "$(id -u)" -ne 0 ]] || { echo "REFUSE: root 로 실행하지 않는다 — 일반 사용자로 실행한다" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +e

# 가짜 호스트 도구: fuser 는 BUSY_FILES(공백으로 구분한 경로)에 든 파일이 인자에 있을 때만 그 파일을 pid 4242 가 잡은 것으로 답한다
# (여러 파일 중 하나만 잡혀도 0, 하나도 없으면 1 — 실제 fuser 와 같다). sleep 은 기다리지 않고 횟수만 세며, dpkg·systemctl 은 불린
# 인자를 남긴다.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/fuser" <<'EOF'
#!/usr/bin/env bash
rc=1
for f in "$@"; do
  case " $BUSY_FILES " in *" $f "*) echo " 4242"; rc=0 ;; esac
done
exit "$rc"
EOF
cat > "$tmp/bin/ps" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"-p 4242"* ]] && echo "   4242 unattended-upgr"
EOF
cat > "$tmp/bin/sleep" <<'EOF'
#!/usr/bin/env bash
n="$(cat "$SLEEP_COUNT" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$SLEEP_COUNT"
EOF
printf '#!/usr/bin/env bash\necho "systemctl $*" >> "$TOOL_CALLS"\n' > "$tmp/bin/systemctl"
# dpkg 는 불린 환경도 남긴다 — 설정 마무리(dpkg --configure)가 needrestart 를 멈추는 환경을 갖는지 본다.
printf '#!/usr/bin/env bash\necho "dpkg $*" >> "$TOOL_CALLS"\necho "NEEDRESTART_SUSPEND=${NEEDRESTART_SUSPEND-unset} NEEDRESTART_MODE=${NEEDRESTART_MODE-unset}" >> "$TOOL_ENV"\n' > "$tmp/bin/dpkg"
chmod +x "$tmp/bin/"*
export SLEEP_COUNT="$tmp/sleep.n" TOOL_CALLS="$tmp/tools" TOOL_ENV="$tmp/toolenv" BUSY_FILES=""
ns() { echo "$*" >> "$calls"; PATH="$tmp/bin:$PATH" bash -c "$*"; }
reset() { : > "$calls"; : > "$TOOL_CALLS"; : > "$TOOL_ENV"; rm -f "$SLEEP_COUNT"; }
count() { cat "$1" 2>/dev/null || echo 0; }

# 기다리는 잠금 파일 세 개. 시험이 직접 적어 두어(entrypoint.sh 의 목록을 읽지 않는다) 목록이 줄거나 바뀌면 아래 사례가 실패한다.
locks=(/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock)

# (1) 잠금이 비어 있으면 기다리지 않고 dpkg 설정을 마무리한 뒤 0. 그 dpkg 는 needrestart 를 멈추는 환경(NEEDRESTART_SUSPEND=1, MODE=l)을 갖는다.
reset; BUSY_FILES=""
rc=0; apt_lock_wait_and_fix >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$(count "$SLEEP_COUNT")" -eq 0 && "$(cat "$TOOL_CALLS")" == "dpkg --configure -a" \
   && "$(cat "$TOOL_ENV")" == "NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l" ]] \
  || { echo "FAIL case1: rc=$rc sleep=$(count "$SLEEP_COUNT") tools=$(cat "$TOOL_CALLS") env=$(cat "$TOOL_ENV")"; exit 1; }

# (2) 세 잠금이 계속 잡혀 있으면 30회(300초)에서 멈추고 1. 사유는 잡은 잠금과 프로세스다. dpkg·systemctl 을 부르지 않는다.
reset; BUSY_FILES="${locks[*]}"
rc=0; apt_lock_wait_and_fix >/dev/null 2>"$tmp/err" || rc=$?
[[ "$rc" -eq 1 && "$(count "$SLEEP_COUNT")" -eq 30 && ! -s "$TOOL_CALLS" ]] \
  || { echo "FAIL case2: rc=$rc sleep=$(count "$SLEEP_COUNT") tools=$(cat "$TOOL_CALLS")"; exit 1; }
[[ "$(cat "$tmp/err")" == "[ERR] "*"300초"*"/var/lib/dpkg/lock-frontend: 4242 unattended-upgr"* ]] || { echo "FAIL case2: 사유=[$(cat "$tmp/err")]"; exit 1; }

# (2b) 잠금 파일 하나만 잡혀 있어도 그 하나 때문에 기다리고(세 파일 각각), 사유에는 그 파일만 나온다. 목록에서 파일이 빠지면 못 기다려 실패한다.
for l in "${locks[@]}"; do
  reset; BUSY_FILES="$l"
  rc=0; apt_lock_wait_and_fix >/dev/null 2>"$tmp/err" || rc=$?
  [[ "$rc" -eq 1 && "$(count "$SLEEP_COUNT")" -eq 30 && ! -s "$TOOL_CALLS" ]] \
    && [[ "$(cat "$tmp/err")" == *"$l: 4242 unattended-upgr"* && "$(grep -o 4242 "$tmp/err" | wc -l)" -eq 1 ]] \
    || { echo "FAIL case2b: 잠금 $l rc=$rc sleep=$(count "$SLEEP_COUNT") err=[$(cat "$tmp/err")]"; exit 1; }
done
# (2c) 기다리는 목록 밖의 파일이 잡혀 있으면 기다리지 않고 설정을 마무리한다.
reset; BUSY_FILES="/var/lib/other/lock"
rc=0; apt_lock_wait_and_fix >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$(count "$SLEEP_COUNT")" -eq 0 && "$(cat "$TOOL_CALLS")" == "dpkg --configure -a" ]] \
  || { echo "FAIL case2c: rc=$rc sleep=$(count "$SLEEP_COUNT") tools=$(cat "$TOOL_CALLS")"; exit 1; }

# (3) 기다림은 잠금 파일을 지우지 않고 apt 작업을 멈추거나 죽이지 않는다 — 본문과 파일 전체에 그런 명령이 없다.
grep -qE 'systemctl|kill|rm ' <<< "$(declare -f apt_lock_wait_and_fix)" && { echo "FAIL case3: 기다림 본문에 금지 명령"; exit 1; }
if grep -nE '^[^#]*(systemctl (stop|kill)[^#]*apt|kill --kill-who|rm [^#]*(dpkg/lock|lists/lock|archives/lock))' "$ep"; then
  echo "FAIL case3: 설치기에 apt 정지·잠금 삭제가 남아 있다"; exit 1
fi

# (4) 실행부의 두 호출(설정 마무리·설치 전)은 기다림 실패를 사유와 함께 종료로 처리한다(호출이 단독 문장이면 set -e 가 사유 없이 끊는다).
[[ "$(grep -c 'apt_lock_wait_and_fix || { echo "\[ERR\]' "$ep")" == "2" ]] && ! grep -qE '^[[:space:]]*apt_lock_wait_and_fix[[:space:]]*$' "$ep" \
  || { echo "FAIL case4: 실행부 호출의 실패 처리가 두 곳이 아니다"; exit 1; }

# (5) DKMS 빌드는 이 드라이버 모듈 하나만(dkms install -m <PKG> -v <설치 버전> -k <커널>). autoinstall 은 쓰지 않는다.
block="$(sed -n '/^  # --- DKMS 빌드 확인 ---$/,/^  # 사전 의존 모듈/p' "$ep" | sed '$d')"
[[ "$block" == *"dkms status"* ]] || { echo "FAIL case5: DKMS 블록을 못 뽑았다"; exit 1; }
reset
rc=0; ( PKG=furiosa-driver-warboy; KVER=5.15.0-test
        ns() { echo "$*" >> "$calls"
               case "$*" in
                 "dkms status furiosa-driver-warboy 2>/dev/null") echo "furiosa-driver-warboy/1.9.9-3: added" ;;
                 *"dpkg-query -W -f='\${Version}' furiosa-driver-warboy"*) printf '1.9.9-3' ;;
               esac; return 0; }
        eval "$block" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 ]] && grep -qx 'dkms install -m furiosa-driver-warboy -v 1.9.9-3 -k 5.15.0-test' "$calls" && ! grep -q 'autoinstall' "$calls" \
  || { echo "FAIL case5: rc=$rc calls=$(cat "$calls")"; exit 1; }
if grep -nE '^[^#]*dkms autoinstall' "$ep" | grep -v 'echo'; then echo "FAIL case5: dkms autoinstall 이 남아 있다"; exit 1; fi

# (6) 모델 표의 저장소 선택: Warboy 는 FURIOSA_APT_REPO 가 gar 일 때만 GAR, 미지정·archive 는 archive.furiosa.ai(secret).
#     RNGD 는 값과 무관하게 GAR(anon). 받지 않는 값(대문자 포함)은 사유를 내고 끝낸다 — operator 도 소문자 gar 만 인정한다.
for c in "warboy - secret" "warboy archive secret" "warboy gar gar" "rngd gar anon" "rngd - anon"; do
  read -r m v want <<< "$c"
  got="$( [[ "$v" == - ]] && unset FURIOSA_APT_REPO || FURIOSA_APT_REPO="$v"; select_model "$m"; echo "$APT_AUTH" )"
  [[ "$got" == "$want" ]] || { echo "FAIL case6: $m FURIOSA_APT_REPO=$v → $got ($want 기대)"; exit 1; }
done
rc=0; out6="$( FURIOSA_APT_REPO=GAR; select_model warboy 2>&1 )" || rc=$?
[[ "$rc" -eq 1 && "$out6" == *"FURIOSA_APT_REPO=GAR"* ]] || { echo "FAIL case6: 받지 않는 값 rc=$rc out=[$out6]"; exit 1; }

# (7) 저장소 등록. 호스트에 쓰는 파일(ns 'cat >경로')은 임시 디렉터리에 받고, 키는 컨테이너의 curl·gpg 가짜가 만든다.
host="$tmp/host"
setup_case() {   # $1: 모델, $2: FURIOSA_APT_REPO, $3: codename
  rm -rf "$host" "$tmp/work"; mkdir -p "$host" "$tmp/work"; : > "$calls"; : > "$tmp/curl"
  ( codename_="$3"
    ns() { echo "$*" >> "$calls"
           case "$*" in
             *"/etc/os-release"*) echo "${codename_}" ;;
             "cat >"*) f="${*#cat >}"; mkdir -p "$host$(dirname "$f")"; cat > "$host$f" ;;
           esac; return 0; }
    curl() { echo "$*" >> "$tmp/curl"; printf 'PUBKEY'; }; gpg() { cat; }
    FURIOSA_APT_REPO="$2"; MODEL="$1"; select_model "$1"; setup_apt_source "$tmp/work" ) >"$tmp/out7" 2>&1
}
# (7a) Warboy + gar: warboy-<codename> 소스에 signed-by 키링, 키는 GAR 공개 키. /secrets 와 apt 인증 파일을 쓰지 않는다.
setup_case warboy gar jammy; rc=$?
want7='deb [arch=amd64 signed-by=/etc/apt/keyrings/furiosa-cloud.google.gpg] http://asia-northeast3-apt.pkg.dev/projects/furiosa-ai warboy-jammy main'
[[ "$rc" -eq 0 && "$(cat "$host/etc/apt/sources.list.d/furiosa.list" 2>/dev/null)" == "$want7" \
   && "$(cat "$host/etc/apt/keyrings/furiosa-cloud.google.gpg" 2>/dev/null)" == PUBKEY \
   && "$(cat "$tmp/curl")" == *"https://packages.cloud.google.com/apt/doc/apt-key.gpg"* && ! -e "$host/etc/apt/auth.conf.d" ]] \
  || { echo "FAIL case7a: rc=$rc list=[$(cat "$host/etc/apt/sources.list.d/furiosa.list" 2>/dev/null)] calls=$(cat "$calls") out=$(cat "$tmp/out7")"; exit 1; }
# (7b) codename 을 따른다(focal → warboy-focal).
setup_case warboy gar focal
grep -q ' warboy-focal main$' "$host/etc/apt/sources.list.d/furiosa.list" || { echo "FAIL case7b: $(cat "$host/etc/apt/sources.list.d/furiosa.list")"; exit 1; }
# (7c) RNGD 는 종전 그대로: <codename> 소스, 키는 trusted.gpg.d.
setup_case rngd gar jammy
[[ "$(cat "$host/etc/apt/sources.list.d/furiosa-rngd.list")" == 'deb [arch=amd64] http://asia-northeast3-apt.pkg.dev/projects/furiosa-ai jammy main' \
   && "$(cat "$host/etc/apt/trusted.gpg.d/furiosa-cloud.google.gpg")" == PUBKEY ]] || { echo "FAIL case7c: $(cat "$calls")"; exit 1; }
# (7d) Warboy + archive(기본)는 종전처럼 /secrets/furiosa.conf 가 없으면 끝낸다(이 시험 환경에 /secrets 가 있으면 건너뛴다).
if [[ ! -e /secrets/furiosa.conf ]]; then
  rc=0; setup_case warboy archive jammy || rc=$?
  [[ "$rc" -eq 1 && ! -e "$host/etc/apt/sources.list.d/furiosa.list" ]] && grep -q '/secrets/furiosa.conf not found' "$tmp/out7" \
    || { echo "FAIL case7d: rc=$rc out=$(cat "$tmp/out7")"; exit 1; }
fi

echo "PASS: host-apt_test"
