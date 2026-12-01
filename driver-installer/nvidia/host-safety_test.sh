#!/usr/bin/env bash
# ============================================================
# host-safety_test.sh: entrypoint.sh 가 호스트 dpkg/apt 잠금을 지우지 않고 기다리며, DKMS 는 nvidia 모듈만 빌드하고, 호스트 패키지 명령이
#   needrestart 의 서비스 재시작을 막는 환경으로 도는지 시험
# 상세: apt_wait 의 실제 본문을 가짜 fuser·ps·sleep 으로 로컬에서 돌려 시간 제한·사유(잡은 프로세스)를 보고, 설치 전 정리
#       블록·목록 갱신·고정 설치가 기다림 실패를 사유와 함께 끝내는지, DKMS 빌드가 autoinstall 이 아닌 nvidia 모듈 하나인지
#       본다. 가드 뒤 정의 부분은 실제 본문을 sed 로 뽑아 eval 한다. host 접촉 없이 도는 순수 bash 시험이다.
# 생성일: 2026-11-29 | 수정일: 2026-12-01
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 변수 대입은 source 한 entrypoint.sh 의 함수가 읽는다(이 파일에선 미참조로 보인다).
set -uo pipefail
# root 로 실행하면 거부한다(종료 1) — 가짜 ns 가 호스트 명령 문자열(잠금 대기 본문 등)을 이 기계의 셸로 실제 실행하므로, 잠금 파일 삭제 같은 회귀가 실제
#   파일을 지운다. 건너뛰기(종료 0)는 통과로 집계되므로 쓰지 않는다.
[[ "$(id -u)" -ne 0 ]] || { echo "REFUSE: root 로 실행하지 않는다 — 일반 사용자로 실행한다" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"; TERMINATION_LOG="$tmp/term"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +eE

# 가짜 호스트 도구: fuser 는 인자로 받은 파일 가운데 BUSY_FILES 에 든 잠금이 있을 때만, FUSER_BUSY 회 질의까지(always 면 늘) 잡힌
# 것으로 답한다. 파일 하나를 물으면 그 파일이 BUSY_FILES 에 있을 때 pid 4242 를 낸다. sleep 은 기다리지 않고 횟수만 센다.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/fuser" <<'EOF'
#!/usr/bin/env bash
n="$(cat "$FUSER_COUNT" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$FUSER_COUNT"
held=0
for f in "$@"; do [[ " ${BUSY_FILES} " == *" ${f} "* ]] && held=1; done
[[ "$held" -eq 1 ]] || exit 1
if [[ "$#" -eq 1 ]]; then echo " 4242"; exit 0; fi
[[ "$FUSER_BUSY" == always || "$n" -lt "$FUSER_BUSY" ]]
EOF
cat > "$tmp/bin/ps" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"-p 4242"* ]] && echo "   4242 unattended-upgr"
EOF
cat > "$tmp/bin/sleep" <<'EOF'
#!/usr/bin/env bash
n="$(cat "$SLEEP_COUNT" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$SLEEP_COUNT"
EOF
# dpkg-query 는 glob('nvidia-dkms*') 질의에 DKMS_LINES, 패키지 하나 질의에 DKMS_POLICY_LINES 를 그대로 낸다 — 실제 명령의 awk 필터가 이 출력을 거른다.
cat > "$tmp/bin/dpkg-query" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"nvidia-dkms*"*) printf '%b' "${DKMS_LINES}" ;; *) printf '%b' "${DKMS_POLICY_LINES:-}" ;; esac
EOF
chmod +x "$tmp/bin/"*
export FUSER_COUNT="$tmp/fuser.n" SLEEP_COUNT="$tmp/sleep.n" FUSER_BUSY=0 DKMS_LINES="" BUSY_FILES=/var/lib/dpkg/lock-frontend
host_ns() { echo "$*" >> "$calls"; PATH="$tmp/bin:$PATH" bash -c "$*"; }
reset() { : > "$calls"; : > "$TERMINATION_LOG"; rm -f "$FUSER_COUNT" "$SLEEP_COUNT"; APT_WAIT_MSG=""; INSTALL_FAIL_MSG=""; ns() { host_ns "$@"; }; }
count() { cat "$1" 2>/dev/null || echo 0; }

