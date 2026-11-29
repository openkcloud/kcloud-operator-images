#!/usr/bin/env bash
# ============================================================
# install-flow_test.sh: Furiosa entrypoint.sh 설치 분기의 호스트 호출 시험 — 빌드 의존 설치, 종료 코드(4), needrestart 환경
# 상세: 함수 정의만 source(ENTRYPOINT_LIB_ONLY=1)하고, 실행부의 설치 분기(SKIP_INSTALL=0 블록)는 sed 로 뽑아 가짜 호스트(ns)로
#       production 과 같은 set -euo pipefail 서브셸에서 돌린다. needrestart 환경은 가짜 apt-get·dpkg 가 자기 프로세스의 환경을
#       기록해 확인한다. 호스트에는 아무것도 하지 않는 순수 bash 시험이다.
# 생성일: 2026-11-29
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 변수 대입은 source 한 entrypoint.sh 의 함수·블록이 읽는다(이 파일에선 미참조로 보인다).
set -uo pipefail
# 설치 분기 본문을 이 기계에서 bash 로 돌리므로 root 로는 실행하지 않는다 — 본문이 잘못 바뀌면 실제 apt·dpkg 를 부를 수 있다.
[[ "$(id -u)" -ne 0 ]] || { echo "REFUSE: root 로 실행하지 않는다 — 일반 사용자로 실행한다" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +e

# 실행부의 설치 분기: `if [[ "${SKIP_INSTALL}" -eq 0 ]]; then` 부터 hold 재적용 주석 앞까지.
install_block="$(sed -n '/^if \[\[ "\${SKIP_INSTALL}" -eq 0 \]\]; then$/,/^# hold 재적용은 설치 분기/p' "$ep" | sed '$d')"
[[ "$install_block" == *"apt-get update"* && "$install_block" == *"apt_lock_wait_and_fix"* ]] \
  || { echo "FAIL: 설치 분기 블록을 못 뽑았다"; exit 1; }

# run_install: 설치 분기를 가짜 호스트로 돌린다. 시나리오는 호출 앞의 환경 변수로 준다(생략하면 모두 성공, 호스트에 헤더 디렉터리 없음).
#   DRIVER_VERSION    : 정책 버전(없으면 미지정)
#   DEPS_RC           : build-essential·헤더 설치(apt-get install) 응답
#   EXTRA_RC          : linux-modules-extra 가 든 apt-get install 응답 — apt 는 패키지 하나가 없으면 트랜잭션 전체를 거부하므로
#                       그 패키지가 든 호출은 헤더가 함께 있어도 실패하고 아무것도 설치하지 않는다
#   HEADERS_DIR_RC    : [ -d /lib/modules/<커널>/build ] 응답(0 이면 호스트에 빌드 디렉터리 있음)
#   INSTALL_RC        : 드라이버 패키지 apt-get install 응답
#   PREBUILT_PRESENT  : 1 이면 이 커널용 사전 컴파일 .ko 동봉
#   LOCK_RC           : apt 잠금 대기(apt_lock_wait_and_fix) 반환
#   UPDATE_RC         : apt-get update 응답
#   STRICT_RC         : 오류 모드를 엄격히 한 update(판정 확인용) 응답, STRICT_OUT 은 그 출력(strict_update_out 이 실제 apt 처럼 나눠 낸다)
#   MADISON           : apt-cache madison <패키지> 출력(비면 저장소 목록에 패키지 없음)
#   OPT_PKGS          : 선택 패키지 목록(OPTIONAL_PKGS)
#   REAL_NS           : 1 이면 ns 가 명령을 가짜 도구($tmp/fakebin)로 실제 bash 에서 돌린다(환경 변수 전달 확인용)
# 호출 기록은 $calls, 출력은 $tmp/out, 종료 메시지는 $tmp/term, 헤더 설치가 성공한 호출이 있으면 $tmp/headers-installed 가 생긴다.
# strict_update_out: 가짜 엄격한 update 의 출력(STRICT_OUT)을 실제 apt 처럼 낸다 — W:·E: 줄(경고·오류)은 stderr, 나머지(Hit:·Err: 진행 줄)는 stdout.
strict_update_out() {
  local l
  while IFS= read -r l; do
    if [[ "$l" == [WE]:* ]]; then printf '%s\n' "$l" >&2; else printf '%s\n' "$l"; fi
  done <<< "${STRICT_OUT-}"
}
run_install() {
  : > "$calls"; : > "$tmp/term"; rm -f "$tmp/headers-installed"
  ( set -euo pipefail
    PKG=furiosa-driver-warboy; MODEL=warboy; KVER=5.15.0-test; SKIP_INSTALL=0; TERMINATION_LOG="$tmp/term"
    HOLD_PKGS="furiosa-driver-warboy"; EXTRA_PKGS="furiosa-libnux"; OPTIONAL_PKGS="${OPT_PKGS:-}"
    setup_apt_source() { :; }
    apt_lock_wait_and_fix() { return "${LOCK_RC:-0}"; }
    pkg_version() { printf '%s' "${DRIVER_VERSION:-}"; }
    select_prebuilt_dir() { [[ "${PREBUILT_PRESENT:-0}" == 1 ]]; }
    ns() {
      echo "$*" >> "$calls"
      if [[ "${REAL_NS:-0}" == 1 ]]; then PATH="$tmp/fakebin:$PATH" bash -c "$*"; return; fi
      case "$*" in
        *"apt-get install"*"linux-modules-extra-"*) return "${EXTRA_RC:-0}" ;;
        *"apt-get install"*"linux-headers-"*) [[ "${DEPS_RC:-0}" -ne 0 ]] || : > "$tmp/headers-installed"; return "${DEPS_RC:-0}" ;;
        *"apt-get install"*) return "${INSTALL_RC:-0}" ;;
        "[ -d /lib/modules/"*"/build ]") return "${HEADERS_DIR_RC:-1}" ;;
        "apt-get update") return "${UPDATE_RC:-0}" ;;
        "LC_ALL=C apt-get -o APT::Update::Error-Mode=any update") strict_update_out; return "${STRICT_RC:-0}" ;;
        "apt-cache madison "*) printf '%s\n' "${MADISON-}"; return 0 ;;
      esac
      return 0
    }
    eval "$install_block" ) > "$tmp/out" 2>&1
}
# 호출 기록에서 앞의 환경 변수 지정(DEBIAN_FRONTEND=… 등)을 뗀 명령만 낸다.
plain_calls() { sed -E 's/^([A-Za-z_]+=[^ ]* )+//' "$calls"; }
line_of() { plain_calls | grep -nxF -- "$1" | head -n1 | cut -d: -f1; }

