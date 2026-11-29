#!/usr/bin/env bash
# ============================================================
# host-pinned-version_test.sh: entrypoint.sh 의 host apt 설치 경로가 정책 버전을 고정해 설치하는지 시험
# 상세: 발행 이미지는 Dockerfile.v17 의 INSTALL_METHOD=hostnamespace 로 이 경로를 탄다. ns·
#       apt_wait 를 가짜 함수로 두고 실제 install_driver_pkg_on_host 를 source 해 부른다
#       (복사본이 아니다). docker·컨테이너·host 접촉 없이 도는 순수 bash 시험이다.
# 생성일: 2026-10-06 | 수정일: 2026-11-29
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — DRIVER_VERSION 대입은 source 한 entrypoint.sh 의 함수가 전역으로
# 읽는다. 이 파일 안에서는 직접 참조되지 않아 shellcheck 에는 미사용으로 보인다(거짓 양성).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
installs="$tmp/installs"; err="$tmp/err"; order="$tmp/order"; pinfile="$tmp/pinfile"; sims="$tmp/sims"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$here/entrypoint.sh"
# source 가 entrypoint.sh 의 set -Eeuo 를 이 셸에 적용한다. 맨 호출 한 줄이 FAIL 메시지
# 없이 하네스를 끝내지 않도록 errexit/ERR 트랩만 끈다(-u 는 유지).
set +eE

# host 명령은 전부 ns 를 지나므로 ns 하나만 가짜로 둔다.
MADISON=""
APT_RC=0
ns_default() {
  case "$*" in
    # 모의 설치(apt-get -s)는 SIM_OUT·SIM_RC 로 답하고 호출을 남긴다(기본은 빈 출력·성공).
    *"apt-get -s -y install"*) echo "$*" >> "$sims"; printf '%s\n' "${SIM_OUT}"; return "${SIM_RC}" ;;
    *"apt-cache madison"*) printf '%s\n' "${MADISON}" ;;
    *"apt-get install"*)   echo "$*" >> "$installs"; echo install >> "$order"; return "${APT_RC}" ;;
    # 고정 파일 쓰기·지우기는 내용과 순서(설치보다 먼저인지)를 남긴다.
    "cat > '/etc/apt/preferences.d/kcloud-nvidia-driver-pin'") cat > "$pinfile"; echo pin-write >> "$order"; return "${PIN_RC:-0}" ;;
    "rm -f '/etc/apt/preferences.d/kcloud-nvidia-driver-pin'") rm -f "$pinfile"; echo pin-remove >> "$order" ;;
    "cat '/etc/apt/preferences.d/kcloud-nvidia-driver-pin' 2>/dev/null") cat "$pinfile" 2>/dev/null ;;
    *"dpkg-query -W -f='\${source:Package}' nvidia-driver-"*) printf '%s' "${SRC_PKG:-}" ;;
    *"dpkg-query -W -f='\${db:Status-Abbrev} \${binary:Package} \${source:Package}\n'"*) printf '%s\n' "${DPKG_LIST:-}"; return "${DPKG_LIST_RC:-0}" ;;
    # 설치 뒤 모듈 소스 확인: 기본은 정책 버전의 DKMS 패키지가 설치(ii)돼 dkms.conf 를 담는다.
    *"dpkg-query -W -f='\${db:Status-Abbrev} \${Version}' "*) printf '%s' "${DKMS_STATUS-ii  ${DRIVER_VERSION}-0ubuntu1}" ;;
    *"dpkg-query -L "*)    return "${DKMS_CONF_RC:-0}" ;;
    *)                     return 0 ;;
  esac
}
ns() { ns_default "$@"; }
apt_wait() { return 0; }

# 각 사례는 자기 환경을 직접 설정한다(앞 사례 상태에 의존하지 않는다).
reset() { : > "$installs"; : > "$err"; : > "$order"; : > "$sims"; SIM_OUT=""; SIM_RC=0; rm -f "$pinfile"; APT_RC=0; PIN_RC=0; SRC_PKG=; DPKG_LIST=; DPKG_LIST_RC=0; DRIVER_PKG_OPTS=; DRIVER_PKG_LIST=; DRIVER_PKG_PINNED=; NVIDIA_MODULE_FLAVOR=auto; unset DKMS_STATUS; DKMS_CONF_RC=0; }
lines() { wc -l < "$installs" | tr -d ' '; }

MADISON_BOTH=$'nvidia-driver-580 | 580.178.04-0ubuntu1 | https://archive.example jammy-updates/restricted amd64 Packages\nnvidia-driver-580 | 580.159.03-0ubuntu1 | https://archive.example jammy-updates/restricted amd64 Packages'
MADISON_ONLY_178='nvidia-driver-580 | 580.178.04-0ubuntu1 | https://archive.example jammy-updates/restricted amd64 Packages'
MADISON_TAB_EPOCH=$'nvidia-driver-580\t|\t1:580.178.04-0ubuntu1\t|\thttps://archive.example jammy-updates/restricted amd64 Packages'

# (1) 정책 버전이 저장소에 있음 → 세 패키지 모두 =버전
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case1: rc=$rc (0 기대)"; cat "$err"; exit 1; }
[[ "$(lines)" == "1" ]] || { echo "FAIL case1: install 호출 $(lines)줄 (1 기대)"; cat "$installs"; exit 1; }
for p in nvidia-driver-580 nvidia-dkms-580 nvidia-kernel-source-580; do
  grep -q "${p}=580.159.03-0ubuntu1" "$installs" \
    || { echo "FAIL case1: ${p}=580.159.03-0ubuntu1 없음: $(cat "$installs")"; exit 1; }
done

# (2) 정책 버전이 저장소에 없음 → 설치 호출 0회, rc 2, stderr 에 원하는 값과 후보
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_ONLY_178"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "FAIL case2: rc=$rc (2 기대)"; cat "$err"; exit 1; }
[[ "$(lines)" == "0" ]] || { echo "FAIL case2: 저장소 부재인데 설치 $(lines)줄: $(cat "$installs")"; exit 1; }
grep -q '580\.159\.03' "$err" || { echo "FAIL case2: stderr 에 정책 버전 없음: $(cat "$err")"; exit 1; }
grep -q '580\.178\.04' "$err" || { echo "FAIL case2: stderr 에 후보 없음: $(cat "$err")"; exit 1; }

# (3) major 만 적은 정책 버전 → 고정 없이 계열 설치
reset; DRIVER_VERSION=580; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case3: rc=$rc (0 기대)"; cat "$err"; exit 1; }
[[ "$(lines)" == "1" ]] || { echo "FAIL case3: install 호출 $(lines)줄 (1 기대)"; cat "$installs"; exit 1; }
grep -q -- '-y nvidia-driver-580$' "$installs" \
  || { echo "FAIL case3: 고정 없는 계열 설치가 아니다: $(cat "$installs")"; exit 1; }

# (4) 탭 구분 + epoch → 비교는 epoch 제외, 설치 인자는 epoch 포함
reset; DRIVER_VERSION=580.178.04; MADISON="$MADISON_TAB_EPOCH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case4: rc=$rc (0 기대)"; cat "$err"; exit 1; }
grep -q 'nvidia-driver-580=1:580\.178\.04-0ubuntu1' "$installs" \
  || { echo "FAIL case4: epoch 포함 고정 인자 없음: $(cat "$installs")"; exit 1; }

# (5) 고정값이 있는데 apt-get install 이 실패 → rc 2, 설치 시도 1회뿐(변형·다음 후보 없음)
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"; APT_RC=1
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "FAIL case5: rc=$rc (2 기대)"; cat "$err"; exit 1; }
[[ "$(lines)" == "1" ]] || { echo "FAIL case5: install 호출 $(lines)줄 (1 기대): $(cat "$installs")"; exit 1; }
grep -q '다른 후보로 대체하지 않는다' "$err" \
  || { echo "FAIL case5: 대체 금지 사유가 stderr 에 없음: $(cat "$err")"; exit 1; }
grep -q '고정 설치 목록' "$err" \
  || { echo "FAIL case5: 고정 설치 목록이 stderr 에 없음: $(cat "$err")"; exit 1; }

