#!/usr/bin/env bash
# ============================================================
# repo-switch-purge_test.sh: 설치된 드라이버가 NVIDIA_APT_REPO 와 다른 저장소의 빌드면 계열이 같아도 기존 드라이버 purge 경로를 먼저 타는지 시험
# 상세: entrypoint.sh 함수만 source 하고 ns 를 가짜로 둔다. 호스트 dpkg 상태(db:Status-Abbrev 패키지 버전)와 apt-cache madison 출력은 고정 데이터이고
#       판정(nvidia_repo_switch_pkgs 의 awk)은 실제로 돌린다. 실행부의 저장소 준비 블록과 기존 드라이버 purge 블록은 실제 본문을 sed 로 뽑아 eval 한다.
#       purge 는 실행하지 않고 명령 줄만 기록한다. 호스트 상태는 Ubuntu 저장소 580.178.04 가 깔린 노드, CUDA 저장소 580.159.03 이 깔린 노드, 앞의
#       노드를 CUDA 580.159.03 으로 바꾸다 dpkg 파일 충돌로 반쯤 바뀐 노드(iU 3개, libnvidia-compute-580 만 Ubuntu 빌드)다. purge 블록은 ubuntu 방향의 정책 버전
#       부재에서 정리하지 않는지, hold 된 패키지·잠금 대기 실패·purge 모의 실행 거부·purge 뒤 남은 패키지에서 설치 전에 끝나는지도 본다. 반쯤 바뀐 노드의
#       apt 는 VM 노드에서 본 대로 목록 밖 설치 패키지가 목록 안 패키지에 의존하면 purge 전체를 거부한다(half_apt). ubuntu 방향은 판정 목록을 노드 파일에
#       남겨, 정리 전에 끝난 실행 뒤 CUDA 목록이 없는 재시도도 판정하는지 본다(파일은 임시 폴더).
# 생성일: 2026-12-02 | 수정일: 2026-12-03
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 대입(STATES·DRIVER_VERSION 등)은 가짜 ns 와 source 한 함수·eval 한 블록이 읽는다.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"; order="$tmp/order"; out="$tmp/out"; err="$tmp/err"; TERMINATION_LOG="$tmp/term"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +eE
NVIDIA_REPO_SWITCH_PENDING="$tmp/pending"

U=580.178.04-0ubuntu0.22.04.2
C159=580.159.03-1ubuntu1
C178=580.178.04-1ubuntu1
CUDA_URL="https://${NVIDIA_CUDA_REPO_BASE}/ubuntu2204/x86_64  Packages"
UB_URL="https://archive.ubuntu.com/ubuntu jammy-updates/restricted amd64 Packages"
# 두 저장소가 같은 이름으로 내는 580 드라이버 세트.
SET="libnvidia-cfg1-580 libnvidia-common-580 libnvidia-compute-580 libnvidia-decode-580 libnvidia-encode-580 libnvidia-extra-580 libnvidia-fbc1-580 libnvidia-gl-580 nvidia-compute-utils-580 nvidia-dkms-580 nvidia-driver-580 nvidia-kernel-common-580 nvidia-kernel-source-580 nvidia-utils-580 xserver-xorg-video-nvidia-580"
# apt-cache madison 출력(높은 버전 먼저). CUDA 저장소는 옛 버전을 함께 두고, Ubuntu -updates 는 최신 빌드만 둔다. nvidia-firmware-580-580.178.04 는 Ubuntu 에만,
# libnvidia-gpucomp-580·nvidia-firmware-580·nvidia-modprobe·nvidia-persistenced·고정 패키지는 CUDA 에만 있다. nvidia-settings 는 Ubuntu 가 510.47.03 이다.
MADISON_ALL="$(
  for n in ${SET}; do printf ' %s | %s | %s\n' "$n" "$C178" "$CUDA_URL" "$n" "$C159" "$CUDA_URL" "$n" "$U" "$UB_URL"; done
  for n in libnvidia-gpucomp-580 nvidia-firmware-580 nvidia-modprobe nvidia-persistenced; do printf ' %s | %s | %s\n' "$n" "$C178" "$CUDA_URL" "$n" "$C159" "$CUDA_URL"; done
  printf ' %s | %s | %s\n' nvidia-settings "$C178" "$CUDA_URL" nvidia-settings "$C159" "$CUDA_URL" nvidia-settings 510.47.03-0ubuntu1 "$UB_URL"
  printf ' %s | %s | %s\n' nvidia-firmware-580-580.178.04 "$U" "$UB_URL"
  printf ' %s | %s | %s\n' nvidia-driver-pinning-580.178.04 "$C178" "$CUDA_URL" nvidia-driver-pinning-580.159.03 "$C159" "$CUDA_URL"
)"
# CUDA 저장소 목록이 없는 노드(받기 실패, ubuntu 로 바꾸며 소스를 걷어 낸 뒤).
MADISON_UB="$(grep -vF "${NVIDIA_CUDA_REPO_BASE}" <<< "${MADISON_ALL}")"

# Ubuntu 저장소 580.178.04 로 설치한 노드. 버전이 다른 nvidia 이름 패키지(container toolkit·egl·Ubuntu nvidia-settings)와 nvidia 가 이름에 없는 패키지,
# 설정 파일만 남은 rc 는 대상이 아니다. libnvidia-compute-580 은 multiarch(amd64·i386)라 ${Package} 로 두 번 나온다.
STATES_UB="ii  libnvidia-cfg1-580 ${U}
ii  libnvidia-common-580 ${U}
ii  libnvidia-compute-580 ${U}
ii  libnvidia-compute-580 ${U}
ii  libnvidia-container-tools 1.17.8-1
ii  libnvidia-decode-580 ${U}
ii  libnvidia-egl-wayland1 1:1.1.9-1.1
ii  libnvidia-encode-580 ${U}
ii  libnvidia-extra-580 ${U}
ii  libnvidia-fbc1-580 ${U}
ii  libnvidia-gl-580 ${U}
ii  libxnvctrl0 510.47.03-0ubuntu1
ii  nvidia-compute-utils-580 ${U}
ii  nvidia-container-toolkit 1.17.8-1
ii  nvidia-dkms-580 ${U}
ii  nvidia-driver-580 ${U}
ii  nvidia-firmware-580-580.178.04 ${U}
rc  nvidia-headless-no-dkms-580 ${U}
ii  nvidia-kernel-common-580 ${U}
ii  nvidia-kernel-source-580 ${U}
rc  nvidia-prime 0.8.17.1
ii  nvidia-settings 510.47.03-0ubuntu1
ii  nvidia-utils-580 ${U}
ii  xserver-xorg-video-nvidia-580 ${U}
"
FLAG_UB="$(for n in libnvidia-cfg1-580 libnvidia-common-580 libnvidia-compute-580 libnvidia-decode-580 libnvidia-encode-580 libnvidia-extra-580 libnvidia-fbc1-580 \
  libnvidia-gl-580 nvidia-compute-utils-580 nvidia-dkms-580 nvidia-driver-580 nvidia-firmware-580-580.178.04 nvidia-kernel-common-580 nvidia-kernel-source-580 \
  nvidia-utils-580 xserver-xorg-video-nvidia-580; do echo "$n=${U}"; done)"
