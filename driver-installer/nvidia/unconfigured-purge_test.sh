#!/usr/bin/env bash
# ============================================================
# unconfigured-purge_test.sh: 설정이 끝나지 않은 다른 버전의 NVIDIA 드라이버 패키지 묶음을 설치 앞에서 정리하는지(purge_unconfigured_nvidia_pkgs)와
#   정리하지 못한 채 CUDA 고정 패키지 설치가 실패하면 그 패키지를 사유로 알리는지 시험
# 상세: entrypoint.sh 함수만 source 하고 ns 를 가짜로 둔다. 호스트 dpkg 상태(db:Status-Abbrev 패키지 버전)는 고정 데이터이고, 선별(awk)은 실제로
#       돌린다. apt-get purge·dkms remove 는 실행하지 않고 명령 줄만 기록한다. 모의 실행은 가짜 ns 가 apt 와 같은 형식(Purg <이름> [<버전>] 줄)으로
#       낸다. 호스트 상태는 빌드에 실패한 590.44.01(CUDA 저장소, 이름에 계열 번호 없음) 업그레이드가 남긴 것이고 정책은 580.178.04 롤백이다.
# 생성일: 2026-12-01
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 대입(STATES·DRIVER_VERSION 등)은 가짜 ns 와 source 한 함수가 읽는다.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"; simcalls="$tmp/simcalls"; queries="$tmp/queries"; out="$tmp/out"; err="$tmp/err"; TERMINATION_LOG="$tmp/term"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +eE

V590=590.44.01-0ubuntu1
# 빌드에 실패한 업그레이드 직후의 호스트(롤백 첫 시도): dkms·메타패키지는 설정 미완료(iF·iU), 나머지 590 패키지와 590 고정 패키지는 설치(ii).
# 버전이 다른 NVIDIA 이름 패키지(580 고정 패키지·container toolkit·egl)와 nvidia 가 이름에 없는 패키지는 묶음이 아니다 — 같은 버전인 libxnvctrl0
# (nvidia-settings 와 같은 소스)도 이름 범위 밖이다. 다른 벤더의 설정 미완료 패키지(other-vendor-dkms, 세 자리 계열 꼴 버전)는 NVIDIA 미완료 패키지가 아니다.
STATES0="hi  kubeadm 1.36.7-1.1
ii  libnvidia-cfg1 ${V590}
ii  libnvidia-common ${V590}
ii  libnvidia-compute ${V590}
ii  libnvidia-container-tools 1.17.8-1
ii  libnvidia-egl-wayland1 1:1.1.24-2ubuntu1
ii  libnvidia-gl ${V590}
ii  libxnvctrl0 ${V590}
iF  nvidia-dkms-open ${V590}
iU  nvidia-driver-open ${V590}
ii  nvidia-container-toolkit 1.17.8-1
ii  nvidia-driver-pinning-580.178.04 580.178.04-1ubuntu1
ii  nvidia-driver-pinning-590.44.01 ${V590}
ii  nvidia-firmware ${V590}
ii  nvidia-kernel-common ${V590}
ii  nvidia-kernel-source-open ${V590}
iU  other-vendor-dkms 610.1.0-1
ii  screen-resolution-extra 0.18.2ubuntu0.1
ii  xserver-xorg-video-nvidia ${V590}
"
BUNDLE0="libnvidia-cfg1 libnvidia-common libnvidia-compute libnvidia-gl nvidia-dkms-open nvidia-driver-open nvidia-driver-pinning-590.44.01 nvidia-firmware nvidia-kernel-common nvidia-kernel-source-open xserver-xorg-video-nvidia"
NVRM580="NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  580.178.04  Release Build  (dvs-builder@U22-I3-AE18-16-4)  Tue Jul  7 12:18:12 UTC 2026"
NVRM590="NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  590.44.01  Release Build  (dvs-builder@U22-I3-AE18-16-4)  Tue Jul  7 12:18:12 UTC 2026"