# (6) DRIVER_VERSION 이 빈 값 → 고정 없이 계열 설치
reset; DRIVER_VERSION=; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case6: rc=$rc (0 기대)"; cat "$err"; exit 1; }
[[ "$(lines)" == "1" ]] || { echo "FAIL case6: install 호출 $(lines)줄 (1 기대)"; cat "$installs"; exit 1; }
grep -q -- '-y nvidia-driver-580$' "$installs" \
  || { echo "FAIL case6: 고정 없는 계열 설치가 아니다: $(cat "$installs")"; exit 1; }

# (7) 정책 계열이 아닌 후보(nvidia-driver-570) → 고정 대상이 아니다
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-570 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case7: rc=$rc (0 기대)"; cat "$err"; exit 1; }
[[ "$(lines)" == "1" ]] || { echo "FAIL case7: install 호출 $(lines)줄 (1 기대)"; cat "$installs"; exit 1; }
grep -q -- '-y nvidia-driver-570$' "$installs" \
  || { echo "FAIL case7: 다른 계열 후보가 고정 없이 설치되지 않았다: $(cat "$installs")"; exit 1; }

# (8)(9) 재부팅 유예 가드. 가드가 보는 신호 네 개는 호출부("모든 후보 실패" 블록)가 ns 로 모아
#   전역에 남기므로, 여기서는 그 네 신호를 흉내 낸 호스트 형상을 전역에 직접 둔다 — 타겟 major
#   패키지가 dpkg 상 설치됨(dpkg-query 가 'install ok installed' 1줄), 디스크 nvidia.ko 가 타겟
#   major, 모듈 미로드(/proc 가 비어 ACTIVE_MAJOR 빈 값). 네 조건이 모두 참인 상태라 PIN_FAILED
#   만이 결과를 가른다. DRIVER_VERSION 을 major 만으로 명시한다 — 비워 두면 사례 7 이 남긴
#   580.159.03(x.y.z)이 남아 사례 12~15 의 patch 비교 분기가 사례 9 를 깨뜨린다.
DRIVER_VERSION=580; EXPECTED_MAJOR=580; TARGET_PKG_OK=1; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=""

# (8) 고정 실패 → 가드 미적용(rc 1). 정책 버전을 깔지 못했으므로 needs-reboot 마커 + exit 0
#     (설치 성공 오보)으로 가지 않고 All driver candidates failed → exit 1 로 간다.
PIN_FAILED=1
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] \
  || { echo "FAIL case8: rc=$rc (1 기대) — 고정 실패인데 재부팅 유예 가드가 걸린다"; exit 1; }

# (9) 고정 실패 아님 → 가드 적용(rc 0). cross-major 모듈 로드 지연 유예라는 본래 용도는 남는다.
PIN_FAILED=0
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] \
  || { echo "FAIL case9: rc=$rc (0 기대) — cross-major 재부팅 유예 가드가 사라졌다"; exit 1; }

# (10)(11) 후보 루프. install_and_activate_driver 는 ENTRYPOINT_LIB_ONLY 가드 뒤에 정의되므로
#   여기서는 없다 — 호출 인자를 기록하고 정해진 rc 를 돌려주는 stub 으로 둔다. stub 은 이
#   지점 이후 사례에서만 쓴다.
calls="$tmp/calls"
CAND_RC1=0; CAND_RC2=0   # 첫 후보·둘째 후보가 돌려줄 rc
install_and_activate_driver() {
  echo "$1 $2" >> "$calls"
  [[ "$(wc -l < "$calls")" -eq 1 ]] && return "$CAND_RC1"
  return "$CAND_RC2"
}
DRIVER_VERSION=580.159.03; EXPECTED_MAJOR=580
DRIVER_CANDIDATES=(nvidia-driver-580 nvidia-driver-570)

# (10) 첫 후보가 2(고정 실패) → 둘째 후보를 시도하지 않고 PIN_FAILED=1 로 끝낸다
: > "$calls"; CAND_RC1=2; CAND_RC2=0; INSTALL_SUCCESS=; PIN_FAILED=
install_from_candidates >/dev/null 2>"$err"
[[ "$PIN_FAILED" == "1" ]] \
  || { echo "FAIL case10: PIN_FAILED=$PIN_FAILED (1 기대)"; cat "$err"; exit 1; }
[[ "$INSTALL_SUCCESS" == "0" ]] \
  || { echo "FAIL case10: INSTALL_SUCCESS=$INSTALL_SUCCESS (0 기대)"; exit 1; }
[[ "$(wc -l < "$calls" | tr -d ' ')" == "1" ]] \
  || { echo "FAIL case10: 후보 호출 $(wc -l < "$calls")줄 (1 기대) — 고정 실패 뒤 다음 후보를 시도했다: $(cat "$calls")"; exit 1; }
grep -q 'nvidia-driver-580 580' "$calls" \
  || { echo "FAIL case10: 첫 후보에 기대 major 를 넘기지 않았다: $(cat "$calls")"; exit 1; }

# (11) 첫 후보가 1(고정 아닌 실패)·둘째가 0 → 둘째까지 시도해 성공, 고정 실패 표식 없음
: > "$calls"; CAND_RC1=1; CAND_RC2=0; INSTALL_SUCCESS=; PIN_FAILED=
install_from_candidates >/dev/null 2>"$err"
[[ "$INSTALL_SUCCESS" == "1" ]] \
  || { echo "FAIL case11: INSTALL_SUCCESS=$INSTALL_SUCCESS (1 기대)"; cat "$err"; exit 1; }
[[ "$PIN_FAILED" == "0" ]] \
  || { echo "FAIL case11: PIN_FAILED=$PIN_FAILED (0 기대) — rc 1 실패를 고정 실패로 읽는다"; exit 1; }
[[ "$(wc -l < "$calls" | tr -d ' ')" == "2" ]] \
  || { echo "FAIL case11: 후보 호출 $(wc -l < "$calls")줄 (2 기대): $(cat "$calls")"; exit 1; }

# (12) 정책 x.y.z 인데 디스크 모듈이 다른 patch 이면 가드를 걸지 않는다(rc 1).
#      major 만 비교하면 580.178.04 가 깔린 채로도 재부팅을 맡기게 되고, 부팅 뒤 검증기는
#      정확 일치를 보므로 그 자리에서 어긋난다.
DRIVER_VERSION=580.159.03; EXPECTED_MAJOR=580; TARGET_PKG_OK=1
DISK_MOD_VER=580.178.04; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=""; PIN_FAILED=0
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case12: rc=$rc (1 기대) — 다른 patch 버전인데 재부팅 유예 가드가 걸린다"; exit 1; }

# (13) 정책 x.y.z 와 디스크 모듈이 정확히 같으면 가드가 걸린다(rc 0).
DRIVER_VERSION=580.159.03; EXPECTED_MAJOR=580; TARGET_PKG_OK=1
DISK_MOD_VER=580.159.03; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=""; PIN_FAILED=0
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case13: rc=$rc (0 기대) — 정확 일치인데 가드가 사라졌다"; exit 1; }

# (14) major 만 적은 정책은 종전대로 major 비교다(rc 0) — 디스크 모듈 patch 는 비교하지 않는다.
DRIVER_VERSION=580; EXPECTED_MAJOR=580; TARGET_PKG_OK=1
DISK_MOD_VER=580.178.04; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=""; PIN_FAILED=0
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case14: rc=$rc (0 기대) — major 정책에서 가드가 사라졌다"; exit 1; }

# (15) apt_wait 가 실패하면 고정 설치 경로는 apt-get 을 부르지 않고 2 로 끝낸다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
apt_wait() { return 1; }
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
apt_wait() { return 0; }
[[ "$rc" -eq 2 && "$(lines)" -eq 0 ]] \
  || { echo "FAIL case15: rc=$rc lines=$(lines) (2·0 기대) — 잠금 대기 실패를 호출부가 무시한다"; exit 1; }