# CUDA 저장소 580.159.03 으로 새로 설치한 노드(고정 패키지 포함).
STATES_CUDA="$(for n in ${SET} libnvidia-gpucomp-580 nvidia-driver-pinning-580.159.03 nvidia-firmware-580 nvidia-modprobe nvidia-persistenced nvidia-settings; do
  echo "ii  $n ${C159}"; done | sort)
ii  libnvidia-container-tools 1.17.8-1
ii  libxnvctrl0 ${C159}
ii  nvidia-container-toolkit 1.17.8-1
"
# STATES_UB 를 CUDA 580.159.03 으로 바꾸다 libnvidia-compute-580 풀기에서 멈춘 노드(apt 는 이후 의존 오류로 모든 설치를 거부한다).
STATES_HALF="ii  libnvidia-cfg1-580 ${C159}
ii  libnvidia-common-580 ${C159}
ii  libnvidia-compute-580 ${U}
iU  libnvidia-decode-580 ${C159}
iU  libnvidia-encode-580 ${C159}
ii  libnvidia-extra-580 ${C159}
ii  libnvidia-fbc1-580 ${C159}
ii  libnvidia-gl-580 ${C159}
ii  libnvidia-gpucomp-580 ${C159}
ii  libxnvctrl0 ${C159}
ii  nvidia-compute-utils-580 ${C159}
ii  nvidia-dkms-580 ${C159}
iU  nvidia-driver-580 ${C159}
ii  nvidia-driver-pinning-580.159.03 ${C159}
ii  nvidia-firmware-580 ${C159}
ii  nvidia-firmware-580-580.178.04 ${U}
ii  nvidia-kernel-common-580 ${C159}
ii  nvidia-kernel-source-580 ${C159}
ii  nvidia-modprobe ${C159}
ii  nvidia-persistenced ${C159}
rc  nvidia-prime 0.8.17.1
ii  nvidia-settings ${C159}
ii  nvidia-utils-580 ${C159}
ii  xserver-xorg-video-nvidia-580 ${C159}
"
FLAG_HALF="libnvidia-compute-580=${U}"$'\n'"nvidia-firmware-580-580.178.04=${U}"

STATES=""; QUERY_RC=0; MADISON=""; MADISON_RC=0; WAIT_RC=0; LSMOD_RC=1; PURGE_RC=0; AFTER=""
# 호스트 명령은 모두 calls 에 한 줄로 적는다(명령 치환 안에서 불려도 파일이라 남는다). dpkg-query 는 STATES 를 내고 QUERY_RC 로 끝난다. madison 은 실제처럼
# 물은 패키지마다 MADISON 의 그 패키지 줄을 내고 MADISON_RC 로 끝난다.
ns() {
  local cmd="$*" n
  echo "$cmd" >> "$calls"
  case "$cmd" in
    "dpkg-query -W -f='\${db:Status-Abbrev} \${Package} \${Version}\n' 2>/dev/null") printf '%s' "${STATES}"; return "${QUERY_RC}" ;;
    "apt-cache madison "*) for n in ${cmd#apt-cache madison }; do awk -v p="$n" '$1 == p' <<< "${MADISON}"; done; return "${MADISON_RC}" ;;
    *"${NVIDIA_REPO_SWITCH_PENDING}"*) bash -c "$cmd"; return ;;
    *) return 0 ;;
  esac
}
apt_wait() { echo apt_wait >> "$calls"; return "${WAIT_RC}"; }
reset() {
  : > "$calls"; : > "$order"; : > "$out"; : > "$err"; : > "$TERMINATION_LOG"; rm -f "${NVIDIA_REPO_SWITCH_PENDING}"
  STATES=""; QUERY_RC=0; MADISON="${MADISON_ALL}"; MADISON_RC=0; WAIT_RC=0; LSMOD_RC=1; PURGE_RC=0; SIM_RC=0; APT_HALF=0; AFTER=""
  DRIVER_VERSION=580.159.03; NVIDIA_APT_REPO=cuda; NVIDIA_MODULE_FLAVOR=auto
}
# 운영과 같이 set -Eeuo pipefail 로 돌려, 조회가 실패해도 중단하지 않고(종료 0) 빈 출력으로 끝나는지까지 본다.
run() { ( set -Eeuo pipefail; nvidia_repo_switch_pkgs ) >"$out" 2>"$err"; }
madison_calls() { grep -c '^apt-cache madison ' "$calls"; }

# (가) cuda: Ubuntu 빌드가 깔린 노드 → 정책 계열(580)의 nvidia 이름 패키지 가운데 CUDA 저장소 줄에 설치 버전이 없는 것을 dpkg 순서대로 한 번씩 낸다.
#     CUDA 에 없는 이름(nvidia-firmware-580-580.178.04)도 CUDA 빌드가 아니므로 낸다. madison 은 정책 메타패키지를 맨 앞에 두고 한 번에 묻는다.
reset; STATES="${STATES_UB}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "${FLAG_UB}" && ! -s "$err" ]] || { echo "FAIL case가: rc=$rc out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
[[ "$(madison_calls)" -eq 1 && "$(grep '^apt-cache madison ' "$calls")" == "apt-cache madison nvidia-driver-580 $(sed 's/=.*//' <<< "${FLAG_UB}" | paste -sd' ' -)" ]] \
  || { echo "FAIL case가: madison 질의 [$(grep '^apt-cache madison ' "$calls")]"; exit 1; }
#     madison 앞에서 apt 잠금을 기다린다.
[[ "$(grep -n -m1 '^apt_wait$' "$calls" | cut -d: -f1)" -lt "$(grep -n -m1 '^apt-cache madison ' "$calls" | cut -d: -f1)" ]] \
  || { echo "FAIL case가: madison 앞에서 apt_wait 를 부르지 않았다 calls=[$(cat "$calls")]"; exit 1; }
#     계열만 지정한 정책(580)도 같다. 모듈 계열 open 이면 메타패키지 이름이 -open 이다(nvidia_pkg_name).
reset; STATES="${STATES_UB}"; DRIVER_VERSION=580
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "${FLAG_UB}" ]] || { echo "FAIL case가2: rc=$rc out=[$(cat "$out")]"; exit 1; }
reset; STATES="${STATES_UB}"; NVIDIA_MODULE_FLAVOR=open
MADISON="${MADISON_ALL}"$'\n'" nvidia-driver-580-open | ${C159} | ${CUDA_URL}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "${FLAG_UB}" && "$(grep '^apt-cache madison ' "$calls")" == "apt-cache madison nvidia-driver-580-open "* ]] \
  || { echo "FAIL case가3: rc=$rc out=[$(cat "$out")] madison=[$(grep '^apt-cache madison ' "$calls")]"; exit 1; }