# 가짜 호스트 도구(PATH 앞): apt-get·dpkg 는 불린 인자와 그 프로세스의 환경(DEBIAN_FRONTEND·NEEDRESTART_*)을 $ENV_LOG 에 남긴다.
mkdir -p "$tmp/fakebin"; export ENV_LOG="$tmp/envlog"
for t in apt-get dpkg; do
  cat > "$tmp/fakebin/$t" <<'EOF'
#!/usr/bin/env bash
echo "$(basename "$0") $* | DEBIAN_FRONTEND=${DEBIAN_FRONTEND-unset} NEEDRESTART_SUSPEND=${NEEDRESTART_SUSPEND-unset} NEEDRESTART_MODE=${NEEDRESTART_MODE-unset}" >> "$ENV_LOG"
[[ "$*" != *"${APT_FAIL_PATTERN:-@@none@@}"* ]]
EOF
done
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${MADISON-}"\n' > "$tmp/fakebin/apt-cache"
for t in apt-mark dkms rm; do printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/fakebin/$t"; done
printf '#!/usr/bin/env bash\necho 5.15.0-test\n' > "$tmp/fakebin/uname"
printf '#!/usr/bin/env bash\nexec bash -c "${@: -1}"\n' > "$tmp/fakebin/nsenter"
chmod +x "$tmp/fakebin/"*

# (8) 빌드 의존 설치: 필수(build-essential·헤더)와 선택(modules-extra)을 따로 설치한다.
want_req='apt-get install -y build-essential linux-headers-5.15.0-test'
want_opt='apt-get install -y linux-modules-extra-5.15.0-test'
# (8a) 기본: 필수 → 선택 → 드라이버 순서의 별개 호출. 필수 호출에는 modules-extra 가 없다.
DRIVER_VERSION=1.9.9-3 run_install; rc=$?
r="$(line_of "$want_req")"; o="$(line_of "$want_opt")"; d="$(line_of 'apt-get install -y --allow-downgrades furiosa-driver-warboy=1.9.9-3 furiosa-libnux')"
[[ "$rc" -eq 0 && -n "$r" && -n "$o" && -n "$d" && "$r" -lt "$o" && "$o" -lt "$d" ]] \
  || { echo "FAIL case8a: rc=$rc 순서 필수=$r 선택=$o 드라이버=$d calls=$(plain_calls) out=$(cat "$tmp/out")"; exit 1; }