# (16) 타겟 패키지도 디스크 모듈도 host 에 없어 dpkg-query·modinfo(ns) 가 둘 다 실패해도
#      collect_reboot_guard_state 는 set -Eeuo pipefail 아래서 죽지 않고 TARGET_PKG_OK=0·
#      DISK_MOD_VER=빈 문자열로 끝나야 한다 — 그래야 "모든 후보 실패" 진단 앞에서 조용히 죽지
#      않는다. ns 를 실패로 바꾸고 호출 기록으로 두 조회가 ns 까지 갔는지도 단정한다(CURRENT_KERNEL
#      이 없으면 ns 호출 전에 변수 해제 오류가 난다). capture 는 두 statement 로 나눈다 — 한 줄로
#      합치면 bash 가 치환 안쪽의 set -e 를 통째로 무시한다.
EXPECTED_MAJOR=580; CURRENT_KERNEL=5.15.0-test
nscalls="$tmp/nscalls"; : > "$nscalls"
ns() { echo "$*" >> "$nscalls"; return 1; }
out="$(set -Eeuo pipefail; collect_reboot_guard_state; echo "ok=${TARGET_PKG_OK} mod=[${DISK_MOD_VER}]")"
rc=$?
ns() { ns_default "$@"; }
[[ "$rc" -eq 0 && "$out" == "ok=0 mod=[]" ]] \
  || { echo "FAIL case16: rc=$rc out=[$out] (0·'ok=0 mod=[]' 기대) — 패키지·모듈 부재 조회가 진단 전에 스크립트를 끊는다"; exit 1; }
grep -q 'dpkg-query .*nvidia-driver-580' "$nscalls" \
  || { echo "FAIL case16: dpkg-query 조회가 ns 까지 가지 않았다: $(cat "$nscalls")"; exit 1; }
grep -q 'modinfo -k 5\.15\.0-test ' "$nscalls" \
  || { echo "FAIL case16: modinfo 조회가 ns 까지 가지 않았다: $(cat "$nscalls")"; exit 1; }

# (17) 정책 x.y.z·디스크 모듈 일치인데 메타패키지만 다른 patch 로 남은 사전 컴파일
#      노드에서는 가드가 걸린다(rc 0) — 사전 컴파일은 메타패키지를 설치하지 않아 그
#      버전은 노드의 옛 apt 이력일 뿐이고, 부팅 뒤 검증기는 디스크 모듈 버전만 본다.
DRIVER_VERSION=580.126.09; EXPECTED_MAJOR=580; TARGET_PKG_OK=1
DISK_MOD_VER=580.126.09; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=""; PIN_FAILED=0
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] \
  || { echo "FAIL case17: rc=$rc (0 기대) — 사전 컴파일 노드의 메타패키지 patch 불일치로 회복 가능한 전이가 막힌다"; exit 1; }

# (18) 같은 계열 patch 교체: 정책 580.178.04, 디스크 모듈 580.178.04, 로드 모듈 580.126.09 →
#      구 모듈이 물려 있어 재부팅으로만 교체된다(rc 0). major 만 비교하면 580==580 이라 놓친다.
DRIVER_VERSION=580.178.04; EXPECTED_MAJOR=580; TARGET_PKG_OK=1
DISK_MOD_VER=580.178.04; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=580; ACTIVE_NVRM=580.126.09; PIN_FAILED=0
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case18: rc=$rc (0 기대) — 같은 계열 patch 교체에서 재부팅 유예가 걸리지 않는다"; exit 1; }

# (19) 이미 정책 patch 가 로드돼 있으면 유예하지 않는다(rc 1).
ACTIVE_NVRM=580.178.04
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case19: rc=$rc (1 기대) — 정책 버전이 로드됐는데 재부팅을 맡긴다"; exit 1; }
ACTIVE_NVRM=""

# (20) 성공 뒤 판정: 설치를 건너뛴 경로(다운그레이드 가드·동일 버전·Host 채택)는 마커를 세우지 않는다.
#      건너뛰면 DRIVER_VERSION 이 정책(낮은 값)으로 남아 전체 비교가 "다름" 을 내기 때문이다.
rc=0; loaded_needs_reboot 580.178.04 580.126.09 1 || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case20: rc=$rc (1 기대) — 설치를 건너뛰었는데 재부팅 마커를 세운다"; exit 1; }

# (21) 실제로 설치한 경로에서 로드 patch 가 정책과 다르면 마커를 세운다(rc 0), 같으면 세우지 않는다(rc 1),
#      major 만 적은 정책은 major 비교(rc 1), 로드 버전을 못 읽으면 세우지 않는다(rc 1).
rc=0; loaded_needs_reboot 580.126.09 580.178.04 0 || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case21a: rc=$rc (0 기대)"; exit 1; }
rc=0; loaded_needs_reboot 580.178.04 580.178.04 0 || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case21b: rc=$rc (1 기대)"; exit 1; }
rc=0; loaded_needs_reboot 580.126.09 580 0 || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case21c: rc=$rc (1 기대)"; exit 1; }
rc=0; loaded_needs_reboot unknown 580.178.04 0 || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case21d: rc=$rc (1 기대)"; exit 1; }

# (21e)(21f) 다른 계열이 로드돼 있으면 정책 형태와 무관하게 마커를 세운다(rc 0).
rc=0; loaded_needs_reboot 570.1.1 580 0 || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case21e(major 정책·다른 major): rc=$rc (0 기대)"; exit 1; }
rc=0; loaded_needs_reboot 570.86.10 580.178.04 0 || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case21f(x.y.z 정책·다른 계열): rc=$rc (0 기대)"; exit 1; }

# (22) install_from_candidates 종료 상태: 모든 후보가 실패해도 함수는 0 을 돌려준다(호출부가 전역으로 판정).
: > "$calls"; CAND_RC1=1; CAND_RC2=1; INSTALL_SUCCESS=; PIN_FAILED=
rc=0; install_from_candidates >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$INSTALL_SUCCESS" == "0" && "$PIN_FAILED" == "0" ]] \
  || { echo "FAIL case22: rc=$rc INSTALL_SUCCESS=$INSTALL_SUCCESS PIN_FAILED=$PIN_FAILED (0·0·0 기대)"; exit 1; }
: > "$calls"
out="$(set -Eeuo pipefail; install_from_candidates >/dev/null 2>&1; echo reached)"
[[ "$out" == "reached" ]] || { echo "FAIL case22b: errexit 아래서 install_from_candidates 가 스크립트를 끊는다"; exit 1; }

# (23) 가드 형상: 기준선(조건이 모두 참)에서 조건 하나만 거짓으로 바꾸면 rc 1. 각 사례는 그 조건이
#      결과를 가르도록 정책 형태를 고른다 — 디스크 major·EXPECTED_MAJOR 는 x.y.z 정책에서 다른
#      조건이 대신 막아 주므로 major 정책으로 본다.
guard_base() { DRIVER_VERSION=580.178.04; EXPECTED_MAJOR=580; TARGET_PKG_OK=1; DISK_MOD_VER=580.178.04; DISK_MOD_MAJOR=580; ACTIVE_MAJOR=""; ACTIVE_NVRM=""; PIN_FAILED=0; }
guard_base; rc=0; reboot_defer_applicable || rc=$?; [[ "$rc" -eq 0 ]] || { echo "FAIL case23-base: rc=$rc"; exit 1; }
guard_base; DRIVER_VERSION=580; DISK_MOD_MAJOR=570; DISK_MOD_VER=570.86.10; rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case23a(DKMS 실패·디스크 모듈이 다른 major): rc=$rc"; exit 1; }
guard_base; DRIVER_VERSION=580; ACTIVE_MAJOR=580; rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case23b(major 정책·타겟 로드됨): rc=$rc"; exit 1; }
guard_base; DRIVER_VERSION=; EXPECTED_MAJOR=; DISK_MOD_MAJOR=; DISK_MOD_VER=; ACTIVE_MAJOR=580; rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case23c(EXPECTED_MAJOR 빈 값): rc=$rc"; exit 1; }
guard_base; TARGET_PKG_OK=0; rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case23d(타겟 패키지 없음): rc=$rc"; exit 1; }

# (24) apply_reboot_defer: rebootStrategy=Never 면 마커 없이 1, IfNeeded 면 마커를 남기고 0,
#      가드가 거짓이면 IfNeeded 여도 마커 없이 1. ns 는 needs-reboot 마커 명령만 기록한다.
MARKER_DIR="$tmp/m"; marks="$tmp/marks"
ns() { case "$*" in *"needs-reboot"*) echo "$*" >> "$marks" ;; esac; return 0; }
guard_base; : > "$marks"
rc=0; ( REBOOT_STRATEGY=Never; apply_reboot_defer ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 && ! -s "$marks" ]] || { echo "FAIL case24a(Never): rc=$rc marks=$(cat "$marks")"; exit 1; }
guard_base; : > "$marks"
rc=0; ( REBOOT_STRATEGY=IfNeeded; apply_reboot_defer ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && -s "$marks" ]] || { echo "FAIL case24b(IfNeeded): rc=$rc marks=$(cat "$marks")"; exit 1; }
guard_base; PIN_FAILED=1; : > "$marks"
rc=0; ( REBOOT_STRATEGY=IfNeeded; apply_reboot_defer ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 && ! -s "$marks" ]] || { echo "FAIL case24c(가드 거짓): rc=$rc marks=$(cat "$marks")"; exit 1; }
ns() { ns_default "$@"; }