# (나) cuda: CUDA 저장소 빌드가 깔린 노드(정책 상향 580.178.04 포함)는 아무것도 내지 않는다 — 기존 드라이버 purge 없이 제자리 교체(종전 경로).
for v in 580.159.03 580.178.04 580; do
  reset; STATES="${STATES_CUDA}"; DRIVER_VERSION="$v"
  run; rc=$?
  [[ "$rc" -eq 0 && ! -s "$out" && ! -s "$err" ]] || { echo "FAIL case나: 정책 $v rc=$rc out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
done

# (다) cuda: 반쯤 바뀐 노드 → 남은 Ubuntu 빌드(libnvidia-compute-580·nvidia-firmware-580-580.178.04)만 낸다. 설정 미완료(iU) CUDA 빌드와 고정 패키지는
#     내지 않는다. 재시도(정책 580.159.03)·롤백(정책 580.178.04) 모두 같다.
for v in 580.159.03 580.178.04; do
  reset; STATES="${STATES_HALF}"; DRIVER_VERSION="$v"
  run; rc=$?
  [[ "$rc" -eq 0 && "$(cat "$out")" == "${FLAG_HALF}" ]] || { echo "FAIL case다: 정책 $v rc=$rc out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
done

# (라) cuda: CUDA 저장소 목록이 없거나(받기 실패) 정책 계열 메타패키지가 CUDA 저장소에 없으면 판정하지 않는다 — 설치가 어차피 실패하는데 깔린 드라이버를
#     지우지 않는다. 라이브러리 줄만 있어도 메타패키지 줄이 없으면 같다.
reset; STATES="${STATES_UB}"; MADISON="${MADISON_UB}"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" && "$(madison_calls)" -eq 1 ]] || { echo "FAIL case라: CUDA 목록 없음 rc=$rc out=[$(cat "$out")]"; exit 1; }
reset; STATES="${STATES_UB}"; MADISON="$(grep -v "^ nvidia-driver-580 | .*${NVIDIA_CUDA_REPO_BASE}" <<< "${MADISON_ALL}")"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case라2: 메타패키지 CUDA 줄 없음 rc=$rc out=[$(cat "$out")]"; exit 1; }
#     메타패키지 줄이 있어도 정책 버전이 CUDA 저장소에 없으면 판정하지 않는다 — 설치 경로(resolve_pinned_pkg_version)는 그 버전을 찾지 못해 종료 4 로 끝난다.
#     전체 버전은 그 값이거나 "그 값-" 으로 시작해야 한다(580.159 는 580.159.03-1ubuntu1 과 맞지 않는다).
for v in 580.999.99 580.159; do
  reset; STATES="${STATES_UB}"; DRIVER_VERSION="$v"
  run; rc=$?
  [[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case라3: 정책 $v 가 CUDA 저장소에 없음 rc=$rc out=[$(cat "$out")]"; exit 1; }
done
#     590 이상은 메타 이름(nvidia-driver)이 계열과 무관하다. 정책의 전체 버전(590.44.01)이나 계열(590)의 nvidia-driver 줄이 없으면 판정하지 않고, 계열 줄이
#     있으면 계열만 지정한 정책은 판정한다.
STATES590="ii  libnvidia-compute-590 590.44.01-0ubuntu0.22.04.1
ii  nvidia-driver-590 590.44.01-0ubuntu0.22.04.1
"
for c in "590.44.01 595.45.04-0ubuntu1 590.48.01-0ubuntu1" "590 595.45.04-0ubuntu1"; do
  read -r v cv <<< "$c"
  reset; STATES="${STATES590}"; DRIVER_VERSION="$v"
  MADISON="$(for x in $cv; do echo " nvidia-driver | $x | ${CUDA_URL}"; done)"
  run; rc=$?
  [[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case라4: [$c] rc=$rc out=[$(cat "$out")]"; exit 1; }
done
reset; STATES="${STATES590}"; DRIVER_VERSION=590; MADISON=" nvidia-driver | 590.48.01-0ubuntu1 | ${CUDA_URL}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "libnvidia-compute-590=590.44.01-0ubuntu0.22.04.1"$'\n'"nvidia-driver-590=590.44.01-0ubuntu0.22.04.1" ]] \
  || { echo "FAIL case라4: 계열 590 줄 있음 rc=$rc out=[$(cat "$out")]"; exit 1; }

# (마) 조회 실패: dpkg-query 가 실패하면 madison 도 부르지 않고, madison·잠금 대기가 실패하면 빈 출력으로 끝난다(종료 0).
reset; STATES="${STATES_UB}"; QUERY_RC=2
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" && "$(madison_calls)" -eq 0 ]] || { echo "FAIL case마: dpkg-query 실패 rc=$rc out=[$(cat "$out")] calls=[$(cat "$calls")]"; exit 1; }
reset; STATES="${STATES_UB}"; MADISON=""; MADISON_RC=100
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case마2: madison 실패 rc=$rc out=[$(cat "$out")]"; exit 1; }
reset; STATES="${STATES_UB}"; WAIT_RC=1
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" && "$(madison_calls)" -eq 0 ]] || { echo "FAIL case마3: 잠금 대기 실패 rc=$rc out=[$(cat "$out")]"; exit 1; }

# (바) 판정 대상이 아님: 정책이 계열 번호로 시작하지 않으면 호스트를 묻지 않고, 정책 계열의 패키지가 없으면(다른 계열 590 정책 — 계열 변경 purge 가 맡는다)
#     madison 을 부르지 않는다.
for v in "" nvidia-driver-580; do
  reset; STATES="${STATES_UB}"; DRIVER_VERSION="$v"
  run; rc=$?
  [[ "$rc" -eq 0 && ! -s "$out" && ! -s "$calls" ]] || { echo "FAIL case바: 정책 [$v] rc=$rc out=[$(cat "$out")] calls=[$(cat "$calls")]"; exit 1; }
done
reset; STATES="${STATES_UB}"; DRIVER_VERSION=590.44.01
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" && "$(madison_calls)" -eq 0 ]] || { echo "FAIL case바2: 다른 계열 rc=$rc out=[$(cat "$out")]"; exit 1; }

# (사) cuda 590 이상: CUDA 저장소는 이름에 계열 번호가 없는 nvidia-driver 를 메타패키지로 낸다. Ubuntu 빌드(이름에 590)는 CUDA 줄에 없으므로 낸다.
reset; DRIVER_VERSION=590.44.01
STATES="ii  libnvidia-compute-590 590.44.01-0ubuntu0.22.04.1
ii  nvidia-driver-590 590.44.01-0ubuntu0.22.04.1
"
MADISON=" nvidia-driver | 590.44.01-0ubuntu1 | ${CUDA_URL}
 nvidia-driver-590 | 590.44.01-0ubuntu0.22.04.1 | ${UB_URL}
 libnvidia-compute-590 | 590.44.01-0ubuntu0.22.04.1 | ${UB_URL}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "libnvidia-compute-590=590.44.01-0ubuntu0.22.04.1"$'\n'"nvidia-driver-590=590.44.01-0ubuntu0.22.04.1" \
   && "$(grep '^apt-cache madison ' "$calls")" == "apt-cache madison nvidia-driver libnvidia-compute-590 nvidia-driver-590" ]] \
  || { echo "FAIL case사: rc=$rc out=[$(cat "$out")] madison=[$(grep '^apt-cache madison ' "$calls")]"; exit 1; }

# (아) ubuntu(반대 방향): 설치 버전이 CUDA 저장소 줄에 있는 패키지(고정 패키지 빼고)를 낸다. Ubuntu 빌드 노드는 아무것도 내지 않고, CUDA 목록이 없으면
#     판정하지 않는다(실행부는 CUDA 소스를 걷어 내기 전에 부른다 — (자)).
reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04; STATES="${STATES_CUDA}"
run; rc=$?
want="$(awk '$2 ~ /nvidia/ && $2 !~ /pinning/ && $3 ~ /^580\./ { print $2 "=" $3 }' <<< "${STATES_CUDA}")"
[[ "$rc" -eq 0 && -n "$want" && "$(cat "$out")" == "$want" ]] || { echo "FAIL case아: rc=$rc out=[$(cat "$out")] want=[$want]"; exit 1; }
reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04; STATES="${STATES_UB}"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case아2: Ubuntu 빌드 노드 rc=$rc out=[$(cat "$out")]"; exit 1; }
reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04; STATES="${STATES_CUDA}"; MADISON="${MADISON_UB}"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case아3: CUDA 목록 없음 rc=$rc out=[$(cat "$out")]"; exit 1; }

# (자) 실행부의 판정 시점: 실제 저장소 준비 블록을 뽑아 돌린다. cuda 는 저장소 준비·목록 갱신 뒤, ubuntu(기본값 포함)는 앞선 CUDA 소스를 걷어 내는
#     저장소 준비 전에 한 번 판정한다. 저장소 준비가 실패하면 판정 없이 끝난다(종료 1).
srcblk="$(sed -n '/^# 드라이버 패키지 저장소(NVIDIA_APT_REPO)/,/^# --- KERNEL HEADERS & MODULES ---$/p' "$ep" | sed '$d')"
[[ "$srcblk" == *"if ! setup_driver_apt_source; then"* && "$srcblk" == *"nvidia_repo_switch_pkgs"* ]] || { echo "FAIL case자: 저장소 준비 블록을 못 뽑았다"; exit 1; }
src_flow() {   # $1 NVIDIA_APT_REPO(_ 면 미지정), $2 저장소 준비 종료 값, $3 real 이면 판정 함수를 실제로 돌린다 → 호출 순서는 order, 결과는 out
  ( if [[ "$1" == "_" ]]; then unset NVIDIA_APT_REPO; else NVIDIA_APT_REPO="$1"; fi; SETUP_RC="$2"
    setup_driver_apt_source() { echo setup >> "$order"; return "${SETUP_RC}"; }
    apt_update() { echo apt_update >> "$order"; }
    [[ "${3-}" == real ]] || nvidia_repo_switch_pkgs() { echo judge >> "$order"; echo "libnvidia-compute-580=${U}"; }
    write_termination_message() { :; }
    set -Eeuo pipefail
    eval "${srcblk}"
    echo "REPO_SWITCH_PKGS=${REPO_SWITCH_PKGS}" ) >"$out" 2>&1
}
#     ubuntu 판정은 저장소 준비 전에 노드 파일(NVIDIA_REPO_SWITCH_PENDING)에 남긴다 — 저장소 준비가 실패해도 남는다. cuda 는 남기지 않는다.
reset; src_flow cuda 0; rc=$?
[[ "$rc" -eq 0 && "$(paste -sd' ' - < "$order")" == "setup apt_update judge" && "$(cat "$out")" == "REPO_SWITCH_PKGS=libnvidia-compute-580=${U}" \
   && ! -e "${NVIDIA_REPO_SWITCH_PENDING}" ]] \
  || { echo "FAIL case자: cuda rc=$rc order=[$(paste -sd' ' - < "$order")] out=[$(cat "$out")]"; exit 1; }
for r in ubuntu _; do
  reset; src_flow "$r" 0; rc=$?
  [[ "$rc" -eq 0 && "$(paste -sd' ' - < "$order")" == "judge setup apt_update" && "$(cat "$out")" == "REPO_SWITCH_PKGS=libnvidia-compute-580=${U}" \
     && "$(cat "${NVIDIA_REPO_SWITCH_PENDING}")" == "libnvidia-compute-580=${U}" ]] \
    || { echo "FAIL case자2: [$r] rc=$rc order=[$(paste -sd' ' - < "$order")] out=[$(cat "$out")] calls=[$(cat "$calls")]"; exit 1; }
done
reset; src_flow cuda 1; rc=$?
[[ "$rc" -eq 1 && "$(paste -sd' ' - < "$order")" == "setup" ]] || { echo "FAIL case자3: rc=$rc order=[$(paste -sd' ' - < "$order")]"; exit 1; }
reset; src_flow ubuntu 1; rc=$?
[[ "$rc" -eq 1 && "$(paste -sd' ' - < "$order")" == "judge setup" && "$(cat "${NVIDIA_REPO_SWITCH_PENDING}")" == "libnvidia-compute-580=${U}" ]] \
  || { echo "FAIL case자4: rc=$rc order=[$(paste -sd' ' - < "$order")]"; exit 1; }

# (차) 실행부의 기존 드라이버 purge 블록: 실제 블록을 뽑아 돌린다. 저장소가 바뀐 패키지가 있으면 계열이 같아도 purge 경로를 타고, 그 패키지 이름을 계열 번호
#     패키지와 같은 apt-get purge 명령에 넣는다(반쯤 바뀐 노드는 섞인 패키지를 한 번에 지워야 apt 가 받아들인다). hold 를 바꾸는 옵션·명령은 없다.
pblk="$(sed -n '/^# 저장소 전환 정리 전 정책 버전 확인: /,/^# --- DRIVER SELECTION & INSTALL ---$/p' "$ep" | sed '$d')"
[[ "$pblk" == *"Purging all nvidia packages"* && "$pblk" == *"purge_egl_leftovers"* && "$pblk" == *"exit_install_failed"* \
   && "$pblk" == *"PIN_LOOKUP_QUIET=1 driver_pkg_args"* ]] \
  || { echo "FAIL case차: purge 블록을 못 뽑았다"; exit 1; }
HOLDQ="dpkg-query -W -f='\${db:Status-Abbrev} \${Package}\n' "
# half_apt <목록>: 반쯤 바뀐 노드의 apt 가 목록의 purge 를 받아들이는지. VM 노드(Ubuntu 580.178.04 를 CUDA 580.159.03 으로 바꾸다 멈춘 노드)의 apt 는 의존 오류가
#   이미 있어 목록 밖 패키지를 함께 지우지 않고, 목록 밖 설치 패키지가 목록 안 패키지에 의존하면 purge 전체를 거부했다 — 설치기의 목록은 rc 100 과 아래 두 줄,
#   그 목록에 nvidia-persistenced 를 더하면 rc 0 이었다(apt-get -s). 의존은 그 노드의 CUDA 빌드 nvidia-persistenced → 가상 패키지 libnvidia-cfg1
#   (libnvidia-cfg1-580 이 제공)이다. 거부 출력은 stdout 이다.
half_apt() {
  if [[ " $1 " == *" libnvidia-cfg1-580 "* && " $1 " != *" nvidia-persistenced "* ]] && grep -q '^i[^ ]* *nvidia-persistenced ' <<< "${STATES}"; then
    printf '%s\n' "The following packages have unmet dependencies:" " nvidia-persistenced : Depends: libnvidia-cfg1"
    return 100
  fi
}
purge_flow() {   # $1 EXISTING_VER, $2 DRIVER_VERSION, $3 SKIP_DRIVER_INSTALL — 나머지는 호출 전 값: REPO_SWITCH_PKGS, STATES(purge 전 dpkg 상태), AFTER(purge
                 # 뒤 상태, QUERY_RC 로 끝남), LSMOD_RC(0 이면 모듈 로드), SIM_RC·PURGE_RC(purge 모의 실행·purge 종료 값, APT_HALF=1 이면 half_apt), WAIT_RC.
                 # 호스트 명령은 calls, 로그는 out
  ( EXISTING_VER="$1"; DRIVER_VERSION="$2"; SKIP_DRIVER_INSTALL="$3"
    DESIRED_MAJOR="${DRIVER_VERSION%%.*}"; EXISTING_MAJOR="${EXISTING_VER%%.*}"; purged=0
    ns() {
      local cmd="$*" q
      echo "$cmd" >> "$calls"
      case "$cmd" in
        "lsmod | grep -q '^nvidia '") return "${LSMOD_RC}" ;;
        "dpkg-query -W -f='\${Package}\n' 2>/dev/null") awk '{ print $2 }' <<< "${STATES}" ;;
        "${HOLDQ}"*) q="${cmd#"${HOLDQ}"}"; awk -v q=" ${q% 2>/dev/null} " 'index(q, " " $2 " ") { print $1, $2 }' <<< "${STATES}" ;;
        "dpkg-query -W -f='\${db:Status-Abbrev} \${Package} \${Version}\n' 2>/dev/null")
          [[ "${purged}" == 1 ]] || { printf '%s' "${STATES}"; return 0; }
          printf '%s' "${AFTER}"; return "${QUERY_RC}" ;;
        "LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge "*)
          if [[ "${APT_HALF}" == 1 ]]; then half_apt "${cmd#*-y purge }"; else return "${SIM_RC}"; fi ;;
        "${HOST_PKG_ENV} apt-get purge -y "*)
          purged=1; if [[ "${APT_HALF}" == 1 ]]; then half_apt "${cmd#*purge -y }"; else return "${PURGE_RC}"; fi ;;
        "apt-cache madison "*) awk -v p="${cmd#apt-cache madison }" '$1 == p' <<< "${MADISON}" ;;
        *"${NVIDIA_REPO_SWITCH_PENDING}"*) bash -c "$cmd" ;;
        *"wc -l"*) echo 0 ;;
      esac
    }
    purge_egl_leftovers() { echo purge_egl_leftovers >> "$calls"; }
    apt_update() { echo apt_update >> "$calls"; }
    set -Eeuo pipefail
    eval "${pblk}" ) >"$out" 2>&1
}
# purge_cmd <이름들>: 기존 드라이버 purge 블록이 호스트에 넘기는 apt-get purge 명령. 이름은 정렬·중복 제거한다(블록과 같은 sort).
purge_cmd() { echo "${HOST_PKG_ENV} apt-get purge -y $(printf '%s\n' "$@" | sort -u | paste -sd' ' -)"; }
line_of() { grep -n -m1 -e "$1" "$calls" | cut -d: -f1; }
# 수정 전 설치기의 반쯤 바뀐 노드 purge 목록 — VM install Job 로그의 "Purging all nvidia packages with major version 580:" 줄 그대로(19개).
OLD_HALF_PURGE="libnvidia-cfg1-580 libnvidia-common-580 libnvidia-compute-580 libnvidia-decode-580 libnvidia-encode-580 libnvidia-extra-580 libnvidia-fbc1-580 \
libnvidia-gl-580 libnvidia-gpucomp-580 nvidia-compute-utils-580 nvidia-dkms-580 nvidia-driver-580 nvidia-driver-pinning-580.159.03 nvidia-firmware-580 \
nvidia-firmware-580-580.178.04 nvidia-kernel-common-580 nvidia-kernel-source-580 nvidia-utils-580 xserver-xorg-video-nvidia-580"
# shellcheck disable=SC2086
HALF_PURGE="$(purge_cmd ${OLD_HALF_PURGE} nvidia-modprobe nvidia-persistenced nvidia-settings)"
#     반쯤 바뀐 노드의 롤백(로드된 580.178.04, 정책 580.178.04 CUDA 빌드): 이름에 nvidia 와 580 이 든 패키지(고정 패키지 포함), 판정된 패키지, 이름에 580 이
#     없어도 버전이 580 계열인 nvidia 패키지(CUDA 빌드 nvidia-settings·nvidia-modprobe·nvidia-persistenced)를 한 명령으로 지운다. 이름에 nvidia 가 없는
#     libxnvctrl0 과 rc 인 nvidia-prime 은 들지 않는다. 모듈이 로드돼 있으면 잠금 대기 → 모의 실행 → rmmod → purge 순서다.
reset; NVIDIA_APT_REPO=cuda; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; LSMOD_RC=0
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qxF "${HALF_PURGE}" "$calls" || { echo "FAIL case차: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
[[ "$(line_of '^apt_wait$')" -lt "$(line_of '^LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge ')" \
   && "$(line_of '^LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge ')" -lt "$(line_of 'rmmod nvidia_uvm')" \
   && "$(line_of 'rmmod nvidia_uvm')" -lt "$(line_of "^${HOST_PKG_ENV} apt-get purge -y ")" ]] \
  && grep -qxF "LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge ${HALF_PURGE#*purge -y }" "$calls" \
  || { echo "FAIL case차: 잠금 대기·모의 실행·rmmod·purge 순서 calls=[$(cat "$calls")]"; exit 1; }
grep -qF "[INFO] 설치된 패키지(libnvidia-compute-580=${U} nvidia-firmware-580-580.178.04=${U})가 NVIDIA_APT_REPO=cuda 와 다른 저장소의 빌드다" "$out" \
  && grep -qF "[INFO] Purging existing NVIDIA driver 580.178.04 (major: 580)" "$out" \
  && grep -qF "[INFO] Purging all nvidia packages with major version 580: ${HALF_PURGE#*purge -y }" "$out" \
  || { echo "FAIL case차: 로그 out=[$(cat "$out")]"; exit 1; }
grep -qx purge_egl_leftovers "$calls" && grep -qx apt_update "$calls" || { echo "FAIL case차: egl 정리·목록 갱신 calls=[$(cat "$calls")]"; exit 1; }
! grep -qE 'allow-change-held-packages|apt-mark|--force' "$calls" || { echo "FAIL case차: hold·강제 옵션 calls=[$(cat "$calls")]"; exit 1; }
#     저장소가 바뀐 패키지가 없으면 같은 계열은 purge 하지 않는다(호스트 명령·로그 없음).
reset; REPO_SWITCH_PKGS=""; STATES="${STATES_UB}"
purge_flow 580.178.04 580.159.03 0; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" ]] || { echo "FAIL case차2: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
#     계열이 다르면 종전처럼 옛 계열 패키지를 purge 하고, 저장소 전환이 아니므로 hold·잔여 검사를 하지 않는다.
reset; REPO_SWITCH_PKGS=""; STATES="ii  libnvidia-compute-570 570.211.01-0ubuntu1
ii  nvidia-driver-570 570.211.01-0ubuntu1
ii  nvidia-settings 510.47.03-0ubuntu1
"
purge_flow 570.211.01 580.159.03 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qxF "$(purge_cmd libnvidia-compute-570 nvidia-driver-570)" "$calls" && ! grep -q '다른 저장소의 빌드다' "$out" \
  && ! grep -qF "${HOLDQ}" "$calls" && ! grep -qF '${Version}' "$calls" \
  || { echo "FAIL case차3: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
#     설치를 건너뛰는 실행(같은 버전 정상·다운그레이드 가드·Host 채택)은 저장소가 바뀌어도 purge 하지 않는다.
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"
purge_flow 580.178.04 580.159.03 1; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" ]] || { echo "FAIL case차4: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
#     기존 드라이버를 감지하지 못한 실행(모듈 미로드, nvidia-driver-* 없음)은 설치가 어차피 진행되므로 저장소가 바뀐 패키지가 있으면 정책 계열로 정리한다.
#     판정 목록이 없으면 종전처럼 purge 하지 않는다.
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"
purge_flow "" 580.159.03 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qxF "${HALF_PURGE}" "$calls" && grep -qF "[INFO] Purging existing NVIDIA driver (not detected) (major: 580)" "$out" \
  || { echo "FAIL case차4b: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
reset; REPO_SWITCH_PKGS=""; STATES="${STATES_HALF}"
purge_flow "" 580.159.03 0; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" ]] || { echo "FAIL case차4c: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
#     purge 목록에 hold 된 패키지가 있으면(판정 목록 안·밖 모두) 잠금 대기·rmmod·purge 없이 종료 3 과 사유로 끝난다. hold 는 바꾸지 않는다.
for h in libnvidia-compute-580 nvidia-utils-580 nvidia-persistenced; do
  reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="$(sed "s/^ii  ${h} /hi  ${h} /" <<< "${STATES_HALF}")"; LSMOD_RC=0
  purge_flow 580.178.04 580.178.04 0; rc=$?
  [[ "$rc" -eq 3 && "$(grep -c -F "${HOLDQ}" "$calls")" -eq 1 && "$(grep -cvF "${HOLDQ}" "$calls")" -eq 2 ]] \
    && grep -qx "dpkg-query -W -f='\${Package}\\\\n' 2>/dev/null" "$calls" \
    && grep -qxF "dpkg-query -W -f='\${db:Status-Abbrev} \${Package} \${Version}\n' 2>/dev/null" "$calls" \
    && grep -qF "hold 된 패키지(${h})가 기존 드라이버 정리를 막는다" "$TERMINATION_LOG" && grep -qF "apt-mark unhold ${h})" "$TERMINATION_LOG" \
    && grep -qF "[ERR]  hold 된 패키지(${h})" "$out" \
    || { echo "FAIL case차5: hold ${h} rc=$rc calls=[$(cat "$calls")] term=[$(cat "$TERMINATION_LOG")]"; exit 1; }
done
#     잠금 대기가 실패하면 rmmod·purge 없이 종료 1.
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; LSMOD_RC=0; WAIT_RC=1
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 1 ]] && ! grep -qE 'rmmod|apt-get purge' "$calls" && grep -qF '기존 드라이버를 정리하지 못했다' "$TERMINATION_LOG" \
  || { echo "FAIL case차6: rc=$rc calls=[$(cat "$calls")] term=[$(cat "$TERMINATION_LOG")]"; exit 1; }
#     purge 가 거부돼 판정 패키지(같은 버전)가 남거나 purge 뒤 상태를 조회하지 못하면 설치 전에 종료 1 과 사유로 끝난다(egl 정리·목록 갱신 전).
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; PURGE_RC=100; AFTER="${STATES_HALF}"
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 1 ]] && grep -qxF "${HALF_PURGE}" "$calls" && ! grep -qxE 'purge_egl_leftovers|apt_update' "$calls" \
  && ! grep -qF "rm -f '${NVIDIA_REPO_SWITCH_PENDING}'" "$calls" \
  && grep -qF "저장소가 바뀐 패키지(libnvidia-compute-580=${U} nvidia-firmware-580-580.178.04=${U})가 기존 드라이버 purge 뒤에도 남아 있다" "$TERMINATION_LOG" \
  && grep -qF '[WARN] 기존 드라이버 패키지 purge 실패' "$out" \
  || { echo "FAIL case차7: rc=$rc calls=[$(cat "$calls")] term=[$(cat "$TERMINATION_LOG")] out=[$(cat "$out")]"; exit 1; }
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; QUERY_RC=2
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 1 ]] && grep -qF 'dpkg 상태를 조회하지 못해' "$TERMINATION_LOG" || { echo "FAIL case차7b: rc=$rc term=[$(cat "$TERMINATION_LOG")]"; exit 1; }
#     purge 뒤 같은 이름이 다른 버전으로만 남으면(판정한 빌드는 지워짐) 막지 않는다.
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; AFTER="ii  libnvidia-compute-580 ${C178}
"
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qx apt_update "$calls" || { echo "FAIL case차7c: rc=$rc term=[$(cat "$TERMINATION_LOG")]"; exit 1; }
#     purge 뒤 같은 버전이 설정 파일만 남은 rc 나 지워진 un 으로만 남아도 막지 않는다(잔여 검사의 설치 상태 필터).
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; AFTER="rc  libnvidia-compute-580 ${U}
un  nvidia-firmware-580-580.178.04 ${U}
"
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qx apt_update "$calls" || { echo "FAIL case차7d: rc=$rc term=[$(cat "$TERMINATION_LOG")]"; exit 1; }
#     VM 재현(반쯤 바뀐 노드의 재시도, 로드된 580.178.04·정책 580.159.03): 수정 전 목록은 그 노드의 apt(half_apt)가 거부하고, 판정 계열 패키지를 더한 목록은
#     받아들여 정리 뒤 설치로 간다. 더하는 이름은 nvidia-modprobe·nvidia-persistenced·nvidia-settings 셋뿐이다.
reset; STATES="${STATES_HALF}"; half_apt "${OLD_HALF_PURGE}" > "$out"; rc=$?
[[ "$rc" -eq 100 ]] && grep -qxF ' nvidia-persistenced : Depends: libnvidia-cfg1' "$out" || { echo "FAIL case차8: 수정 전 목록 rc=$rc out=[$(cat "$out")]"; exit 1; }
[[ "$(comm -13 <(tr ' ' '\n' <<< "${OLD_HALF_PURGE}" | sort) <(tr ' ' '\n' <<< "${HALF_PURGE#*purge -y }" | sort) | paste -sd' ' -)" \
   == "nvidia-modprobe nvidia-persistenced nvidia-settings" ]] || { echo "FAIL case차8: 더한 이름 [${HALF_PURGE}]"; exit 1; }
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; APT_HALF=1; LSMOD_RC=0
purge_flow 580.178.04 580.159.03 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qxF "${HALF_PURGE}" "$calls" && grep -qx apt_update "$calls" && ! grep -q 'unmet dependencies' "$out" \
  || { echo "FAIL case차8: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
#     로드된 모듈 계열이 정책 계열과 다른 노드(570 모듈이 남은 채 580 패키지가 깔린 노드)도 더하는 패키지는 판정 계열(정책 계열 580)에서 고른다.
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; APT_HALF=1
purge_flow 570.211.01 580.159.03 0; rc=$?
[[ "$rc" -eq 0 ]] && grep -qxF "${HALF_PURGE}" "$calls" && grep -qF "[INFO] Purging all nvidia packages with major version 570: ${HALF_PURGE#*purge -y }" "$out" \
  || { echo "FAIL case차8b: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
#     모의 실행이 거부하면 rmmod·purge 없이 종료 1 과 사유로 끝나고, 거부 출력을 로그에 남긴다. 판정 목록 파일은 남는다.
reset; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; LSMOD_RC=0; SIM_RC=100; echo "x=1" > "${NVIDIA_REPO_SWITCH_PENDING}"
purge_flow 580.178.04 580.159.03 0; rc=$?
[[ "$rc" -eq 1 && -e "${NVIDIA_REPO_SWITCH_PENDING}" ]] && grep -q 'apt-get -s -y purge ' "$calls" && ! grep -qE 'rmmod|apt-get purge -y' "$calls" \
  && grep -qF '를 모의 실행에서 거부한다 — 모듈을 내리지 않고 설치하지 않는다' "$TERMINATION_LOG" && grep -qF '[ERR]  apt 가 기존 드라이버 패키지 purge(' "$out" \
  || { echo "FAIL case차9: rc=$rc calls=[$(cat "$calls")] term=[$(cat "$TERMINATION_LOG")] out=[$(cat "$out")]"; exit 1; }

# (카) 판정과 purge 블록을 이어 돌린다: Ubuntu 빌드 노드에 cuda 정책(같은 계열 하향 580.159.03)이면 Ubuntu 빌드 패키지(설정 파일만 남은 rc 도 이름에 580 이
#     들면 계열 번호 purge 에 든다)를 모두 purge 목록에 넣고, 이미 CUDA 빌드인 노드는 purge 경로를 타지 않는다.
reset; STATES="${STATES_UB}"
REPO_SWITCH_PKGS="$(nvidia_repo_switch_pkgs)"; : > "$calls"
purge_flow 580.178.04 580.159.03 0; rc=$?
# shellcheck disable=SC2046
[[ "$rc" -eq 0 ]] && grep -qxF "$(purge_cmd $(sed 's/=.*//' <<< "${FLAG_UB}") nvidia-headless-no-dkms-580)" "$calls" \
  || { echo "FAIL case카: rc=$rc calls=[$(cat "$calls")]"; exit 1; }
reset; STATES="${STATES_CUDA}"; DRIVER_VERSION=580.178.04
REPO_SWITCH_PKGS="$(nvidia_repo_switch_pkgs)"; : > "$calls"
purge_flow 580.159.03 580.178.04 0; rc=$?
[[ "$rc" -eq 0 && -z "${REPO_SWITCH_PKGS}" && ! -s "$calls" ]] || { echo "FAIL case카2: rc=$rc switch=[${REPO_SWITCH_PKGS}] calls=[$(cat "$calls")]"; exit 1; }
#     ubuntu 590 이상: CUDA 빌드는 이름에 계열 번호가 없어(nvidia-driver·libnvidia-compute) 계열 번호 purge 에 걸리지 않으므로 판정한 이름을 더해 지운다.
#     ubuntu 판정은 정책 버전을 보지 않으므로 purge 블록이 목록 갱신 뒤 정책 버전(메타패키지 nvidia-driver-590 의 Ubuntu 줄)을 확인한다 — 없으면 정리하지 않는다.
STATES590C="ii  libnvidia-compute 590.44.01-0ubuntu1
ii  nvidia-driver 590.44.01-0ubuntu1
ii  nvidia-kernel-common-590 590.44.01-0ubuntu1
"
MADISON590C="$(for n in libnvidia-compute nvidia-driver nvidia-kernel-common-590; do echo " $n | 590.44.01-0ubuntu1 | ${CUDA_URL}"; done)"
reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=590.48.01; STATES="${STATES590C}"
MADISON="${MADISON590C}"$'\n'" nvidia-driver-590 | 590.48.01-0ubuntu0.22.04.1 | ${UB_URL}"
REPO_SWITCH_PKGS="$(nvidia_repo_switch_pkgs)"; : > "$calls"
purge_flow 590.44.01 590.48.01 0; rc=$?
[[ "$rc" -eq 0 && "$(wc -l <<< "${REPO_SWITCH_PKGS}")" -eq 3 ]] && grep -qxF "$(purge_cmd libnvidia-compute nvidia-driver nvidia-kernel-common-590)" "$calls" \
  && grep -qx 'apt-cache madison nvidia-driver-590' "$calls" \
  || { echo "FAIL case카3: rc=$rc switch=[${REPO_SWITCH_PKGS}] calls=[$(cat "$calls")]"; exit 1; }
for v in 590.99.99 590.48; do
  reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION="$v"; STATES="${STATES590C}"
  MADISON="${MADISON590C}"$'\n'" nvidia-driver-590 | 590.48.01-0ubuntu0.22.04.1 | ${UB_URL}"
  REPO_SWITCH_PKGS="$(nvidia_repo_switch_pkgs)"; : > "$calls"
  purge_flow 590.44.01 "$v" 0; rc=$?
  [[ "$rc" -eq 0 && -n "${REPO_SWITCH_PKGS}" ]] && ! grep -qE 'apt-get purge|rmmod|apt_wait' "$calls" && ! grep -q 'Purging' "$out" \
    && grep -qF "[WARN] 정책 버전 $v 의 nvidia-driver-590 가 NVIDIA_APT_REPO=ubuntu 저장소에 없어 다른 저장소 빌드(" "$out" \
    || { echo "FAIL case카4: 정책 $v rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
done
#     cuda 는 이 확인을 하지 않는다(판정이 같은 규칙으로 본다 — case라3).
reset; NVIDIA_APT_REPO=cuda; REPO_SWITCH_PKGS="${FLAG_HALF}"; STATES="${STATES_HALF}"; MADISON=""
purge_flow 580.178.04 580.178.04 0; rc=$?
[[ "$rc" -eq 0 ]] && ! grep -q '^apt-cache madison' "$calls" && grep -qxF "${HALF_PURGE}" "$calls" || { echo "FAIL case카5: rc=$rc calls=[$(cat "$calls")]"; exit 1; }

# (타) epoch 가 있는 버전: 계열 비교와 정책 버전 비교는 epoch 를 떼고, 판정 키와 출력은 epoch 를 포함한 dpkg 버전이다.
EPOCH_STATES="ii  libnvidia-compute-580 1:580.178.04-0ubuntu1
ii  nvidia-driver-580 1:580.159.03-1ubuntu1
"
EPOCH_MADISON=" nvidia-driver-580 | 1:580.159.03-1ubuntu1 | ${CUDA_URL}
 nvidia-driver-580 | 1:580.178.04-0ubuntu1 | ${UB_URL}
 libnvidia-compute-580 | 1:580.159.03-1ubuntu1 | ${CUDA_URL}
 libnvidia-compute-580 | 1:580.178.04-0ubuntu1 | ${UB_URL}"
reset; STATES="${EPOCH_STATES}"; MADISON="${EPOCH_MADISON}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "libnvidia-compute-580=1:580.178.04-0ubuntu1" ]] || { echo "FAIL case타: cuda rc=$rc out=[$(cat "$out")]"; exit 1; }
reset; STATES="${EPOCH_STATES}"; MADISON="${EPOCH_MADISON}"; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "nvidia-driver-580=1:580.159.03-1ubuntu1" ]] || { echo "FAIL case타2: ubuntu rc=$rc out=[$(cat "$out")]"; exit 1; }

# (파) ubuntu 재시도: 첫 실행이 기존 드라이버 정리 전에 끝나면(종료 1·3·4) 그 노드에는 저장소 준비가 걷어 낸 CUDA 목록이 없다. 다음 실행은 첫 실행이 남긴
#     판정 목록 가운데 같은 버전으로 아직 설치된 패키지를 판정하고, 정리가 끝나면(잔여 검사 통과) 목록을 지운다. cuda 는 이 목록을 읽지 않는다.
reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04; STATES="${STATES_CUDA}"
want="$(awk '$2 ~ /nvidia/ && $2 !~ /pinning/ && $3 ~ /^580\./ { print $2 "=" $3 }' <<< "${STATES_CUDA}")"
src_flow ubuntu 0 real; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "REPO_SWITCH_PKGS=${want}" && "$(cat "${NVIDIA_REPO_SWITCH_PENDING}")" == "${want}" ]] \
  || { echo "FAIL case파: 첫 실행 rc=$rc out=[$(cat "$out")]"; exit 1; }