# (8b) modules-extra 가 저장소에 없어도(noble 7.0 커널) 헤더는 설치되고 설치는 계속된다. 경고만 남는다.
DRIVER_VERSION=1.9.9-3 EXTRA_RC=100 run_install; rc=$?
[[ "$rc" -eq 0 && -e "$tmp/headers-installed" && -n "$(line_of 'apt-get install -y --allow-downgrades furiosa-driver-warboy=1.9.9-3 furiosa-libnux')" ]] \
  && grep -q '^\[WARN\] linux-modules-extra-5.15.0-test' "$tmp/out" \
  || { echo "FAIL case8b: rc=$rc headers=$([[ -e $tmp/headers-installed ]] && echo yes || echo no) out=$(cat "$tmp/out")"; exit 1; }
# (8c) 필수 설치가 실패하고 호스트에 빌드 디렉터리도 없으면 DKMS 로 빌드할 수 없으므로 드라이버 설치 전에 1 로 끝낸다.
DRIVER_VERSION=1.9.9-3 DEPS_RC=100 HEADERS_DIR_RC=1 run_install; rc=$?
[[ "$rc" -eq 1 && -z "$(line_of 'apt-get install -y --allow-downgrades furiosa-driver-warboy=1.9.9-3 furiosa-libnux')" ]] \
  && grep -q '^\[ERR\] linux-headers-5.15.0-test' "$tmp/out" \
  || { echo "FAIL case8c: rc=$rc out=$(cat "$tmp/out") calls=$(plain_calls)"; exit 1; }
# (8d) 필수 설치가 실패해도 호스트에 그 커널의 빌드 디렉터리가 이미 있으면 경고하고 계속한다.
DRIVER_VERSION=1.9.9-3 DEPS_RC=100 HEADERS_DIR_RC=0 run_install; rc=$?
[[ "$rc" -eq 0 && -n "$(line_of 'apt-get install -y --allow-downgrades furiosa-driver-warboy=1.9.9-3 furiosa-libnux')" ]] \
  && grep -q '^\[WARN\] build-essential' "$tmp/out" \
  || { echo "FAIL case8d: rc=$rc out=$(cat "$tmp/out")"; exit 1; }
# (8e) 이 커널용 사전 컴파일 .ko 가 동봉돼 있으면 빌드 의존을 설치하지 않는다.
DRIVER_VERSION=1.9.9-3 PREBUILT_PRESENT=1 run_install; rc=$?
[[ "$rc" -eq 0 && -z "$(line_of "$want_req")$(line_of "$want_opt")" ]] && ! grep -q 'linux-headers-\|build-essential' "$calls" \
  || { echo "FAIL case8e: rc=$rc calls=$(plain_calls)"; exit 1; }

# (9) check_driver_version_available: 정책 버전이 apt-cache madison 목록에 있는지 본다. 없으면 EXIT_VERSION_UNAVAILABLE(4).
# madison <패키지> <버전...>: apt-cache madison 형식(버전은 오른쪽 정렬)으로 낸다.
madison() { local p="$1" v; shift; for v in "$@"; do printf '%s |%11s | https://archive.furiosa.ai/ubuntu jammy/restricted amd64 Packages\n' "$p" "$v"; done; }
# chk <DRIVER_VERSION>: 서브셸에서 판정 함수를 production 과 같은 set -euo pipefail 로 돌린다. 목록은 호출 앞의 MAD(출력)·MAD_RC(응답),
#   엄격한 update 를 한 뒤의 목록은 MAD2(생략하면 MAD), 그 update 의 응답은 STRICT_RC, 출력은 STRICT_OUT.
chk() {
  : > "$calls"; : > "$tmp/term"; rm -f "$tmp/strict-done"
  ( set -euo pipefail
    PKG=furiosa-driver-warboy; DRIVER_VERSION="$1"; TERMINATION_LOG="$tmp/term"
    ns() {
      echo "$*" >> "$calls"
      case "$*" in
        "LC_ALL=C apt-get -o APT::Update::Error-Mode=any update") : > "$tmp/strict-done"; strict_update_out; return "${STRICT_RC:-0}" ;;
        "apt-cache madison "*)
          if [[ -e "$tmp/strict-done" ]]; then printf '%s\n' "${MAD2-${MAD-}}"; else printf '%s\n' "${MAD-}"; fi
          return "${MAD_RC:-0}" ;;
      esac
      return 0
    }
    check_driver_version_available ) > "$tmp/out" 2>&1
}
strict='apt-get -o APT::Update::Error-Mode=any update'; mad='apt-cache madison furiosa-driver-warboy'
archive="$(madison furiosa-driver-warboy 1.9.9-3 1.9.8-3 1.9.6-3 1.9.5-3 1.9.2-3 1.9.0-3 1.7.1-3 1.7.0-3)"
# (9a) 목록에 있는 버전: 0, 종료 메시지 없음, 목록은 한 번만 묻는다.
MAD="$archive" chk 1.9.9-3; rc=$?
[[ "$rc" -eq 0 && ! -s "$tmp/term" && "$(plain_calls)" == "$mad" ]] \
  || { echo "FAIL case9a: rc=$rc calls=$(plain_calls) out=$(cat "$tmp/out")"; exit 1; }