# (25) 성공 뒤 호출부 형상: 세 번째 인자(설치 생략 여부)를 빼면 SKIP_DRIVER_INSTALL=1 인 실행이
#      정책보다 높은 호스트에서 재부팅 마커를 세워 루프를 만든다. 호출이 이 형태 그대로 한 번 있어야 한다.
# shellcheck disable=SC2016
site='loaded_needs_reboot "${INSTALLED_VER}" "${DRIVER_VERSION:-}" "${SKIP_DRIVER_INSTALL:-0}"'
[[ "$(grep -cF -- "$site" "$here/entrypoint.sh")" == "1" ]] \
  || { echo "FAIL case25: 성공 뒤 호출부가 '$site' 형태로 한 번 있지 않다"; exit 1; }

# (26) 같은 계열 하향: 설치된 사용자 공간 패키지(같은 소스)도 같은 버전으로 고정하고 --allow-downgrades.
#      다른 소스(nvidia-container-toolkit)·제거 뒤 설정만 남은 패키지(rc)·이름에 버전이 든
#      패키지(nvidia-firmware-580-<버전>)는 넣지 않는다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"; SRC_PKG=nvidia-graphics-drivers-580
DPKG_LIST=$'ii  nvidia-driver-580 nvidia-graphics-drivers-580\nii  nvidia-dkms-580 nvidia-graphics-drivers-580\nii  nvidia-kernel-source-580 nvidia-graphics-drivers-580\nii  libnvidia-compute-580:amd64 nvidia-graphics-drivers-580\nii  nvidia-utils-580 nvidia-graphics-drivers-580\nii  nvidia-kernel-common-580 nvidia-graphics-drivers-580\nii  nvidia-firmware-580-580.178.04 nvidia-graphics-drivers-580\nii  nvidia-container-toolkit libnvidia-container\nrc  libnvidia-gl-580:amd64 nvidia-graphics-drivers-580'
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(lines)" == "1" ]] || { echo "FAIL case26: rc=$rc lines=$(lines)"; cat "$err"; exit 1; }
for p in libnvidia-compute-580:amd64 nvidia-utils-580 nvidia-kernel-common-580; do
  grep -q " ${p}=580.159.03-0ubuntu1" "$installs" || { echo "FAIL case26: ${p} 고정 없음: $(cat "$installs")"; exit 1; }
done
grep -q -- '--allow-downgrades' "$installs" || { echo "FAIL case26: --allow-downgrades 없음: $(cat "$installs")"; exit 1; }
grep -q 'nvidia-container-toolkit\|libnvidia-gl-580' "$installs" && { echo "FAIL case26: 다른 소스·rc 패키지가 섞임: $(cat "$installs")"; exit 1; }
grep -q 'nvidia-firmware' "$installs" && { echo "FAIL case26: 이름에 버전이 든 패키지가 섞임(옛 이름에 새 버전을 요구): $(cat "$installs")"; exit 1; }
[[ "$(grep -o 'nvidia-driver-580=' "$installs" | wc -l | tr -d ' ')" == "1" ]] || { echo "FAIL case26: 메타패키지 중복: $(cat "$installs")"; exit 1; }
for p in nvidia-dkms-580 nvidia-kernel-source-580; do
  [[ "$(grep -o "${p}=" "$installs" | wc -l | tr -d ' ')" == "1" ]] || { echo "FAIL case26: ${p} 중복: $(cat "$installs")"; exit 1; }
done

# (27) 메타패키지가 설치되지 않은 새 노드: 세 패키지만 고정하고 --allow-downgrades 는 붙인다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case27: rc=$rc"; cat "$err"; exit 1; }
[[ "$(tr ' ' '\n' < "$installs" | grep -c '=580.159.03-0ubuntu1')" == "3" ]] || { echo "FAIL case27: 고정 3개가 아님: $(cat "$installs")"; exit 1; }
grep -q -- '--allow-downgrades' "$installs" || { echo "FAIL case27: --allow-downgrades 없음"; exit 1; }

# (28) 고정하지 않는 경로(major 만 적은 정책)는 --allow-downgrades 를 붙이지 않는다.
reset; DRIVER_VERSION=580; MADISON="$MADISON_BOTH"; SRC_PKG=nvidia-graphics-drivers-580
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(lines)" == "1" ]] || { echo "FAIL case28: rc=$rc lines=$(lines)"; cat "$err"; exit 1; }
grep -q ' nvidia-driver-580$' "$installs" || { echo "FAIL case28: 고정 없는 메타패키지 설치 줄 없음: $(cat "$installs")"; exit 1; }
grep -q -- '--allow-downgrades' "$installs" && { echo "FAIL case28: 고정 없는 설치에 --allow-downgrades"; exit 1; }

# (29) 메타패키지는 있는데 전체 목록 조회가 실패하면 세 패키지만 고정하고 stderr 에 경고한다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"; SRC_PKG=nvidia-graphics-drivers-580
DPKG_LIST=$'ii  libnvidia-compute-580:amd64 nvidia-graphics-drivers-580'; DPKG_LIST_RC=2
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case29: rc=$rc"; cat "$err"; exit 1; }
[[ "$(tr ' ' '\n' < "$installs" | grep -c '=580.159.03-0ubuntu1')" == "3" ]] || { echo "FAIL case29: 고정 3개가 아님: $(cat "$installs")"; exit 1; }
grep -q '같은 소스(nvidia-graphics-drivers-580) 설치 패키지 조회 실패' "$err" || { echo "FAIL case29: 경고 없음: $(cat "$err")"; exit 1; }

# (30) driver_pkg_args 는 설치와 같은 목록을 전역에 남기고 설치를 부르지 않는다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"; SRC_PKG=nvidia-graphics-drivers-580
DPKG_LIST=$'ii  nvidia-driver-580 nvidia-graphics-drivers-580\nii  nvidia-utils-580 nvidia-graphics-drivers-580'
rc=0; driver_pkg_args nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case30: rc=$rc (0 기대)"; cat "$err"; exit 1; }
[[ "$DRIVER_PKG_OPTS" == "--allow-downgrades" && "$DRIVER_PKG_PINNED" == "580.159.03-0ubuntu1" ]] \
  || { echo "FAIL case30: opts=[$DRIVER_PKG_OPTS] pinned=[$DRIVER_PKG_PINNED]"; exit 1; }
want30="nvidia-driver-580=580.159.03-0ubuntu1 nvidia-dkms-580=580.159.03-0ubuntu1 nvidia-kernel-source-580=580.159.03-0ubuntu1 nvidia-utils-580=580.159.03-0ubuntu1"
[[ "$DRIVER_PKG_LIST" == "$want30" ]] || { echo "FAIL case30: list=[$DRIVER_PKG_LIST]"; exit 1; }
[[ "$(lines)" == "0" ]] || { echo "FAIL case30: 인자 계산이 설치를 불렀다: $(cat "$installs")"; exit 1; }

# (31) 고정 대상이 아니면 패키지 이름 하나·옵션 없음, 정책 버전이 저장소에 없으면 2.
reset; DRIVER_VERSION=580; MADISON="$MADISON_BOTH"
DRIVER_PKG_OPTS=stale; DRIVER_PKG_LIST=stale; DRIVER_PKG_PINNED=stale   # 앞 호출이 남긴 값을 이 호출이 덮어쓰는지 직접 본다
rc=0; driver_pkg_args nvidia-driver-580 >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && "$DRIVER_PKG_LIST" == "nvidia-driver-580" && -z "$DRIVER_PKG_OPTS" && -z "$DRIVER_PKG_PINNED" ]] \
  || { echo "FAIL case31a: rc=$rc (0 기대) list=[$DRIVER_PKG_LIST] opts=[$DRIVER_PKG_OPTS] pinned=[$DRIVER_PKG_PINNED]"; exit 1; }
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_ONLY_178"
rc=0; driver_pkg_args nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "FAIL case31b: rc=$rc (2 기대)"; exit 1; }

