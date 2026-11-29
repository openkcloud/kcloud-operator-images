#!/usr/bin/env bash
# ============================================================
# nvidia-blacklist_test.sh: unattended-upgrades nvidia blacklist 적용 시험
# 상세: write_unattended_blacklist 가 nvidia 접두 8개와 CUDA 계열 번호 없는 이름을 담은 드롭인을 멱등하게 쓰는지
#       검증한다. unattended-upgrades+graphics-drivers PPA 가 재부팅마다 드라이버를
#       대역외로 되돌리는 경로의 회귀를 막는다.
# 생성일: 2026-09-17 | 수정일: 2026-11-29
# ============================================================
set -uo pipefail
# root 로 실행하면 거부한다(종료 1) — 가짜 ns 가 호스트 명령 문자열(드롭인 쓰기)을 이 기계의 셸로 실제 실행한다. 건너뛰기(종료 0)는 통과로 집계되므로
#   쓰지 않는다.
[[ "$(id -u)" -ne 0 ]] || { echo "REFUSE: root 로 실행하지 않는다 — 일반 사용자로 실행한다" >&2; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FAILED=0

# ns 는 원래 nsenter 로 호스트에서 도는 래퍼다. 시험에서는 로컬에서 그대로 실행해
# stdin(heredoc)이 로컬 cat 으로 흘러가게 한다.
ns() { bash -c "$1"; }

check() {
  local label="$1" want="$2" got="$3"
  if [[ "${got}" != "${want}" ]]; then
    echo "  [FAIL] ${label}: got '${got}', want '${want}'"
    FAILED=1
  else
    echo "  [ok]   ${label}"
  fi
}

LIB="${HERE}/nvidia-blacklist.sh"
if [[ ! -f "${LIB}" ]]; then
  echo "  [FAIL] ${LIB} 이 없다"
  echo "FAIL"
  exit 1
fi
# shellcheck source=/dev/null
source "${LIB}"

if ! declare -F write_unattended_blacklist >/dev/null; then
  echo "  [FAIL] write_unattended_blacklist 가 정의되지 않았다"
  echo "FAIL"
  exit 1
fi

TMPFILE="$(mktemp)"
trap 'rm -f "${TMPFILE}"' EXIT
export NVIDIA_BLACKLIST_PATH="${TMPFILE}"

write_unattended_blacklist
check "쓰기 성공(exit 0)" 0 "$?"
check "파일 생성됨" yes "$([[ -s "${TMPFILE}" ]] && echo yes || echo no)"

for pat in nvidia-driver- nvidia-dkms- nvidia-kernel- nvidia-compute-utils- \
           nvidia-utils- nvidia-firmware- libnvidia- xserver-xorg-video-nvidia; do
  check "패턴 포함: ${pat}" yes \
    "$(grep -q -- "\"${pat}" "${TMPFILE}" && echo yes || echo no)"
done

# unattended-upgrades 는 항목마다 re.match(항목, 패키지 이름)으로 고른다(이름 앞에 맞춘 정규식). CUDA 저장소 590 이상 계열의 계열 번호 없는 드라이버
# 이름도 걸려야 하고, 정확한 이름 항목이 드라이버가 아닌 패키지까지 넓히지는 않는다.
blocked() {
  local name="$1" pat
  while IFS= read -r pat; do
    [[ "${name}" =~ ^${pat#^} ]] && return 0
  done < <(sed -n 's/^Unattended-Upgrade::Package-Blacklist:: "\(.*\)";$/\1/p' "${TMPFILE}")
  return 1
}
for name in nvidia-driver nvidia-driver-open nvidia-dkms nvidia-dkms-open nvidia-firmware nvidia-headless nvidia-headless-open \
            nvidia-headless-no-dkms nvidia-headless-no-dkms-open nvidia-kernel-common nvidia-kernel-source-open libnvidia-gl nvidia-driver-580; do
  check "차단: ${name}" yes "$(blocked "${name}" && echo yes || echo no)"
done
for name in nvidia-container-toolkit nvidia-modprobe nvidia-driverx; do
  check "차단 안 함: ${name}" no "$(blocked "${name}" && echo yes || echo no)"
done

check "Unattended-Upgrade::Package-Blacklist 형식" yes \
  "$(grep -q '^Unattended-Upgrade::Package-Blacklist:: "' "${TMPFILE}" && echo yes || echo no)"

# apt-config 로 실제 파싱 가능한지(문법 오류 없이 로드되는지) 확인.
if command -v apt-config >/dev/null 2>&1; then
  check "apt-config 로 파싱 가능" 0 \
    "$(apt-config -c="${TMPFILE}" dump >/dev/null 2>&1; echo $?)"
fi

BEFORE="$(cat "${TMPFILE}")"
write_unattended_blacklist
AFTER="$(cat "${TMPFILE}")"
check "멱등(두 번 써도 내용 동일)" yes "$([[ "${BEFORE}" == "${AFTER}" ]] && echo yes || echo no)"
check "멱등(중복 누적 없음)" 1 "$(grep -c -- '"nvidia-driver-' "${TMPFILE}")"

if [[ "${FAILED}" -ne 0 ]]; then
  echo "FAIL"
  exit 1
fi
echo "PASS"