# (1) 잠금이 비어 있으면 기다리지 않고 0.
reset; FUSER_BUSY=0
rc=0; apt_wait >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$(count "$SLEEP_COUNT")" -eq 0 ]] || { echo "FAIL case1: rc=$rc sleep=$(count "$SLEEP_COUNT")"; exit 1; }

# (2) 세 번 잡혀 있다가 풀리면 세 번 기다린 뒤 0.
reset; FUSER_BUSY=3
rc=0; apt_wait >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$(count "$SLEEP_COUNT")" -eq 3 ]] || { echo "FAIL case2: rc=$rc sleep=$(count "$SLEEP_COUNT")"; exit 1; }

# (3) 계속 잡혀 있으면 180회(360초)에서 멈추고 1. 사유는 잡은 잠금과 프로세스다. 잠금 파일을 지우는 명령은 없다.
reset; FUSER_BUSY=always
rc=0; apt_wait >/dev/null 2>"$tmp/err" || rc=$?
[[ "$rc" -eq 1 && "$(count "$SLEEP_COUNT")" -eq 180 ]] || { echo "FAIL case3: rc=$rc sleep=$(count "$SLEEP_COUNT")"; exit 1; }
[[ "$APT_WAIT_MSG" == *"/var/lib/dpkg/lock-frontend: 4242 unattended-upgr"* && "$APT_WAIT_MSG" == *"360초"* ]] \
  || { echo "FAIL case3: 사유=[$APT_WAIT_MSG]"; exit 1; }
grep -q '4242 unattended-upgr' "$tmp/err" || { echo "FAIL case3: 오류 로그에 사유가 없다: $(cat "$tmp/err")"; exit 1; }
grep -qE '(^|[;&| ])rm ' "$calls" && { echo "FAIL case3: 기다림이 파일을 지운다: $(cat "$calls")"; exit 1; }
# (3b) 잠금 셋(lock-frontend·lock·lists/lock) 각각: 그 잠금만 잡혀 있어도 기다리고(두 번 뒤 0), 계속 잡혀 있으면 그 잠금을 사유로 1.
for l in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock; do
  reset; BUSY_FILES="$l"; FUSER_BUSY=2
  rc=0; apt_wait >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 0 && "$(count "$SLEEP_COUNT")" -eq 2 ]] || { echo "FAIL case3b: $l 만 잡힘 → rc=$rc sleep=$(count "$SLEEP_COUNT") (0·2 기대)"; exit 1; }
  reset; BUSY_FILES="$l"; FUSER_BUSY=always
  rc=0; apt_wait >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 1 && "$APT_WAIT_MSG" == *"$l: 4242 unattended-upgr"* ]] || { echo "FAIL case3b: $l 계속 잡힘 → rc=$rc 사유=[$APT_WAIT_MSG]"; exit 1; }
done
BUSY_FILES=/var/lib/dpkg/lock-frontend

# (4) 설치기 어디에서도 dpkg/apt 잠금 파일을 지우지 않는다(주석 밖의 rm … lock 이 없다).
if grep -nE '^[^#]*rm [^#]*(dpkg/lock|lists/lock|archives/lock)' "$ep"; then echo "FAIL case4: 잠금 파일 삭제가 남아 있다"; exit 1; fi

# (5) 설치 전 정리 블록(가드 뒤 실행부): 잠금을 기다리지 못하면 dpkg 설정 마무리 없이 사유를 종료 메시지에 남기고 1 로 끝난다.
#     기다림이 끝나면 다른 버전의 설정 미완료 NVIDIA 패키지를 정리하고(purge_unconfigured_nvidia_pkgs — unconfigured-purge_test.sh) 그 뒤에 dpkg --configure -a 를 한다.
#     dpkg 가 중단 상태면 첫 정리의 purge 가 실패하므로 마무리 바로 뒤에 한 번 더 정리한다.
block="$(sed -n '/^# --- PRE-INSTALL CLEANUP ---$/,/^# --- BASE TOOLS ---$/p' "$ep" | sed '$d')"
[[ "$block" == *"apt_wait"* ]] || { echo "FAIL case5: 설치 전 정리 블록을 못 뽑았다"; exit 1; }
reset
rc=0; ( ns() { echo "$*" >> "$calls"; }; apt_wait() { APT_WAIT_MSG="잠금 사유 X"; echo apt_wait >> "$calls"; return 1; }
        purge_unconfigured_nvidia_pkgs() { echo purge_unconfigured_nvidia_pkgs >> "$calls"; }
        eval "$block" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 && "$(cat "$TERMINATION_LOG")" == "잠금 사유 X" ]] && ! grep -q 'dpkg --configure\|purge_unconfigured' "$calls" \
  || { echo "FAIL case5a: rc=$rc term=$(cat "$TERMINATION_LOG") calls=$(cat "$calls")"; exit 1; }