# (32) lib-only source 만으로 점검에 필요한 함수가 모두 정의된다. 이 시험의 stub(apt_wait 등)을 물려받으면 가드 뒤로 옮겨도 통과하므로
#      새 프로세스에서 확인하고, 빠진 함수 이름을 모두 낸다.
missing32="$(ENTRYPOINT_LIB_ONLY=1 bash -c 'source "$1" >/dev/null 2>&1
  for f in apt_wait nvidia_gpu_bindings nvidia_has_installable_gpu driver_pkg_args; do declare -F "$f" >/dev/null || echo "$f"; done' _ "$here/entrypoint.sh")"
[[ -z "$missing32" ]] \
  || { echo "FAIL case32: lib-only source 만으로 정의돼야 하는 점검 헬퍼가 새 프로세스에 없다: $(tr '\n' ' ' <<< "$missing32")"; exit 1; }

# (33) 두 자리 정책 버전(595.84)도 전체 버전으로 비교한다. 세 자리만 전체 버전으로 보면 major 비교로 떨어져 같은 계열의
#      다른 버전(595.80)이 로드된 채로도 "같다" 가 되고, 재부팅 유예와 성공 뒤 재부팅 마커가 둘 다 빠진다.
guard_base; DRIVER_VERSION=595.84; EXPECTED_MAJOR=595; DISK_MOD_VER=595.84; DISK_MOD_MAJOR=595; ACTIVE_MAJOR=595; ACTIVE_NVRM=595.80
rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case33a: rc=$rc (0 기대) — 두 자리 정책의 같은 계열 교체에서 재부팅 유예가 걸리지 않는다"; exit 1; }
ACTIVE_NVRM=595.84; rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case33b: rc=$rc (1 기대) — 정책 버전이 로드됐는데 재부팅을 맡긴다"; exit 1; }
ACTIVE_NVRM=""; DISK_MOD_VER=595.80; rc=0; reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case33c: rc=$rc (1 기대) — 디스크 모듈이 정책과 다른데 재부팅을 맡긴다"; exit 1; }
rc=0; loaded_needs_reboot 595.80 595.84 0 || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case33d: rc=$rc (0 기대)"; exit 1; }
rc=0; loaded_needs_reboot 595.84 595.84 0 || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case33e: rc=$rc (1 기대)"; exit 1; }

# (34) 두 자리·네 자리 정책 버전도 저장소 버전으로 고정한다.
reset; DRIVER_VERSION=580.142; MADISON=$'nvidia-driver-580 | 580.178.04-0ubuntu1 | https://archive.example jammy-updates/restricted amd64 Packages\nnvidia-driver-580 | 580.142-0ubuntu1 | https://archive.example jammy-updates/restricted amd64 Packages'
rc=0; driver_pkg_args nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$DRIVER_PKG_PINNED" == "580.142-0ubuntu1" ]] || { echo "FAIL case34a: rc=$rc pinned=[$DRIVER_PKG_PINNED]"; cat "$err"; exit 1; }
reset; DRIVER_VERSION=580.126.09.1; MADISON='nvidia-driver-580 | 580.126.09.1-0ubuntu1 | https://archive.example jammy-updates/restricted amd64 Packages'
rc=0; driver_pkg_args nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$DRIVER_PKG_PINNED" == "580.126.09.1-0ubuntu1" ]] || { echo "FAIL case34b: rc=$rc pinned=[$DRIVER_PKG_PINNED]"; cat "$err"; exit 1; }

# (35) 모듈 계열 open: 정책 계열 메타패키지는 nvidia-driver-580-open 이고 고정 목록도 -open 이름이다. 같은 계열의
#      proprietary 이름(nvidia-driver-580)은 정책 메타패키지가 아니므로 고정하지 않는다.
reset; NVIDIA_MODULE_FLAVOR=open; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580-open >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(lines)" == "1" ]] || { echo "FAIL case35a: rc=$rc lines=$(lines)"; cat "$err"; exit 1; }
for p in nvidia-driver-580-open nvidia-dkms-580-open nvidia-kernel-source-580-open; do
  grep -q " ${p}=580.159.03-0ubuntu1" "$installs" || { echo "FAIL case35a: ${p} 고정 없음: $(cat "$installs")"; exit 1; }
done
grep -qE 'nvidia-(dkms|kernel-source)-580=' "$installs" && { echo "FAIL case35a: proprietary 이름이 섞임: $(cat "$installs")"; exit 1; }
reset; NVIDIA_MODULE_FLAVOR=open; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
grep -q -- '-y nvidia-driver-580$' "$installs" || { echo "FAIL case35b: open 계열인데 proprietary 이름을 고정했다: $(cat "$installs")"; exit 1; }

# (36) 이름 규칙: auto 는 615 이상 open, 그 밖 proprietary. open·proprietary 는 그 값을 따른다.
reset
for c in "auto nvidia-driver 580 nvidia-driver-580" "auto nvidia-driver 615 nvidia-driver-615-open" \
         "auto nvidia-dkms 620 nvidia-dkms-620-open" "open nvidia-kernel-source 580 nvidia-kernel-source-580-open" \
         "proprietary nvidia-driver 580 nvidia-driver-580"; do
  read -r fl base mj want <<< "$c"
  got="$(NVIDIA_MODULE_FLAVOR="$fl" nvidia_pkg_name "$base" "$mj")"
  [[ "$got" == "$want" ]] || { echo "FAIL case36: flavor=$fl $base $mj → $got ($want 기대)"; exit 1; }
done

# (37) env 확인: 받지 않는 값과 proprietary+615 이상은 사유를 내고, 정상 값은 빈 출력이다.
reset; DRIVER_VERSION=580.159.03
[[ -z "$(nvidia_env_error)" ]] || { echo "FAIL case37a: 기본값인데 사유: $(nvidia_env_error)"; exit 1; }
[[ "$(NVIDIA_MODULE_FLAVOR=Open nvidia_env_error)" == *"NVIDIA_MODULE_FLAVOR=Open"* ]] || { echo "FAIL case37b: 받지 않는 값을 통과시켰다"; exit 1; }
[[ "$(NVIDIA_MODULE_FLAVOR=proprietary DRIVER_VERSION=615.10.01 nvidia_env_error)" == *"open 모듈만"* ]] \
  || { echo "FAIL case37c: proprietary+615 를 통과시켰다"; exit 1; }
[[ -z "$(NVIDIA_MODULE_FLAVOR=proprietary nvidia_env_error)" ]] || { echo "FAIL case37d: proprietary+580 을 막았다"; exit 1; }

# (38) 후보 선택(가드 뒤 정의)도 같은 이름 규칙을 쓴다 — 실제 본문을 뽑아 eval 한다.
body38="$(sed -n '/^choose_driver_candidates() {$/,/^}$/p' "$here/entrypoint.sh")"
[[ "$(head -n1 <<< "$body38")" == 'choose_driver_candidates() {' ]] || { echo "FAIL case38: 본문을 못 뽑았다"; exit 1; }
eval "$body38"
got="$(DRIVER_VERSION=580.159.03; NVIDIA_MODULE_FLAVOR=open; LOCAL_DRIVER_CHOICE=; NVIDIA_DRIVER_CHOICE=
       choose_driver_candidates >/dev/null 2>&1; echo "${DRIVER_CANDIDATES[*]}")"
[[ "$got" == "nvidia-driver-580-open" ]] || { echo "FAIL case38: 후보=[$got] (nvidia-driver-580-open 기대)"; exit 1; }

# (39) 재부팅 유예 가드의 타겟 패키지 조회도 모듈 계열 이름이다.
reset; NVIDIA_MODULE_FLAVOR=open; EXPECTED_MAJOR=580; CURRENT_KERNEL=5.15.0-test; : > "$nscalls"
ns() { echo "$*" >> "$nscalls"; return 1; }
collect_reboot_guard_state
ns() { ns_default "$@"; }
grep -q "dpkg-query .*nvidia-driver-580-open " "$nscalls" || { echo "FAIL case39: 타겟 조회가 open 이름이 아니다: $(cat "$nscalls")"; exit 1; }
reset

# (40) 새 노드(드라이버 패키지 없음)에 저장소 두 버전(최신 580.178.04, 정책 580.159.03): 설치 명령은 정책 버전이고, 설치보다 먼저
#      고정 파일이 목록 밖 의존(libnvidia-gl-580 등)까지 같은 버전으로 묶는다. 고정 목록 셋만 =버전이면 apt 가 나머지 의존을
#      최신으로 풀어 "held broken packages" 로 거부한다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case40: rc=$rc"; cat "$err"; exit 1; }
grep -q 'nvidia-driver-580=580.159.03-0ubuntu1 nvidia-dkms-580=580.159.03-0ubuntu1 nvidia-kernel-source-580=580.159.03-0ubuntu1$' "$installs" \
  || { echo "FAIL case40: 설치 명령이 정책 버전이 아니다: $(cat "$installs")"; exit 1; }