STATES=""; QUERY_RC=0; LOADED=""; SIM_RC=0; SIM_EXTRA=""; SIM_DROP=""; PURGE_RC=0; PURGE_RC_NEXT=""; DKMS_RC=0; PINPKG_RC=0
# dpkg-query 는 STATES 를 내고 QUERY_RC 로 끝난다(조회 실패 사례). 명령 치환 안에서 불리므로 호출 횟수는 queries 파일에 한 줄씩 센다.
# 실제 purge 는 PURGE_RC 로 끝나고, PURGE_RC_NEXT 가 있으면 그 다음 purge 부터 그 값으로 끝난다(첫 purge 만 실패하는 사례).
# 모의 실행(apt-get -s -y purge <이름들>): 실제 apt 처럼 purge 대상 이름마다(SIM_DROP 은 빼고) "Purg <이름> [<버전>]" 줄을 내고, 의존해서 함께 제거될 패키지는 SIM_EXTRA 로 더한다.
# apt-cache madison 은 물은 패키지를 정책 버전의 CUDA 빌드로 가진 것으로 답한다(고정 설치 문구 사례용).
ns() {
  local cmd="$*" n r
  case "$cmd" in
    "dpkg-query -W -f='\${db:Status-Abbrev} \${Package} \${Version}\n' 2>/dev/null") echo q >> "$queries"; printf '%s' "${STATES}"; return "${QUERY_RC}" ;;
    "cat /proc/driver/nvidia/version 2>/dev/null") [[ -z "${LOADED}" ]] || printf '%s\n' "${LOADED}" ;;
    *"apt-get -s -y purge"*) echo "$cmd" >> "$simcalls"
                             for n in ${cmd##*purge }; do [[ "$n" == "${SIM_DROP}" ]] || printf 'Purg %s [%s]\n' "$n" "${V590}"; done
                             printf '%s' "${SIM_EXTRA}"; return "${SIM_RC}" ;;
    *"apt-get purge"*)       echo "$cmd" >> "$calls"; r="${PURGE_RC}"; PURGE_RC="${PURGE_RC_NEXT:-${PURGE_RC}}"; return "$r" ;;
    "dkms "*)                echo "$cmd" >> "$calls"; return "${DKMS_RC}" ;;
    *"apt-mark"*)            echo "$cmd" >> "$calls" ;;
    *"apt-get install -y --allow-downgrades nvidia-driver-pinning-"*) echo "$cmd" >> "$calls"; return "${PINPKG_RC}" ;;
    *"apt-get -s -y install"*) echo 'E: Sub-process /usr/bin/dpkg returned an error code (1)'; return 100 ;;
    *"apt-cache madison"*)   echo " ${cmd##* } | ${DRIVER_VERSION}-1ubuntu1 | https://${NVIDIA_CUDA_REPO_BASE}/ubuntu2204/x86_64  Packages" ;;
    *)                       return 0 ;;
  esac
}
apt_wait() { return 0; }
reset() {
  : > "$calls"; : > "$simcalls"; : > "$queries"; : > "$out"; : > "$err"; : > "$TERMINATION_LOG"
  STATES="${STATES0}"; QUERY_RC=0; LOADED="${NVRM580}"; SIM_RC=0; SIM_EXTRA=""; SIM_DROP=""; PURGE_RC=0; PURGE_RC_NEXT=""; DKMS_RC=0; PINPKG_RC=0
  DRIVER_VERSION=580.178.04; VERSION_SOURCE=Policy; NVIDIA_APT_REPO=cuda; NVIDIA_MODULE_FLAVOR=auto; INSTALL_FAIL_MSG=""; unset CURRENT_KERNEL
}
# 운영과 같이 set -Eeuo pipefail 로 돌려, 정리하지 않거나 purge 가 실패해도 중단하지 않는지(종료 0)까지 본다.
run() { ( set -Eeuo pipefail; purge_unconfigured_nvidia_pkgs ) >"$out" 2>"$err"; }
# none <사례>: 모의 실행·purge·dkms 를 하나도 부르지 않고 종료 0 이며, 건너뛴 사유를 로그 한 줄로 남겼다.
none() {
  [[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$simcalls" && "$(cat "$out" "$err" | wc -l)" -eq 1 ]] \
    || { echo "FAIL $1: rc=$rc calls=[$(cat "$calls")] sim=[$(cat "$simcalls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
}

# (가) 다른 버전(590.44.01)의 설정 미완료 → 그 dpkg 버전의 NVIDIA 패키지 묶음 전체(설정이 끝난 것과 590 고정 패키지 포함)를 모의 실행 뒤 한 번에 purge 하고
#     DKMS nvidia/590.44.01 을 지운다. 무엇을 왜 지웠는지 log_info 한 줄. 버전이 다른 nvidia 이름 패키지와 hold 는 건드리지 않는다.
reset
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}"$'\n'"dkms remove nvidia/590.44.01 --all 2>/dev/null" ]] \
  || { echo "FAIL case가: rc=$rc calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
[[ "$(cat "$simcalls")" == "LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge ${BUNDLE0}" ]] \
  || { echo "FAIL case가: 모의 실행 명령 줄 simcalls=[$(cat "$simcalls")]"; exit 1; }
#     dpkg 상태는 한 번만 조회한다 — 미완료 목록과 묶음을 같은 출력에서 고른다.
[[ "$(wc -l < "$queries")" -eq 1 ]] || { echo "FAIL case가: dpkg 상태 조회 $(wc -l < "$queries")회(1회여야 한다)"; exit 1; }
[[ "$(cat "$out")" == "[INFO] 설정이 끝나지 않은 NVIDIA 패키지(nvidia-dkms-open=${V590} nvidia-driver-open=${V590})가 정책 580.178.04 과 다른 버전이라 그 버전의 묶음을 purge 하고 DKMS nvidia/590.44.01 를 지운다: ${BUNDLE0}" && ! -s "$err" ]] \
  || { echo "FAIL case가: 로그 out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
#     앞선 실행이 590 고정 패키지를 이미 지운 상태(rc — 설정 파일만 남음)와 iFR(재설치 필요 표시)도 같다 — rc 는 묶음에 넣지 않는다.
reset; STATES="${STATES0/ii  nvidia-driver-pinning-590.44.01/rc  nvidia-driver-pinning-590.44.01}"; STATES="${STATES/iF  nvidia-dkms-open/iFR nvidia-dkms-open}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0/ nvidia-driver-pinning-590.44.01/}"$'\n'"dkms remove nvidia/590.44.01 --all 2>/dev/null" ]] \
  || { echo "FAIL case가2: rc 고정 패키지 rc=$rc calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
#     multiarch 로 같은 이름이 둘이면(libnvidia-gl:amd64·:i386 — ${Package} 는 둘 다 libnvidia-gl) 한 번만 적는다.
reset; STATES="${STATES0}ii  libnvidia-gl ${V590}"$'\n'
run; rc=$?
[[ "$rc" -eq 0 && "$(head -n1 "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" ]] || { echo "FAIL case가3: calls=[$(cat "$calls")]"; exit 1; }
#     purge 가 실패하면 DKMS 는 지우지 않고 경고만 남긴 채 종료 0(설치 계속).
reset; PURGE_RC=100
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" && "$(cat "$err")" == "[WARN] 설정이 끝나지 않은 NVIDIA ${V590} 패키지 묶음 purge 실패(${BUNDLE0}) — 설치를 계속한다" ]] \
  || { echo "FAIL case가4: rc=$rc calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
#     모듈이 로드되지 않은 노드(/proc/driver/nvidia/version 없음)도 정리한다.
reset; LOADED=""
run; rc=$?
[[ "$rc" -eq 0 && "$(head -n1 "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" ]] || { echo "FAIL case가5: calls=[$(cat "$calls")]"; exit 1; }
#     DKMS 삭제 호출 자체가 실패해도(nsenter 실패 등) 종료 0(설치 계속).
reset; DKMS_RC=1
run; rc=$?
[[ "$rc" -eq 0 && "$(tail -n1 "$calls")" == "dkms remove nvidia/590.44.01 --all 2>/dev/null" ]] || { echo "FAIL case가6: rc=$rc calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
#     dpkg 가 중단 상태라 첫 purge 가 실패해도(dpkg was interrupted) dpkg --configure -a 뒤 두 번째 호출이 같은 묶음을 purge 하고 DKMS 를 지운다.
reset; PURGE_RC=100; PURGE_RC_NEXT=0
( set -Eeuo pipefail; purge_unconfigured_nvidia_pkgs; purge_unconfigured_nvidia_pkgs ) >"$out" 2>"$err"; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}"$'\n'"${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}"$'\n'"dkms remove nvidia/590.44.01 --all 2>/dev/null" ]] \
  || { echo "FAIL case가7: rc=$rc calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
#     그 사이 dpkg --configure -a 가 590 설정을 끝냈으면(iF·iU → ii) 두 번째 호출은 상태를 다시 조회해 정리할 것이 없다 — 첫 호출의 상태를 다시 쓰지 않는다.
reset; PURGE_RC=100
( set -Eeuo pipefail; purge_unconfigured_nvidia_pkgs; STATES="${STATES//iF  /ii  }"; STATES="${STATES//iU  /ii  }"; purge_unconfigured_nvidia_pkgs ) >"$out" 2>"$err"; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" && "$(wc -l < "$queries")" -eq 2 ]] \
  || { echo "FAIL case가8: rc=$rc calls=[$(cat "$calls")] queries=$(wc -l < "$queries") err=[$(cat "$err")]"; exit 1; }

# (나) 미완료 패키지 버전이 정책 버전과 같다 → 정리하지 않는다(같은 버전의 빌드 실패는 설치 단계가 설치 실패로 알린다).
reset; DRIVER_VERSION=590.44.01
run; rc=$?; none case나
[[ "$(cat "$out")" == *"정책 590.44.01 과 같은 버전이라 정리하지 않는다" ]] || { echo "FAIL case나: out=[$(cat "$out")]"; exit 1; }

# (다) 미완료 패키지 버전이 로드된 모듈 버전과 같다 → 정리하지 않는다.
reset; LOADED="${NVRM590}"
run; rc=$?; none case다
[[ "$(cat "$out")" == *"로드된 모듈(590.44.01)과 같은 버전이라 정리하지 않는다" ]] || { echo "FAIL case다: out=[$(cat "$out")]"; exit 1; }

# (라) 묶음에 hold 된 패키지가 하나라도 있다(설정이 끝난 libnvidia-gl) → 정리하지 않고 hold 도 바꾸지 않는다. 묶음 밖 hold(kubeadm)는 상관없다(가).
reset; STATES="${STATES0/ii  libnvidia-gl/hi  libnvidia-gl}"
run; rc=$?; none case라
[[ "$(cat "$err")" == *"hold 된 패키지(libnvidia-gl)가 있다"* ]] || { echo "FAIL case라: err=[$(cat "$err")]"; exit 1; }
#     설정 미완료 패키지 자신이 hold(hF)여도 같다.
reset; STATES="${STATES0/iF  nvidia-dkms-open/hF  nvidia-dkms-open}"
run; rc=$?; none case라2
[[ "$(cat "$err")" == *"hold 된 패키지(nvidia-dkms-open)가 있다"* ]] || { echo "FAIL case라2: err=[$(cat "$err")]"; exit 1; }

# (마) 모의 실행이 묶음 밖 패키지(묶음에 의존하는 설치 패키지)도 제거 대상으로 내면 purge 하지 않는다 — 경고에 그 이름. Purg·Remv 형식 둘 다.
for fmt in Purg Remv; do
  reset; SIM_EXTRA="${fmt} cuda-drivers-590 [590.44.01-1]"$'\n'"${fmt} libnvidia-gl:i386 [${V590}]"$'\n'
  run; rc=$?
  [[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" && "$(cat "$err")" == "[WARN] 설정이 끝나지 않은 NVIDIA ${V590} 패키지 묶음 purge 가 묶음 밖 패키지(cuda-drivers-590 libnvidia-gl:i386)도 제거하므로 정리하지 않고 설치를 계속한다" ]] \
    || { echo "FAIL case마: [$fmt] rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
done

# (바) 모의 실행이 실패하면(출력이 묶음뿐이어도) purge 하지 않는다.
reset; SIM_RC=100
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" && "$(cat "$err")" == "[WARN] 설정이 끝나지 않은 NVIDIA ${V590} 패키지 묶음 purge 의 모의 실행 실패(${BUNDLE0}) — 정리하지 않고 설치를 계속한다" ]] \
  || { echo "FAIL case바: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }

# (사) 설정 미완료 NVIDIA 패키지가 없다 → apt·dkms 호출 0회, 로그 없음, 종료 0. 드라이버 버전이 아닌 nvidia 이름 패키지(container toolkit 1.17.8)만
#     미완료여도 같다 — 그 버전의 묶음(toolkit·libnvidia-container)을 지우지 않는다.
reset; STATES="${STATES0//iF  /ii  }"; STATES="${STATES//iU  /ii  }"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$simcalls" && ! -s "$out" && ! -s "$err" ]] || { echo "FAIL case사: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
STATES="${STATES/ii  nvidia-container-toolkit/iF  nvidia-container-toolkit}"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$simcalls" && ! -s "$out" && ! -s "$err" ]] || { echo "FAIL case사2: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
#     드라이버 패키지와 toolkit 이 함께 미완료면 드라이버 버전만 본다 — 묶음에 toolkit 은 들지 않는다.
reset; STATES="${STATES0/ii  nvidia-container-toolkit/iF  nvidia-container-toolkit}"
run; rc=$?
[[ "$rc" -eq 0 && "$(head -n1 "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" ]] || { echo "FAIL case사3: calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }

# (아) VERSION_SOURCE=Host 면 정리하지 않는다. DRIVER_VERSION 이 비었거나 버전이 아니어도(패키지 이름) 정리하지 않는다.
reset; VERSION_SOURCE=Host
run; rc=$?; none case아
[[ "$(cat "$out")" == *"VERSION_SOURCE=Host 라 정리하지 않는다" ]] || { echo "FAIL case아: out=[$(cat "$out")]"; exit 1; }
for dv in "" nvidia-driver-580-open; do
  reset; DRIVER_VERSION="$dv"
  run; rc=$?; none "case아2[$dv]"
  [[ "$(cat "$out")" == *"정책 DRIVER_VERSION(${dv:-unset})과 버전을 비교할 수 없어 정리하지 않는다" ]] || { echo "FAIL case아2[$dv]: out=[$(cat "$out")]"; exit 1; }
done

# (자) 계열 번호만 있는 정책: 미완료 패키지의 계열(590)이 정책 계열과 다르면(580) 정리하고, 같으면(590) 정리하지 않는다.
reset; DRIVER_VERSION=580
run; rc=$?
[[ "$rc" -eq 0 && "$(head -n1 "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" ]] || { echo "FAIL case자: 다른 계열 calls=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
reset; DRIVER_VERSION=590
run; rc=$?; none case자2
[[ "$(cat "$out")" == *"정책 590 과 같은 버전이라 정리하지 않는다" ]] || { echo "FAIL case자2: out=[$(cat "$out")]"; exit 1; }
#     계열 번호가 앞부분만 같은 다른 계열(59)은 같은 계열이 아니다.
reset; DRIVER_VERSION=59
run; rc=$?
[[ "$rc" -eq 0 && -s "$calls" ]] || { echo "FAIL case자3: 59 를 590 과 같은 계열로 봤다 out=[$(cat "$out")]"; exit 1; }

# (기타) 설정 미완료 드라이버 패키지의 버전이 여럿이면 정리하지 않는다.
reset; STATES="${STATES0}iU  nvidia-utils-595 595.58.03-0ubuntu1"$'\n'
run; rc=$?; none case여럿
[[ "$(cat "$err")" == *"의 버전이 여럿이다"* ]] || { echo "FAIL case여럿: err=[$(cat "$err")]"; exit 1; }

# (차) 정리하지 못한 채 CUDA 고정 패키지 설치가 실패하면 사유에 남은 미완료 패키지 이름과 버전을 적고, 저장소 확인 문구는
#     쓰지 않는다. 미완료 패키지가 없을 때만 저장소 확인 문구다. 두 경우 모두 종료 코드 2 는 같다.
reset; PINPKG_RC=100
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && "$INSTALL_FAIL_MSG" == "CUDA 저장소 고정 패키지 nvidia-driver-pinning-580.178.04 설치 실패 — 설정이 끝나지 않은 NVIDIA 패키지(nvidia-dkms-open=${V590} nvidia-driver-open=${V590})가 남아 있어"* \
   && "$INSTALL_FAIL_MSG" != *"CUDA 저장소에 있는지"* ]] \
  || { echo "FAIL case차: rc=$rc msg=[$INSTALL_FAIL_MSG]"; exit 1; }
grep -q 'apt-get install -y --allow-downgrades nvidia-driver-pinning-580.178.04' "$calls" || { echo "FAIL case차: 고정 패키지 설치를 시도하지 않았다 calls=[$(cat "$calls")]"; exit 1; }
reset; PINPKG_RC=100; STATES="${STATES0//iF  /ii  }"; STATES="${STATES//iU  /ii  }"
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && "$INSTALL_FAIL_MSG" == "CUDA 저장소 고정 패키지 nvidia-driver-pinning-580.178.04 설치 실패 — 정책 버전 580.178.04 이 CUDA 저장소에 있는지 확인한다(apt-cache policy nvidia-driver-pinning-580.178.04)" ]] \
  || { echo "FAIL case차2: rc=$rc msg=[$INSTALL_FAIL_MSG]"; exit 1; }

# (카) dpkg 상태 조회가 실패하면 정리하지 않고 사유 한 줄, 종료 0. 조회 출력이 비면 로그 없이 종료 0.
reset; QUERY_RC=2
run; rc=$?; none case카
[[ "$(cat "$err")" == "[WARN] NVIDIA 패키지 상태 조회 실패 — 설정이 끝나지 않은 패키지를 정리하지 않고 설치를 계속한다" ]] || { echo "FAIL case카: err=[$(cat "$err")]"; exit 1; }
reset; STATES=""
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$simcalls" && ! -s "$out" && ! -s "$err" ]] || { echo "FAIL case카2: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }

# (타) 미완료 버전이 세 자리 계열 꼴이지만 업스트림 버전을 뽑지 못하면(590.44.01+x-1) 정리하지 않는다 — 빈 버전으로 dkms remove 를 부르지 않는다.
reset; STATES="${STATES0//${V590}/590.44.01+x-1}"
run; rc=$?; none case타
[[ "$(cat "$out")" == *"정책 DRIVER_VERSION(580.178.04)과 버전을 비교할 수 없어 정리하지 않는다" ]] || { echo "FAIL case타: out=[$(cat "$out")]"; exit 1; }

# (파) 모의 실행이 묶음의 패키지 하나(nvidia-firmware)를 제거 대상으로 내지 않으면 purge 하지 않는다 — 경고에 빠진 이름.
reset; SIM_DROP=nvidia-firmware
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" && "$(cat "$err")" == "[WARN] 설정이 끝나지 않은 NVIDIA ${V590} 패키지 묶음 purge 의 모의 실행이 묶음의 패키지(nvidia-firmware)를 제거 대상으로 내지 않아 정리하지 않고 설치를 계속한다" ]] \
  || { echo "FAIL case파: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }

# (하) 드라이버 핵심 패키지(이름이 nvidia-dkms·nvidia-driver·nvidia-kernel- 로 시작, 버전 고정 패키지는 빼고) 하나만 미완료여도 정리한다.
for p in nvidia-dkms-open nvidia-driver-open nvidia-kernel-source-open; do
  reset; STATES="${STATES0//iF  /ii  }"; STATES="${STATES//iU  /ii  }"; STATES="${STATES/ii  ${p} /iU  ${p} }"
  run; rc=$?
  [[ "$rc" -eq 0 && "$(head -n1 "$calls")" == "${HOST_PKG_ENV} apt-get purge -y ${BUNDLE0}" ]] || { echo "FAIL case하[$p]: calls=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
done
#     미완료가 핵심 패키지가 아닌 것뿐이면 정리하지 않는다 — Ubuntu 저장소 nvidia-settings(드라이버 버전을 따르지 않는 510.47.03), 590 묶음의 라이브러리,
#     590 버전 고정 패키지(빌드하지 않는다).
for c in 하2 하3 하4; do
  reset; STATES="${STATES0//iF  /ii  }"; STATES="${STATES//iU  /ii  }"
  if [[ "$c" == 하2 ]]; then STATES="${STATES}iU  nvidia-settings 510.47.03-0ubuntu1"$'\n'
  elif [[ "$c" == 하3 ]]; then STATES="${STATES/ii  libnvidia-compute /iU  libnvidia-compute }"
  else STATES="${STATES/ii  nvidia-driver-pinning-590.44.01 /iU  nvidia-driver-pinning-590.44.01 }"; fi
  run; rc=$?; none "case$c"
  [[ "$(cat "$out")" == *"에 드라이버 핵심 패키지(nvidia-dkms·nvidia-driver·nvidia-kernel-)가 없어 정리하지 않는다" ]] || { echo "FAIL case$c: out=[$(cat "$out")]"; exit 1; }
done

# (거) 미완료 목록의 버전이 조회한 상태의 어느 패키지와도 맞지 않아 묶음이 비면(같은 출력에서 고르면 생기지 않는다) 빈 목록으로 모의 실행·purge·dkms 를
#     부르지 않고 로그 없이 종료 0.
reset
( set -Eeuo pipefail; nvidia_unconfigured_pkgs() { echo "nvidia-dkms-595=595.58.03-0ubuntu1"; }; purge_unconfigured_nvidia_pkgs ) >"$out" 2>"$err"; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$simcalls" && ! -s "$out" && ! -s "$err" ]] \
  || { echo "FAIL case거: rc=$rc calls=[$(cat "$calls")] sim=[$(cat "$simcalls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }

# (호출 위치) 실행부는 설치 앞 정리의 잠금 대기(apt_wait) 뒤, 첫 dpkg 설정 마무리(dpkg --configure -a) 앞에서 부르고, 그 마무리 뒤에 한 번 더 부른다(dpkg 가
#     중단 상태라 첫 purge 가 실패한 경우) — 그 뒤의 apt 실행은 모두 이 정리 뒤다.
read -r call_at call2_at <<< "$(grep -n '^purge_unconfigured_nvidia_pkgs$' "$ep" | cut -d: -f1 | paste -sd' ' -)"
pre_at="$(grep -n '^# --- PRE-INSTALL CLEANUP ---$' "$ep" | cut -d: -f1)"
wait_at="$(awk -v s="${pre_at:-0}" 'NR > s && /^if ! apt_wait; then$/ { print NR; exit }' "$ep")"
conf_at="$(grep -n "^ns \"\${HOST_PKG_ENV} dpkg --configure -a 2>/dev/null || true\"$" "$ep" | cut -d: -f1)"
first_apt_at="$(awk -v s="${pre_at:-0}" 'NR > s && /^(apt_update|apt_install)/ { print NR; exit }' "$ep")"
[[ "$(grep -c '^ *purge_unconfigured_nvidia_pkgs$' "$ep")" == "2" && -n "$pre_at" && -n "$wait_at" && -n "$conf_at" && -n "$first_apt_at" && -n "${call2_at:-}" \
   && "$wait_at" -lt "$call_at" && "$call_at" -lt "$conf_at" && "$conf_at" -lt "$call2_at" && "$call2_at" -lt "$first_apt_at" ]] \
  || { echo "FAIL case호출: call_at=$call_at call2_at=${call2_at:-} pre_at=$pre_at wait_at=$wait_at conf_at=$conf_at first_apt_at=$first_apt_at"; exit 1; }

echo "PASS: unconfigured-purge_test"