reset
rc=0; ( ns() { echo "$*" >> "$calls"; }; apt_wait() { echo apt_wait >> "$calls"; return 0; }
        purge_unconfigured_nvidia_pkgs() { echo purge_unconfigured_nvidia_pkgs >> "$calls"; }
        eval "$block" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$(head -n1 "$calls")" == apt_wait && "$(sed -n 2p "$calls")" == purge_unconfigured_nvidia_pkgs \
   && "$(sed -n 3p "$calls")" == "${HOST_PKG_ENV} dpkg --configure -a 2>/dev/null || true" && "$(sed -n 4p "$calls")" == purge_unconfigured_nvidia_pkgs ]] \
  || { echo "FAIL case5b: rc=$rc calls=$(cat "$calls")"; exit 1; }

# (6) 목록 갱신: 잠금을 기다리지 못하면 apt-get update 없이 1, 사유는 종료 메시지에.
reset
rc=0; ( ns() { echo "$*" >> "$calls"; }; apt_wait() { APT_WAIT_MSG="잠금 사유 Y"; return 1; }; apt_update ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 && "$(cat "$TERMINATION_LOG")" == "잠금 사유 Y" && ! -s "$calls" ]] \
  || { echo "FAIL case6: rc=$rc term=$(cat "$TERMINATION_LOG") calls=$(cat "$calls")"; exit 1; }

# (7) 드라이버 설치: 잠금을 기다리지 못하면 2(대체 없음), 사유는 모든 후보 실패 종료가 쓰는 INSTALL_FAIL_MSG 로 넘긴다.
reset
rc=0; ( ns() { echo "$*" >> "$calls"; }; apt_wait() { APT_WAIT_MSG="잠금 사유 Z"; return 1; }; DRIVER_VERSION=580.159.03
        install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>&1; r=$?; [[ "$INSTALL_FAIL_MSG" == "잠금 사유 Z" ]] || r=99; exit "$r" ) || rc=$?
[[ "$rc" -eq 2 && ! -s "$calls" ]] || { echo "FAIL case7: rc=$rc (2 기대, 99 는 사유 누락) calls=$(cat "$calls")"; exit 1; }

# (8) nvidia_dkms_version: 설치된(상태 글자 i — apt-mark hold 된 hi 포함) nvidia-dkms* 줄의 업스트림 버전(epoch·revision 제외). 제거된(rc) 줄과
#     설정 전(unpacked, iU) 줄은 보지 않는다. 호스트 명령(dpkg-query | awk)을 가짜 dpkg-query 로 그대로 돌린다.
for c in 'rc  580.126.09-0ubuntu1\nii  580.159.03-0ubuntu1\n=580.159.03' 'ii  1:595.112.13-1ubuntu1\n=595.112.13' \
         'rc  580.126.09-0ubuntu1\nhi  580.159.03-0ubuntu1\n=580.159.03' 'iU  580.126.09-0ubuntu1\nii  580.159.03-0ubuntu1\n=580.159.03' \
         'rc  580.126.09-0ubuntu1\n=' '='; do
  reset; DKMS_LINES="${c%=*}"; got="$(nvidia_dkms_version)"
  [[ "$got" == "${c##*=}" ]] || { echo "FAIL case8: [${c%=*}] → [$got] (${c##*=} 기대)"; exit 1; }
done
grep -qF "dpkg-query -W -f='\${db:Status-Abbrev} \${Version}\n' 'nvidia-dkms*'" "$calls" || { echo "FAIL case8: 조회 명령=[$(cat "$calls")]"; exit 1; }
# (8b) 정책 계열을 주면 그 패키지(nvidia-dkms-580)를 먼저 본다 — 옛 계열 nvidia-dkms-535 가 함께 남아 이름 순 첫 줄이어도 580 을 고른다. 정책 패키지가
#      설치돼 있지 않으면 종전대로 이름 순 첫 설치 줄이다. hold 된 정책 패키지(hi)도 설치된 것이고, 설정 전(iU)인 정책 패키지는 설치되지 않은 것이다.
for c in 'ii  580.159.03-0ubuntu1\n=580.159.03' 'hi  580.159.03-0ubuntu1\n=580.159.03' 'iU  580.159.03-0ubuntu1\n=535.288.01' '=535.288.01'; do
  reset; DKMS_LINES='ii  535.288.01-0ubuntu1\nii  580.159.03-0ubuntu1\n'; export DKMS_POLICY_LINES="${c%=*}"; got="$(nvidia_dkms_version 580)"
  [[ "$got" == "${c##*=}" ]] || { echo "FAIL case8b: 정책 패키지=[${c%=*}] → [$got] (${c##*=} 기대)"; exit 1; }