# (9b) 다른 버전만 있으면(archive 저장소에 없는 Warboy 1.9.11): 4. 종료 메시지와 stderr 에 패키지·요청 버전·저장소의 버전이 남는다.
MAD="$archive" chk 1.9.11; rc=$?
[[ "$rc" -eq 4 && "$(cat "$tmp/term")" == *"furiosa-driver-warboy 1.9.11"*"1.9.9-3"*"1.7.0-3"* \
   && "$(cat "$tmp/out")" == "[ERR] apt-get update 는 성공했지만 "*"furiosa-driver-warboy 1.9.11"* \
   && "$(plain_calls)" == "$(printf '%s\n' "$mad" "$strict" "$mad")" ]] \
  || { echo "FAIL case9b: rc=$rc term=$(cat "$tmp/term") out=$(cat "$tmp/out") calls=$(plain_calls)"; exit 1; }
# (9b2) 사유는 버전 목록 옆에 저장소 설정을 적는다 — Warboy 는 FURIOSA_APT_REPO 와 그 값(기본 archive), RNGD(APT_AUTH=anon)는 값과 무관하게 GAR 라
#       그 설정을 적지 않는다. 버전이 많아도(10개 + ...) 600 바이트 아래다.
many="$(madison furiosa-driver-warboy 1.9.21 1.9.20 1.9.19 1.9.18 1.9.17 1.9.16 1.9.15 1.9.14 1.9.13 1.9.12 1.9.11-1 1.9.10)"
for c in "|secret|FURIOSA_APT_REPO=archive" "gar|gar|FURIOSA_APT_REPO=gar" "archive|anon|RNGD 는 GAR"; do
  IFS='|' read -r r a want_repo <<< "$c"
  FURIOSA_APT_REPO="$r" APT_AUTH="$a" MAD="$many" chk 1.9.11; rc=$?
  term="$(cat "$tmp/term")"
  [[ "$rc" -eq 4 && "$term" == "저장소(${want_repo})에 furiosa-driver-warboy 1.9.11 버전이 없다(저장소의 버전: 1.9.21, "*"1.9.12, ...) — "* \
     && "$(printf '%s' "$term" | wc -c)" -lt 600 ]] || { echo "FAIL case9b2: [$c] rc=$rc $(printf '%s' "$term" | wc -c)B term=[$term]"; exit 1; }
  if [[ "$a" == anon ]]; then [[ "$term" != *FURIOSA_APT_REPO* ]]; else [[ "$term" == *"FURIOSA_APT_REPO(archive|gar)를 바꾼다" ]]; fi \
    || { echo "FAIL case9b2: [$c] 저장소 안내=[$term]"; exit 1; }
done
# (9c) 접두·부분 문자열은 같은 버전이 아니다(요청 1.9.1, 목록 1.9.10·1.9.11).
MAD="$(madison furiosa-driver-warboy 1.9.11 1.9.10)" chk 1.9.1; rc=$?
[[ "$rc" -eq 4 ]] || { echo "FAIL case9c: rc=$rc"; exit 1; }
# (9d) 목록이 비면(패키지가 색인에 없음 — 색인을 못 읽은 경우와 구분되지 않는다) 판정하지 않고 0. madison 실패도 같다.
MAD="" chk 1.9.11; rc=$?
[[ "$rc" -eq 0 && ! -s "$tmp/term" && "$(plain_calls)" == "$mad" ]] || { echo "FAIL case9d: rc=$rc calls=$(plain_calls)"; exit 1; }
MAD="" MAD_RC=100 chk 1.9.11; rc=$?
[[ "$rc" -eq 0 && ! -s "$tmp/term" ]] || { echo "FAIL case9d2: rc=$rc"; exit 1; }
# (9e) 버전 지정이 없으면 목록을 묻지도 않고 0.
MAD="$archive" chk ""; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" ]] || { echo "FAIL case9e: rc=$rc calls=$(plain_calls)"; exit 1; }
# (9f) 버전이 많아도 메시지에는 10개까지만 담는다.
MAD="$(madison furiosa-driver-warboy 1.9.21 1.9.20 1.9.19 1.9.18 1.9.17 1.9.16 1.9.15 1.9.14 1.9.13 1.9.12 1.9.11 1.9.10)" chk 9.9.9; rc=$?
[[ "$rc" -eq 4 && "$(cat "$tmp/term")" == *"1.9.21"*"1.9.12, ..."* && "$(cat "$tmp/term")" != *"1.9.11"* ]] \
  || { echo "FAIL case9f: rc=$rc term=$(cat "$tmp/term")"; exit 1; }