want40=$'Explanation: kcloud-operator NVIDIA driver installer policy pin\nPackage: *nvidia*\nPin: version 580.159.03-0ubuntu1\nPin-Priority: 1001'
[[ "$(cat "$pinfile" 2>/dev/null)" == "$want40" ]] || { echo "FAIL case40: 고정 파일=[$(cat "$pinfile" 2>/dev/null)]"; exit 1; }
[[ "$(paste -sd' ' "$order")" == "pin-write install" ]] || { echo "FAIL case40: 순서=[$(paste -sd' ' "$order")] (pin-write install 기대)"; exit 1; }

# (41) 고정하지 않는 정책(major 만)은 남은 고정 파일을 지우고 설치한다 — 옛 정책 버전에 묶여 최신이 깔리지 않는 일을 막는다.
reset; DRIVER_VERSION=580; MADISON="$MADISON_BOTH"; echo stale > "$pinfile"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && ! -e "$pinfile" && "$(paste -sd' ' "$order")" == "pin-remove install" ]] \
  || { echo "FAIL case41: rc=$rc 순서=[$(paste -sd' ' "$order")] 파일 남음=$([[ -e "$pinfile" ]] && echo yes || echo no)"; exit 1; }

# (42) 고정 파일을 쓰지 못하면 설치하지 않고 2(고정 관련 실패, 다른 후보로 대체하지 않음)로 끝낸다.
reset; DRIVER_VERSION=580.159.03; MADISON="$MADISON_BOTH"; PIN_RC=1
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && "$(lines)" == "0" ]] && grep -q '고정 파일' "$err" \
  || { echo "FAIL case42: rc=$rc lines=$(lines) err=$(cat "$err")"; exit 1; }

# (43) 정책 버전이 없는 ubuntu-drivers autoinstall 도 남은 고정 파일을 먼저 지운다. 가드 뒤 정의라 실제 본문을 뽑아 eval 한다.
reset; DRIVER_VERSION=; echo stale > "$pinfile"
body43="$(sed -n '/^install_and_activate_driver() {$/,/^}$/p' "$here/entrypoint.sh")"
[[ "$(head -n1 <<< "$body43")" == 'install_and_activate_driver() {' ]] || { echo "FAIL case43: 본문을 못 뽑았다"; exit 1; }
( eval "$body43"; CURRENT_KERNEL=5.15.0-test
  ns() { case "$*" in *"ubuntu-drivers autoinstall"*) echo autoinstall >> "$order" ;; *) ns_default "$@" ;; esac; }
  driver_healthy() { return 0; }
  install_and_activate_driver __UBUNTU_DRIVERS_AUTOINSTALL__ "" >/dev/null 2>&1 )
[[ ! -e "$pinfile" && "$(paste -sd' ' "$order")" == "pin-remove autoinstall" ]] \
  || { echo "FAIL case43: 순서=[$(paste -sd' ' "$order")] 파일 남음=$([[ -e "$pinfile" ]] && echo yes || echo no)"; exit 1; }
reset

# (44) 모듈 계열 변경(같은 버전 proprietary → open): 로드된 계열은 NVRM 줄의 "Open Kernel Module" 로 읽는다.
NVRM_PROP=$'NVRM version: NVIDIA UNIX x86_64 Kernel Module  580.126.09  Mon Jan 12 22:41:08 UTC 2026\nGCC version:  gcc version 11.4.0'
NVRM_OPEN=$'NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  580.126.09  Release Build  (dvs-builder@U22)  Mon Jan 12 2026\nGCC version:  gcc version 11.4.0'
[[ "$(nvrm_flavor <<< "$NVRM_PROP")" == proprietary && "$(nvrm_flavor <<< "$NVRM_OPEN")" == open && -z "$(nvrm_flavor <<< 'GCC version: x')" ]] \
  || { echo "FAIL case44a: NVRM 계열 판정이 어긋났다"; exit 1; }
LOADED="$NVRM_PROP"
ns() { case "$*" in "test -f /proc/driver/nvidia/version") [[ -n "$LOADED" ]] ;; "cat /proc/driver/nvidia/version"*) printf '%s\n' "$LOADED" ;; *) return 1 ;; esac; }
detect_existing_driver_version
[[ "$EXISTING_VER" == 580.126.09 && "$EXISTING_FLAVOR" == proprietary ]] || { echo "FAIL case44b: ver=[$EXISTING_VER] flavor=[$EXISTING_FLAVOR]"; exit 1; }
LOADED=""; detect_existing_driver_version
[[ -z "$EXISTING_FLAVOR" ]] || { echo "FAIL case44b: 모듈 미로드인데 계열=[$EXISTING_FLAVOR]"; exit 1; }
ns() { ns_default "$@"; }
# (44c) 실행부의 같은 버전 건너뛰기·다운그레이드 가드: 실제 블록을 뽑아 돌린다(driver_healthy·ver_gt 는 가드 뒤 정의라 가짜).
blk44="$(sed -n '/^# If requested version matches existing, skip driver install$/,/^if \[\[ -n "\${EXISTING_VER}" && "\${SKIP_DRIVER_INSTALL:-0}" != "1" && "\${EXISTING_MAJOR}" != "\${DESIRED_MAJOR}" \]\]; then$/p' "$here/entrypoint.sh" | sed '$d')"
[[ "$blk44" == *"DOWNGRADE GUARD"* ]] || { echo "FAIL case44c: 실행부 블록을 못 뽑았다"; exit 1; }
skip44() {   # $1 정책 DRIVER_VERSION, $2 NVIDIA_MODULE_FLAVOR, $3 로드된 버전, $4 로드된 계열, $5 앞선 SKIP_DRIVER_INSTALL → 결과 SKIP_DRIVER_INSTALL
  ( DRIVER_VERSION="$1"; NVIDIA_MODULE_FLAVOR="$2"; EXISTING_VER="$3"; EXISTING_FLAVOR="$4"; SKIP_DRIVER_INSTALL="${5:-0}"; ALLOW_DOWNGRADE=false
    driver_healthy() { return 0; }
    ver_gt() { dpkg --compare-versions "$1" gt "$2"; }
    set -Eeuo pipefail
    eval "${blk44}"
    echo "${SKIP_DRIVER_INSTALL}" ) 2>&1
}
for c in "580.126.09 open 580.126.09 proprietary 0 0" "580.126.09 auto 580.126.09 proprietary 0 1" "580.126.09 proprietary 580.126.09 open 0 0" \
         "580 open 580.126.09 proprietary 0 0" "580 auto 580.126.09 proprietary 0 1" "580.65.06 open 580.126.09 proprietary 0 1" \
         "580.126.09 open 580.126.09 proprietary 1 1" "580.126.09 open 580.126.09 _ 0 1"; do
  read -r v fl lv lf pre want <<< "$c"; [[ "$lf" != "_" ]] || lf=""
  got="$(skip44 "$v" "$fl" "$lv" "$lf" "$pre" | tail -n1)"
  [[ "$got" == "$want" ]] || { echo "FAIL case44c: 정책 $v $fl, 로드 $lv ${lf:-미상}, 앞선 건너뛰기 $pre → SKIP_DRIVER_INSTALL=$got ($want 기대)"; exit 1; }
done
# VERSION_SOURCE=Host 로 이미 채택한 실행(앞선 건너뛰기 1)은 계열이 달라도 재설치한다고 적지 않는다.
[[ "$(skip44 580.126.09 open 580.126.09 proprietary 1)" != *"reinstalling"* && "$(skip44 580.126.09 open 580.126.09 proprietary 0)" == *"reinstalling"* ]] \
  || { echo "FAIL case44c: Host 채택 실행의 재설치 로그가 어긋났다"; exit 1; }