done
grep -qF "dpkg-query -W -f='\${db:Status-Abbrev} \${Version}\n' nvidia-dkms-580 " "$calls" || { echo "FAIL case8b: 정책 패키지 조회가 없다: $(cat "$calls")"; exit 1; }
unset DKMS_POLICY_LINES

# (9) DKMS 빌드는 nvidia 모듈 하나만(dkms install -m nvidia -v <설치 버전> -k <커널>). autoinstall 은 쓰지 않는다. 버전을 못 찾으면
#     빌드를 건너뛰고 경고한다. install_and_activate_driver 는 가드 뒤 정의라 실제 본문을 뽑아 eval 한다.
body9="$(sed -n '/^install_and_activate_driver() {$/,/^}$/p' "$ep")"
[[ "$(head -n1 <<< "$body9")" == 'install_and_activate_driver() {' ]] || { echo "FAIL case9: 본문을 못 뽑았다"; exit 1; }
for want in "580.159.03" ""; do
  reset
  ( eval "$body9"; CURRENT_KERNEL=5.15.0-test; DKMS_LINES="${want:+ii  ${want}-0ubuntu1\\n}"
    ns() { echo "$*" >> "$calls"; [[ "$*" == *"'nvidia-dkms*'"* ]] && PATH="$tmp/bin:$PATH" bash -c "$*"; return 0; }
    select_prebuilt_deb() { return 1; }; install_driver_pkg_on_host() { return 0; }; driver_healthy() { return 0; }
    install_and_activate_driver nvidia-driver-580 580 ) >/dev/null 2>"$tmp/err"
  grep -q 'dkms autoinstall' "$calls" && { echo "FAIL case9: autoinstall 을 부른다: $(cat "$calls")"; exit 1; }
  if [[ -n "$want" ]]; then
    grep -qx "dkms install -m nvidia -v ${want} -k 5.15.0-test || true" "$calls" || { echo "FAIL case9: nvidia 모듈 빌드가 없다: $(cat "$calls")"; exit 1; }
  else
    ! grep -q '^dkms ' "$calls" && grep -q 'nvidia-dkms 패키지를 찾지 못해' "$tmp/err" || { echo "FAIL case9: 버전 없음 처리: $(cat "$calls") / $(cat "$tmp/err")"; exit 1; }
  fi
done

# (9b) 호출부는 정책 계열을 넘긴다 — 옛 계열 nvidia-dkms-535 가 이름 순 첫 줄이어도 정책 계열(580) 모듈을 빌드한다.
reset
( eval "$body9"; CURRENT_KERNEL=5.15.0-test; DKMS_LINES='ii  535.288.01-0ubuntu1\nii  580.159.03-0ubuntu1\n'; export DKMS_POLICY_LINES='ii  580.159.03-0ubuntu1\n'
  ns() { echo "$*" >> "$calls"; [[ "$*" == "dpkg-query "* ]] && PATH="$tmp/bin:$PATH" bash -c "$*"; return 0; }
  select_prebuilt_deb() { return 1; }; install_driver_pkg_on_host() { return 0; }; driver_healthy() { return 0; }
  install_and_activate_driver nvidia-driver-580 580 ) >/dev/null 2>"$tmp/err"
grep -qx "dkms install -m nvidia -v 580.159.03 -k 5.15.0-test || true" "$calls" || { echo "FAIL case9b: 정책 계열 모듈 빌드가 아니다: $(grep '^dkms' "$calls")"; exit 1; }

# (10) 실행 명령(주석 밖)에 dkms autoinstall 이 남아 있지 않다.
if grep -nE '^[^#]*dkms autoinstall' "$ep" | grep -v 'log_'; then echo "FAIL case10: dkms autoinstall 이 남아 있다"; exit 1; fi