# (9g) 낡은 목록: 첫 목록에는 없지만 엄격한 update 로 갱신하니 요청 버전이 생겼으면 0(일시적 네트워크 실패로 4 를 내지 않는다).
MAD="$archive" MAD2="$(madison furiosa-driver-warboy 1.9.11 1.9.10 1.9.9-3)" chk 1.9.11; rc=$?
[[ "$rc" -eq 0 && ! -s "$tmp/term" && "$(plain_calls)" == "$(printf '%s\n' "$mad" "$strict" "$mad")" ]] \
  || { echo "FAIL case9g: rc=$rc calls=$(plain_calls) out=$(cat "$tmp/out")"; exit 1; }
# (9h) 엄격한 update 가 실패하면(목록을 다 갱신하지 못했다) 4 가 아니라 1 — 판정하지 못한 사유를 stderr 와 종료 메시지(operator 가 읽는 사유)에 같은
#      문장으로 남긴다.
why='저장소 목록을 모두 갱신하지 못해(일시적 네트워크 실패 등) furiosa-driver-warboy 1.9.11 버전의 유무를 판정하지 못한다'
MAD="$archive" STRICT_RC=100 chk 1.9.11; rc=$?
[[ "$rc" -eq 1 && "$(cat "$tmp/term")" == "$why" && "$(cat "$tmp/out")" == "[ERR] $why" && "$(plain_calls)" == "$(printf '%s\n' "$mad" "$strict")" ]] \
  || { echo "FAIL case9h: rc=$rc term=[$(cat "$tmp/term")] calls=$(plain_calls) out=$(cat "$tmp/out")"; exit 1; }

# (9i) 오류 모드 옵션을 모르는 apt(2.1.16 전 — Ubuntu 20.04 의 2.0.x)는 받기 실패에도 0 이다. 엄격한 update 가 0 이어도 출력에 받기 실패 문구가 있으면
#      4 가 아니라 1 — 사유는 9h 와 같다. W:·E: 줄은 실제 apt 처럼 stderr 로 온다(Err: 진행 줄만 stdout). 받기 실패가 없는 출력이면 종전대로
#      목록을 다시 본다(여전히 없으면 4).
for so in "W: Failed to fetch http://asia-northeast3-apt.pkg.dev/projects/furiosa-ai/dists/warboy-focal/InRelease  Could not resolve 'asia-northeast3-apt.pkg.dev'" \
          "E: Failed to fetch https://archive.furiosa.ai/ubuntu/dists/focal/InRelease  503  Service Unavailable" \
          "W: Some index files failed to download. They have been ignored, or old ones used instead." "Err:5 https://archive.furiosa.ai/ubuntu focal InRelease"; do
  MAD="$archive" STRICT_OUT="$so" chk 1.9.11; rc=$?
  [[ "$rc" -eq 1 && "$(cat "$tmp/term")" == "$why" && "$(cat "$tmp/out")" == "[ERR] $why" && "$(plain_calls)" == "$(printf '%s\n' "$mad" "$strict")" ]] \
    || { echo "FAIL case9i: [$so] rc=$rc term=$(cat "$tmp/term") out=$(cat "$tmp/out")"; exit 1; }
done
MAD="$archive" STRICT_OUT=$'Hit:1 https://archive.furiosa.ai/ubuntu focal InRelease\nReading package lists...' chk 1.9.11; rc=$?
[[ "$rc" -eq 4 && -s "$tmp/term" ]] || { echo "FAIL case9i: 받기 실패 없는 출력 rc=$rc (4 기대)"; exit 1; }