# (44d) 성공 뒤 재부팅 판정: 같은 버전이라도 로드된 계열이 정책 계열과 다르면 마커를 세운다(설치를 건너뛴 실행은 판정하지 않는다).
rc=0; NVIDIA_MODULE_FLAVOR=open loaded_needs_reboot 580.126.09 580.126.09 0 proprietary || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case44d: 계열이 다른데 rc=$rc (0 기대)"; exit 1; }
rc=0; NVIDIA_MODULE_FLAVOR=open loaded_needs_reboot 580.126.09 580 0 proprietary || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case44d: 계열만 지정한 정책의 계열 변경인데 rc=$rc (0 기대)"; exit 1; }
rc=0; NVIDIA_MODULE_FLAVOR=open loaded_needs_reboot 580.126.09 580.126.09 0 open || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case44d: 계열·버전이 같은데 rc=$rc (1 기대)"; exit 1; }
rc=0; NVIDIA_MODULE_FLAVOR=open loaded_needs_reboot 580.126.09 580.126.09 1 proprietary || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case44d: 설치를 건너뛰었는데 rc=$rc (1 기대)"; exit 1; }
# (44e) 재부팅 유예 가드도 로드된 계열이 다르면 버전이 다른 것과 같이 본다.
guard_base; ACTIVE_NVRM=580.178.04; ACTIVE_MAJOR=580; ACTIVE_FLAVOR=proprietary
rc=0; NVIDIA_MODULE_FLAVOR=open reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case44e: 전체 버전 정책·계열 변경인데 rc=$rc (0 기대)"; exit 1; }
rc=0; NVIDIA_MODULE_FLAVOR=proprietary reboot_defer_applicable || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case44e: 계열·버전이 같은데 rc=$rc (1 기대)"; exit 1; }
guard_base; DRIVER_VERSION=580; ACTIVE_MAJOR=580; ACTIVE_FLAVOR=proprietary
rc=0; NVIDIA_MODULE_FLAVOR=open reboot_defer_applicable || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case44e: 계열만 지정한 정책·계열 변경인데 rc=$rc (0 기대)"; exit 1; }
ACTIVE_FLAVOR=""
# (44f) 호출부: 두 재부팅 판정이 로드된 계열을 NVRM 줄에서 읽어 넘긴다.
# shellcheck disable=SC2016
for site in 'loaded_needs_reboot "${INSTALLED_VER}" "${DRIVER_VERSION:-}" "${SKIP_DRIVER_INSTALL:-0}" "${INSTALLED_FLAVOR}"' \
            'INSTALLED_FLAVOR=$(ns "cat /proc/driver/nvidia/version 2>/dev/null" | nvrm_flavor || true)' \
            'ACTIVE_FLAVOR=$(ns "cat /proc/driver/nvidia/version 2>/dev/null" | nvrm_flavor || true)'; do
  [[ "$(grep -cF -- "$site" "$here/entrypoint.sh")" == "1" ]] || { echo "FAIL case44f: 호출부 '$site' 가 한 번 있지 않다"; exit 1; }
done

# (45) ubuntu 고정 설치도 설치 뒤 모듈 소스 패키지를 본다. jammy-updates 의 535.309.01-0ubuntu0.22.04.2 는 nvidia-driver-535·nvidia-dkms-535 가
#      모두 580 에 의존하는 전환용 패키지라 버전 문자열은 정책과 같지만 dkms.conf 가 없다 → 2, 사유에 전환용 패키지 이름. dkms.conf 가 있으면 0.
for c in "1 2" "0 0"; do
  read -r conf want_rc <<< "$c"
  reset; DRIVER_VERSION=535.309.01; DKMS_STATUS="ii  535.309.01-0ubuntu0.22.04.2"; DKMS_CONF_RC="$conf"; INSTALL_FAIL_MSG=""
  MADISON='nvidia-driver-535 | 535.309.01-0ubuntu0.22.04.2 | https://archive.example jammy-updates/restricted amd64 Packages'
  rc=0; install_driver_pkg_on_host nvidia-driver-535 >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq "$want_rc" && "$(lines)" == "1" ]] || { echo "FAIL case45: dkms.conf rc=$conf → rc=$rc ($want_rc 기대)"; cat "$err"; exit 1; }
  [[ "$want_rc" -eq 0 || ( "$INSTALL_FAIL_MSG" == *"nvidia-dkms-535 535.309.01"* && "$INSTALL_FAIL_MSG" == *"전환용"* ) ]] \
    || { echo "FAIL case45: 사유=[$INSTALL_FAIL_MSG]"; exit 1; }
done

# (46) apt 설치가 실패하면 고정 파일을 바꾸기 전 내용으로 되돌린다 — 앞선 고정(580.159.03)이 있으면 그 내용, 없었으면 지운다. 성공하면 새 고정이 남는다.
OLD_PIN="$(nvidia_pin_prefs 580.159.03-0ubuntu1)"
for c in "old 1" "none 1" "old 0"; do
  read -r prior arc <<< "$c"
  reset; DRIVER_VERSION=580.178.04; MADISON="$MADISON_BOTH"; APT_RC="$arc"
  [[ "$prior" == none ]] || printf '%s\n' "$OLD_PIN" > "$pinfile"
  rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
  if [[ "$arc" -eq 0 ]]; then want_pin="$(nvidia_pin_prefs 580.178.04-0ubuntu1)"; elif [[ "$prior" == old ]]; then want_pin="$OLD_PIN"; else want_pin=""; fi
  [[ "$(cat "$pinfile" 2>/dev/null)" == "$want_pin" ]] && { [[ -n "$want_pin" ]] || [[ ! -e "$pinfile" ]]; } \
    || { echo "FAIL case46: 앞선 고정=$prior apt=$arc rc=$rc 고정 파일=[$(cat "$pinfile" 2>/dev/null)] 순서=$(paste -sd' ' "$order")"; exit 1; }
done
# (46b) hold 충돌(3)도 되돌린다 — 진단(모의 설치)은 새 고정 파일을 본 뒤다.
reset; DRIVER_VERSION=580.178.04; MADISON="$MADISON_BOTH"; APT_RC=1; printf '%s\n' "$OLD_PIN" > "$pinfile"
rc=0; ( diagnose_hold_conflict() { cp "$pinfile" "$tmp/pin-at-diag"; return 0; }; install_driver_pkg_on_host nvidia-driver-580 ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 3 && "$(cat "$tmp/pin-at-diag")" == "$(nvidia_pin_prefs 580.178.04-0ubuntu1)" && "$(cat "$pinfile")" == "$OLD_PIN" ]] \
  || { echo "FAIL case46b: rc=$rc 진단 때=[$(cat "$tmp/pin-at-diag" 2>/dev/null)] 끝=[$(cat "$pinfile" 2>/dev/null)]"; exit 1; }

# (47) driver-manager.sh(DaemonSet initContainer)의 로드된 버전 읽기는 parse_nvrm_version 과 같은 규칙이다 — 실제 줄을 뽑아 같은 입력에 같은 값을 내는지
#      본다(proprietary·open 형식, 두 자리·네 자리, NVRM 줄 없음).
dmline="$(awk '/^  CURRENT_VER=\$\(ns "cat \/proc\/driver\/nvidia\/version/ { p = 1 } p { print } p && /\|\| true\)$/ { exit }' "$here/driver-manager.sh")"
[[ "$dmline" == *"CURRENT_VER="* ]] || { echo "FAIL case47: driver-manager.sh 의 버전 읽기 줄을 못 뽑았다"; exit 1; }
for nv in 'NVRM version: NVIDIA UNIX x86_64 Kernel Module  580.126.09  Wed Jan  7 22:59:56 UTC 2026' \
          'NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  595.84  Release Build' \
          'NVRM version: NVIDIA UNIX x86_64 Kernel Module  590.48.01.1  x' 'GCC version:  gcc version 11.4.0'; do
  want="$(printf '%s\n' "$nv" | parse_nvrm_version || true)"
  got="$( ns() { printf '%s\n' "$nv"; }; CURRENT_VER=""; eval "$dmline"; printf '%s' "$CURRENT_VER" )"
  [[ "$got" == "$want" ]] || { echo "FAIL case47: [$nv] driver-manager=[$got] entrypoint=[$want]"; exit 1; }
done