# (11) needrestart: 호스트에서 패키지를 설치·설정·제거하는 명령(apt-get install·remove·purge·upgrade, dpkg -i·--configure·--remove,
#      ubuntu-drivers autoinstall — 모의 설치 apt-get -s 는 빼고)마다 NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l 환경(HOST_PKG_ENV)이 그 명령 바로 앞에
#      붙어 있다(접두 + 명령을 한 덩어리로 본다 — `${HOST_PKG_ENV}; dpkg …` 나 앞 명령에 붙은 접두는 대입이 그 명령에 가지 않는다).
#      주석과 로그 문장은 보지 않는다. 찾는 식 자체도 시험한다 — 접두가 없는 줄·한 줄에 명령 둘인데 접두가 하나인 줄·접두와 명령 사이가 끊긴 줄·접두가
#      모의 설치에 붙은 줄은 걸리고 모의 설치는 걸리지 않는다.
pkg_scan() {
  awk '
    { line = $0 }
    line ~ /^[[:space:]]*#/ { next }
    {
      gsub(/log_(info|warn|error) "[^"]*"/, "", line)
      bad = 0; head = ""; s = line
      while (match(s, /apt-get( +-[^ ]+)* +(install|remove|purge|upgrade|dist-upgrade|autoremove)([^a-z-]|$)|dpkg +(-i|--install|--configure|--remove|-r|--purge|-P|--unpack)([^a-z-]|$)|ubuntu-drivers +autoinstall/)) {
        head = head substr(s, 1, RSTART - 1)
        if (substr(s, RSTART, RLENGTH) !~ / -s /) {
          total++
          if (head !~ /(\$\{HOST_PKG_ENV\}|NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l) +$/) bad = 1
        }
        head = head substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
      }
      if (bad) print FILENAME ":" FNR ": " $0
    }
    END { print "commands=" total }' "$@"
}
printf '%s\n' 'ns "DEBIAN_FRONTEND=noninteractive apt-get install -y foo"' 'ns "${HOST_PKG_ENV} dpkg --remove a; apt-get install -y --fix-broken"' \
  'ns "dpkg --configure -a || true"' 'ns "LC_ALL=C apt-get -s -y install foo"' '# apt-get install foo' 'log_error "apt-get install ${pkg} failed"' \
  'ns "${HOST_PKG_ENV}; dpkg -i /tmp/x.deb"' 'ns "${HOST_PKG_ENV} apt-get -s -y install a; dpkg --configure -a"' > "$tmp/pkgprobe"
[[ "$(pkg_scan "$tmp/pkgprobe" | grep -c ':')" == "5" ]] || { echo "FAIL case11: 찾는 식이 어긋났다(5줄 기대):"; pkg_scan "$tmp/pkgprobe"; exit 1; }
scan="$(pkg_scan "$ep" "$here/driver-manager.sh" "$here/check-kernel-headers.sh")"
[[ "$(grep -c ':' <<< "$scan")" == "0" ]] || { echo "FAIL case11: needrestart 환경이 없는 호스트 패키지 명령:"; grep ':' <<< "$scan"; exit 1; }
[[ "${scan##*commands=}" -ge 17 ]] || { echo "FAIL case11: 찾은 명령이 ${scan##*commands=}개뿐이다(17개 이상 기대)"; exit 1; }
# (12) 그 환경은 호스트 apt-get 프로세스까지 간다 — apt_install 의 실제 명령을 가짜 apt-get(받은 환경을 기록)으로 돌린다.
cat > "$tmp/bin/apt-get" <<'EOF2'
#!/usr/bin/env bash
echo "${DEBIAN_FRONTEND:-} ${NEEDRESTART_SUSPEND:-} ${NEEDRESTART_MODE:-} $*" >> "$APT_ENV_LOG"
EOF2
chmod +x "$tmp/bin/apt-get"
export APT_ENV_LOG="$tmp/aptenv"
reset; FUSER_BUSY=0; : > "$APT_ENV_LOG"
rc=0; apt_install foo >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$(cat "$APT_ENV_LOG")" == "noninteractive 1 l install -y --no-install-recommends foo" ]] \
  || { echo "FAIL case12: rc=$rc apt-get 환경=[$(cat "$APT_ENV_LOG")]"; exit 1; }

echo "PASS: host-safety_test"