# (10) 설치 분기의 종료 코드: 4 는 update 가 성공한 뒤 버전이 없을 때만. 호스트 명령이 4 로 끝나도 그대로 내지 않는다.
# (10a) update 가 실패하면(응답 100, 호스트 명령이 4 여도) 1 — 버전 판정·설치를 하지 않는다. 목록에 요청 버전이 없어도 update 실패가 앞선다.
for urc in 100 4; do
  DRIVER_VERSION=1.9.11 UPDATE_RC=$urc MADISON="$archive" run_install; rc=$?
  [[ "$rc" -eq 1 ]] && ! grep -qE 'apt-cache madison|apt-get install' "$calls" && [[ "$(grep -c 'update' "$calls")" -eq 1 ]] \
    && [[ "$(cat "$tmp/out")" == *"[ERR] apt-get update 실패"* ]] \
    || { echo "FAIL case10a: update=$urc rc=$rc calls=$(plain_calls) out=$(cat "$tmp/out")"; exit 1; }
done
# (10b) update 성공 + 저장소에 요청 버전이 없으면 4. 노드를 건드리기 전(apt-get install·apt-mark 전)에 끝내고 종료 메시지를 남긴다.
DRIVER_VERSION=1.9.11 MADISON="$archive" run_install; rc=$?
[[ "$rc" -eq 4 ]] && ! grep -qE 'apt-get install|apt-mark' "$calls" && [[ "$(cat "$tmp/term")" == *"furiosa-driver-warboy 1.9.11"* ]] \
  || { echo "FAIL case10b: rc=$rc calls=$(plain_calls) term=$(cat "$tmp/term")"; exit 1; }
# (10h) 판정 확인용 엄격한 update 가 실패하면 1 — 설치하지 않는다.
DRIVER_VERSION=1.9.11 MADISON="$archive" STRICT_RC=100 run_install; rc=$?
[[ "$rc" -eq 1 ]] && ! grep -qE 'apt-get install|apt-mark' "$calls" && [[ "$(cat "$tmp/out")" == *"[ERR] 저장소 목록을 모두 갱신하지 못해"* ]] \
  || { echo "FAIL case10h: rc=$rc calls=$(plain_calls) out=$(cat "$tmp/out")"; exit 1; }
# (10c) 요청 버전이 목록에 있으면 설치까지 가고 0. 순서는 update → 목록 → 설치.
DRIVER_VERSION=1.9.9-3 MADISON="$archive" run_install; rc=$?
u="$(line_of 'apt-get update')"; m="$(line_of 'apt-cache madison furiosa-driver-warboy')"
d="$(line_of 'apt-get install -y --allow-downgrades furiosa-driver-warboy=1.9.9-3 furiosa-libnux')"
[[ "$rc" -eq 0 && -n "$u" && -n "$m" && -n "$d" && "$u" -lt "$m" && "$m" -lt "$d" ]] \
  || { echo "FAIL case10c: rc=$rc update=$u madison=$m install=$d calls=$(plain_calls)"; exit 1; }
# (10d) 버전 지정이 없으면 목록을 묻지 않고 버전 없이 설치한다.
DRIVER_VERSION="" MADISON="$archive" run_install; rc=$?
[[ "$rc" -eq 0 && -n "$(line_of 'apt-get install -y furiosa-driver-warboy furiosa-libnux')" ]] && ! grep -q 'apt-cache madison' "$calls" \
  || { echo "FAIL case10d: rc=$rc calls=$(plain_calls)"; exit 1; }
# (10e) 목록에 패키지가 전혀 없으면(판정 불가) 4 가 아니라 설치 단계로 가고, 거기서 apt 가 실패하면 1.
DRIVER_VERSION=1.9.11 MADISON="" INSTALL_RC=100 run_install; rc=$?
[[ "$rc" -eq 1 && -n "$(line_of 'apt-get install -y --allow-downgrades furiosa-driver-warboy=1.9.11 furiosa-libnux')" ]] \
  || { echo "FAIL case10e: rc=$rc calls=$(plain_calls)"; exit 1; }
# (10f) 드라이버 설치 호출이 4 나 100 으로 끝나도(버전 지정·미지정 모두) 그대로 내지 않고 1.
for irc in 4 100; do
  for v in 1.9.9-3 ""; do
    DRIVER_VERSION="$v" MADISON="$archive" INSTALL_RC=$irc run_install; rc=$?
    [[ "$rc" -eq 1 && "$(cat "$tmp/out")" == *"[ERR] furiosa-driver-warboy"*" 설치 실패"* ]] \
      || { echo "FAIL case10f: install=$irc 버전=[$v] rc=$rc out=$(cat "$tmp/out")"; exit 1; }
  done