# (48) 고정 설치는 고정 파일을 둔 뒤 실제 설치 전에 같은 인자로 모의 설치하고, Inst 줄에 정책 밖 계열의 모듈 소스 패키지가 있으면(전환용 패키지) 설치하지
#      않는다 — 받기 실패 없는 목록 갱신 뒤(PPA 추가 실패 없음)면 4, 아니면 2. 고정 파일은 바꾸기 전 내용으로 되돌린다. SIM_535·SIM_580 은 Ubuntu 22.04
#      저장소 스냅숏(2026-11-28)에서 정책 535.309.01·580.178.04 의 고정 인자로 실측한 apt-get -s 출력의 모듈 소스·메타 줄이다.
SIM_535="$(cat <<'OUT'
Inst nvidia-kernel-source-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-dkms-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-dkms-535 (535.309.01-0ubuntu0.22.04.2 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-driver-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-driver-535 (535.309.01-0ubuntu0.22.04.2 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-kernel-source-535 (535.309.01-0ubuntu0.22.04.2 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
OUT
)"
SIM_580="$(cat <<'OUT'
Inst nvidia-kernel-source-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-dkms-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
Inst nvidia-driver-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
OUT
)"
MADISON_535='nvidia-driver-535 | 535.309.01-0ubuntu0.22.04.2 | https://archive.example jammy-updates/restricted amd64 Packages'
for c in "1 0 old 4" "1 0 none 4" "0 0 old 2" "1 1 none 2"; do
  read -r upd ppa prior want <<< "$c"
  reset; DRIVER_VERSION=535.309.01; MADISON="$MADISON_535"; SIM_OUT="$SIM_535"; APT_UPDATE_OK="$upd"; NVIDIA_PPA_ADD_FAILED="$ppa"; INSTALL_FAIL_MSG=""
  want_pin=""; [[ "$prior" == none ]] || { want_pin="$OLD_PIN"; printf '%s\n' "$OLD_PIN" > "$pinfile"; }
  rc=0; install_driver_pkg_on_host nvidia-driver-535 >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq "$want" && "$(lines)" == "0" && "$(wc -l < "$sims")" -eq 1 && "$(head -n1 "$order")" == pin-write \
     && "$(cat "$pinfile" 2>/dev/null)" == "$want_pin" ]] && { [[ -n "$want_pin" ]] || [[ ! -e "$pinfile" ]]; } \
    && [[ "$INSTALL_FAIL_MSG" == *"nvidia-driver-535 535.309.01-0ubuntu0.22.04.2 는 전환용"* && "$INSTALL_FAIL_MSG" == *"(nvidia-kernel-source-580 580.178.04-0ubuntu0.22.04.1)"* \
          && "$INSTALL_FAIL_MSG" == *"저장소(NVIDIA_APT_REPO=ubuntu)"* ]] \
    || { echo "FAIL case48a: [갱신=$upd PPA실패=$ppa 앞선 고정=$prior] rc=$rc ($want 기대) 설치=$(lines) 모의=$(wc -l < "$sims") 고정 파일=[$(cat "$pinfile" 2>/dev/null)] 순서=$(paste -sd' ' "$order") msg=[$INSTALL_FAIL_MSG]"; exit 1; }
done
# (48b) 종료 경로: 그 4 는 후보 루프가 다른 후보(nvidia-driver-580)로 대체하지 않고 종료 코드 4 와 그 사유로 끝난다 — 실제 install_and_activate_driver
#       본문(가드 뒤 정의)·install_from_candidates·exit_install_failed 를 돈다.
body48="$(sed -n '/^install_and_activate_driver() {$/,/^}$/p' "$here/entrypoint.sh")"
[[ "$(head -n1 <<< "$body48")" == 'install_and_activate_driver() {' ]] || { echo "FAIL case48b: 본문을 못 뽑았다"; exit 1; }
reset; DRIVER_VERSION=535.309.01; MADISON="$MADISON_535"; SIM_OUT="$SIM_535"; APT_UPDATE_OK=1; NVIDIA_PPA_ADD_FAILED=0; INSTALL_FAIL_MSG=""
rc=0; ( eval "$body48"; CURRENT_KERNEL=5.15.0-test; PREBUILT_ROOT="$tmp/no-prebuilt"; TERMINATION_LOG="$tmp/term48"
        DRIVER_CANDIDATES=(nvidia-driver-535 nvidia-driver-580); EXPECTED_MAJOR=535; install_from_candidates; exit_install_failed ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 4 && "$(lines)" == "0" && "$(wc -l < "$sims")" -eq 1 && "$(cat "$tmp/term48")" == *"전환용"* ]] \
  || { echo "FAIL case48b: rc=$rc (4 기대) 설치=$(lines) 모의=$(cat "$sims") 종료 메시지=[$(cat "$tmp/term48" 2>/dev/null)]"; exit 1; }
# (48c) 정책 계열만 설치되는 모의 출력(580.178.04)이면 설치한다. 노드에 이미 있는 옛 계열 패키지의 올림 줄(지금 버전이 대괄호에 있다)은 정책 패키지가
#       끌어오는 다른 계열이 아니므로 설치한다 — SIM_FP 는 메타패키지 없이 535.288.01 세트가 있는 노드에서 정책 580.178.04 의 고정 인자로 얻은
#       apt-get -s 출력의 모듈 소스·메타 줄이다(apt 가 옛 535 를 전환용 535.309.01 로 올려 nvidia-dkms-580 과의 충돌을 푼다). 모의 설치가 실패하면
#       (hold 충돌 등 — 진단은 실제 설치 뒤) 출력과 무관하게 판정하지 않고 종전대로 설치한다. 계열만 지정한 정책(고정 없음)은 모의 설치를 하지 않는다.
SIM_FP="$(cat <<'OUT'
Inst nvidia-dkms-535 [535.288.01-0ubuntu0.22.04.1] (535.309.01-0ubuntu0.22.04.2 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64]) []
Inst nvidia-kernel-source-535 [535.288.01-0ubuntu0.22.04.1] (535.309.01-0ubuntu0.22.04.2 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64]) []
Inst nvidia-kernel-source-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64]) []
Inst nvidia-dkms-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64]) []
Inst nvidia-driver-580 (580.178.04-0ubuntu0.22.04.1 Ubuntu:22.04/jammy-updates, Ubuntu:22.04/jammy-security [amd64])
OUT
)"
run48c() {   # $1 정책 버전, $2 madison 출력, $3 모의 출력, $4 모의 rc, $5 기대 모의 횟수, $6 기대 설치 횟수(기본 1) — 0 을 기대한다
  reset; DRIVER_VERSION="$1"; MADISON="$2"; SIM_OUT="$3"; SIM_RC="$4"; APT_UPDATE_OK=1
  rc=0; install_driver_pkg_on_host "nvidia-driver-${1%%.*}" >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq 0 && "$(lines)" == "${6:-1}" && "$(wc -l < "$sims")" -eq "$5" ]] \
    || { echo "FAIL case48c: [정책 $1 모의 rc=$4] rc=$rc 설치=$(lines) 모의=$(wc -l < "$sims") ($5 기대)"; cat "$err"; exit 1; }
}
run48c 580.178.04 "$MADISON_BOTH" "$SIM_580" 0 1
run48c 580.178.04 "$MADISON_BOTH" "$SIM_FP" 0 1
run48c 535.309.01 "$MADISON_535" "$SIM_535" 100 1
run48c 580 "$MADISON_BOTH" "$SIM_535" 0 0
# 계열만 지정한 cuda 정책(580)은 CUDA 고정 패키지(nvidia-driver-pinning-580)만 두고(고정 파일 없음) 모의 설치한다 — 새로 설치되는 빌드의 업스트림 계열
#   (major)이 정책 계열이면 고정 패키지와 메타패키지를 설치한다(설치 2회). 줄 형식은 CUDA 저장소 목록으로 그 인자를 모의 설치한 출력이다.
SIM_CU580="$(cat <<'OUT'
Inst nvidia-kernel-source-580 (580.196.11-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64])
Inst nvidia-dkms-580 (580.196.11-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64])
Inst nvidia-driver-580 (580.196.11-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64])
OUT
)"
( NVIDIA_APT_REPO=cuda
  ns() { case "$*" in
           *"dpkg-query -W -f='\${Version}' "*) printf '580.196.11-1ubuntu1' ;;
           *"dpkg-query -W -f='\${db:Status-Abbrev} \${Version}' "*) printf 'ii  580.196.11-1ubuntu1' ;;
           *) ns_default "$@" ;;
         esac; }
  run48c 580 ' nvidia-driver-580 | 580.196.11-1ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages' "$SIM_CU580" 0 1 2
) || exit 1
unset APT_UPDATE_OK NVIDIA_PPA_ADD_FAILED

echo "PASS: host-pinned-version_test"