MADISON="${MADISON_UB}"; : > "$calls"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$out")" == "${want}" ]] || { echo "FAIL case파2: CUDA 목록 없는 재시도 rc=$rc out=[$(cat "$out")]"; exit 1; }
STATES="${STATES_UB}"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case파3: 목록의 버전이 설치돼 있지 않음 rc=$rc out=[$(cat "$out")]"; exit 1; }
NVIDIA_APT_REPO=cuda; DRIVER_VERSION=580.159.03; STATES="${STATES_CUDA}"; MADISON="${MADISON_ALL}"; : > "$calls"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] && ! grep -qF "${NVIDIA_REPO_SWITCH_PENDING}" "$calls" || { echo "FAIL case파4: cuda rc=$rc out=[$(cat "$out")]"; exit 1; }
#     purge 가 거부돼 판정 패키지가 남으면 목록을 남기고, 다음 실행에서 정리가 끝나면 지운다. 그 뒤 CUDA 목록이 없으면 판정하지 않는다(case아3).
NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04; STATES="${STATES_CUDA}"; MADISON="${MADISON_UB}"; REPO_SWITCH_PKGS="$(nvidia_repo_switch_pkgs)"
: > "$calls"; PURGE_RC=100; AFTER="${STATES_CUDA}"
purge_flow 580.159.03 580.178.04 0; rc=$?
[[ "$rc" -eq 1 && "${REPO_SWITCH_PKGS}" == "${want}" && "$(cat "${NVIDIA_REPO_SWITCH_PENDING}")" == "${want}" ]] \
  || { echo "FAIL case파5: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
: > "$calls"; PURGE_RC=0; AFTER=""
purge_flow 580.159.03 580.178.04 0; rc=$?
[[ "$rc" -eq 0 && ! -e "${NVIDIA_REPO_SWITCH_PENDING}" ]] && grep -qx apt_update "$calls" \
  && [[ "$(line_of "^rm -f '${NVIDIA_REPO_SWITCH_PENDING}'$")" -gt "$(line_of "^${HOST_PKG_ENV} apt-get purge -y ")" ]] \
  || { echo "FAIL case파6: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$out" ]] || { echo "FAIL case파7: 목록을 지운 뒤 rc=$rc out=[$(cat "$out")]"; exit 1; }

echo "PASS: repo-switch-purge_test"