done
# (10g) 잠금 대기 실패는 1 — update 를 부르지 않는다.
DRIVER_VERSION=1.9.9-3 LOCK_RC=1 run_install; rc=$?
[[ "$rc" -eq 1 ]] && ! grep -q 'apt-get update' "$calls" || { echo "FAIL case10g: rc=$rc calls=$(plain_calls)"; exit 1; }

# (11) 서명 키 받기 실패는 1. 호스트 명령의 종료 상태 4(wget 의 네트워크 실패)가 종료 코드가 되지 않는다.
mkdir -p "$tmp/work"
# (11a) wget 이 4 로 끝나고 gpg 는 받은 만큼 성공해도(파이프라인 상태를 그대로 두면 4) 1.
( set -euo pipefail; wget() { printf 'PARTIAL'; return 4; }; gpg() { cat; }; fetch_archive_key "$tmp/work" ) > "$tmp/out" 2>&1; rc=$?
[[ "$rc" -eq 1 && "$(cat "$tmp/out")" == *"[ERR] Furiosa 공개 키 fetch 실패"* ]] || { echo "FAIL case11a: rc=$rc out=$(cat "$tmp/out")"; exit 1; }
# (11b) 정상이면 키 파일을 만들고 0.
( set -euo pipefail; wget() { printf 'PUBKEY'; }; gpg() { cat; }; fetch_archive_key "$tmp/work" ) > "$tmp/out" 2>&1; rc=$?
[[ "$rc" -eq 0 && "$(cat "$tmp/work/furiosa-apt-key.gpg")" == PUBKEY ]] || { echo "FAIL case11b: rc=$rc out=$(cat "$tmp/out")"; exit 1; }
# (11c) GAR 키도 curl 이 4 로 끝나면 1.
( set -euo pipefail; curl() { return 4; }; gpg() { cat; }; fetch_gar_key "$tmp/work" ) > "$tmp/out" 2>&1; rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case11c: rc=$rc out=$(cat "$tmp/out")"; exit 1; }
# (11d) 실행 파일에 단독 wget·curl 문장이 없다(있으면 set -e 로 그 상태가 그대로 종료 코드가 된다).
! grep -nE '^[[:space:]]*(wget|curl)[[:space:]]' "$ep" || { echo "FAIL case11d: 단독 wget·curl 문장"; exit 1; }

# (12) 종료 코드 정의와 문서: EXIT_VERSION_UNAVAILABLE=4, 머리 주석에 종료 상태 설명, 4 를 내는 곳은 판정 함수 한 곳뿐.
[[ "$EXIT_VERSION_UNAVAILABLE" == 4 ]] || { echo "FAIL case12a: EXIT_VERSION_UNAVAILABLE=$EXIT_VERSION_UNAVAILABLE"; exit 1; }
header="$(sed -n '1,25p' "$ep")"
[[ "$header" == *"종료 상태"*"EXIT_VERSION_UNAVAILABLE"* && "$header" == *"0  "* && "$header" == *"1  "* ]] \
  || { echo "FAIL case12b: 머리 주석에 종료 상태 설명이 없다"; exit 1; }
[[ "$(grep -cF 'exit "${EXIT_VERSION_UNAVAILABLE}"' "$ep")" == 1 && "$(declare -f check_driver_version_available)" == *'exit "${EXIT_VERSION_UNAVAILABLE}"'* ]] \
  && ! grep -nE '^[^#]*([^[:alnum:]_]|^)exit 4([^0-9]|$)' "$ep" \
  || { echo "FAIL case12c: 4 를 내는 곳이 판정 함수 한 곳이 아니다"; exit 1; }

# (13) needrestart: 호스트에서 패키지를 설치·설정·제거하는 명령은 환경에 NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l 를 둔다.
# (13a) 정적 확인: 설치기 스크립트(시험 제외)의 apt-get install·remove·purge·upgrade 와 dpkg --configure·-i 등 줄(주석·echo 제외)이 모두 두 값을 갖는다.
nr_scan=""
for f in "$here"/*.sh; do
  [[ "$f" == *_test.sh ]] && continue
  nr_scan+="$(grep -HnE '(apt-get|apt)[[:space:]].*(install|remove|purge|dist-upgrade|upgrade|autoremove)|dpkg[[:space:]]+(--configure|-i|--install|-r|--remove|-P|--purge)' "$f" \
    | grep -vE ':[0-9]+:[[:space:]]*(#|echo|printf)' || true)"$'\n'
done
n_scan="$(grep -c . <<<"$nr_scan")"
bad="$(grep -vF 'NEEDRESTART_SUSPEND=1' <<<"$nr_scan" | grep . ; grep -vF 'NEEDRESTART_MODE=l' <<<"$nr_scan" | grep . ; true)"
# 8줄: entrypoint 의 apt-get install 5곳과 dpkg --configure 1곳, check-kernel-headers 의 apt-get install 2곳(스캔이 비어 통과하지 않게 하한을 둔다)
[[ "$n_scan" -ge 8 && -z "$bad" ]] || { echo "FAIL case13a: 줄=$n_scan 환경 없는 줄=[$bad]"; exit 1; }
# (13b) 동작 확인: 설치 분기의 apt-get install 이 실제 프로세스 환경에 DEBIAN_FRONTEND·NEEDRESTART_* 를 받는다(버전 지정·미지정, 선택 패키지 포함).
want_env='DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l'
: > "$ENV_LOG"
DRIVER_VERSION=1.9.9-3 OPT_PKGS="furiosa-compiler" REAL_NS=1 run_install; rc=$?
installs="$(grep '^apt-get install ' "$ENV_LOG")"
bad="$(grep -vF " | $want_env" <<<"$installs")"
# 4번: 필수 의존, modules-extra, 드라이버(버전 지정), 선택 패키지
[[ "$rc" -eq 0 && "$(grep -c . <<<"$installs")" -eq 4 && -z "$bad" ]] \
  || { echo "FAIL case13b: rc=$rc 환경 없는 호출=[$bad] 로그=$(cat "$ENV_LOG") out=$(cat "$tmp/out")"; exit 1; }
: > "$ENV_LOG"
DRIVER_VERSION="" REAL_NS=1 run_install; rc=$?
installs="$(grep '^apt-get install ' "$ENV_LOG")"
bad="$(grep -vF " | $want_env" <<<"$installs")"
# 3번: 필수 의존, modules-extra, 드라이버(버전 미지정)
[[ "$rc" -eq 0 && "$(grep -c . <<<"$installs")" -eq 3 && -z "$bad" ]] \
  || { echo "FAIL case13c: rc=$rc 환경 없는 호출=[$bad] 로그=$(cat "$ENV_LOG")"; exit 1; }
# (13d) 헤더 확인 initContainer 스크립트(check-kernel-headers.sh)도 같다 — 첫 설치가 실패해 대체 설치로 넘어가는 경로까지.
: > "$ENV_LOG"
( PATH="$tmp/fakebin:$PATH" APT_FAIL_PATTERN="linux-headers-5.15.0-test" bash "$here/check-kernel-headers.sh" ) > "$tmp/out" 2>&1; rc=$?
installs="$(grep '^apt-get install ' "$ENV_LOG")"
bad="$(grep -vF " | $want_env" <<<"$installs")"
[[ "$rc" -eq 0 && "$(grep -c . <<<"$installs")" -eq 2 && "$installs" == *"linux-headers-generic"* && -z "$bad" ]] \
  || { echo "FAIL case13d: rc=$rc 환경 없는 호출=[$bad] 로그=$(cat "$ENV_LOG") out=$(cat "$tmp/out")"; exit 1; }

# (16) 호스트 스크립트 본문을 이 기계에서 돌리는 시험은 root 로 실행하면 거부한다(id -u 가 0 을 답하는 가짜 id 를 PATH 앞에 두고 확인).
#      거부가 빠진 시험을 다시 부르면 이 사례가 끝없이 중첩되므로, 확인용 실행에는 ROOT_GUARD_PROBE 를 주어 이 사례를 건너뛴다.
if [[ -z "${ROOT_GUARD_PROBE:-}" ]]; then
  mkdir -p "$tmp/rootbin"
  printf '#!/usr/bin/env bash\nif [[ "$1" == -u ]]; then echo 0; else exec /usr/bin/id "$@"; fi\n' > "$tmp/rootbin/id"; chmod +x "$tmp/rootbin/id"
  for t in host-apt_test.sh install-flow_test.sh; do
    out="$(ROOT_GUARD_PROBE=1 PATH="$tmp/rootbin:$PATH" bash "$here/$t" 2>&1)"; rc=$?
    [[ "$rc" -eq 1 && "$out" == "REFUSE: "* ]] || { echo "FAIL case16: $t 가 root 에서 거부하지 않는다 rc=$rc out=[${out:0:200}]"; exit 1; }
  done
fi

echo "PASS: install-flow_test"
