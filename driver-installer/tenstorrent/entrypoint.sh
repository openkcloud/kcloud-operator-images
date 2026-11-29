#!/usr/bin/env bash
# ============================================================
# entrypoint.sh: Tenstorrent tt-kmd 드라이버 설치 (DaemonSet + install Job 겸용)
# 상세: 이미지에 baked 된 tt-kmd 소스(air-gap)를 DKMS 로 빌드/설치 → modprobe →
#       RUN_MODE=job 이면 self-check 후 exit 0, daemonset 이면 상시 헬스 루프.
#       노드 커널용 prebuilt .ko 가 이미지에 있으면 DKMS 없이 그 모듈을 설치한다. DKMS 는 헤더가 있는 모든 설치 커널에
#       빌드하고(로드는 실행 커널만), 호스트에 없는 dkms·컴파일러(gcc·make → build-essential)·헤더는 apt 로 설치한다.
#       안전장치: SKIP_ON_PASSTHROUGH / ALLOW_DOWNGRADE / VERSION_SOURCE=Host / idempotent skip.
# 생성일: 2026-04-22 | 수정일: 2026-11-29
# ============================================================
set -euo pipefail
[[ "${DEBUG:-0}" == "1" ]] && set -x

# ----- helpers -----
ns() { nsenter --target 1 --mount --uts --ipc --net --pid -- bash -lc "$*"; }

log_info()  { echo "[INFO]  $*"; }
log_warn()  { echo "[WARN]  $*" >&2; }
log_error() { echo "[ERR]   $*" >&2; }

MARKER_DIR="/var/lib/kcloud-operator"

# RUN_MODE: daemonset(기본)=상주 healthcheck 루프, job=설치 후 exit 0.
RUN_MODE="${RUN_MODE:-daemonset}"
# 안전장치 env (기본값 = 기존 동작 보존)
#   SKIP_ON_PASSTHROUGH (기본 true): Tenstorrent 장치가 모두 vfio-pci(passthrough)에 묶여 있으면 설치 보류(NVIDIA·Furiosa 와 같은 규칙)
SKIP_ON_PASSTHROUGH="${SKIP_ON_PASSTHROUGH:-true}"
ALLOW_DOWNGRADE="${ALLOW_DOWNGRADE:-false}"
VERSION_SOURCE="${VERSION_SOURCE:-Policy}"

# 설치 대상 버전: 이미지에 baked 된 소스 버전(TT_KMD_VERSION)이 권위값이다.
# DRIVER_VERSION(DIP policy)과 다르면 경고만 하고 baked 버전으로 진행한다
# (이미지↔버전은 1:1 로 빌드되므로 tag 와 version 을 함께 bump 하는 것이 정상 운영).
TARGET_VERSION="${TT_KMD_VERSION:-}"
DRIVER_VERSION="${DRIVER_VERSION:-}"

require_host_ns() {
  if [[ ! -e /proc/1/ns/mnt ]]; then
    log_error "Need --pid=host & privileged to nsenter host namespace"
    exit 1
  fi
}

tt_module_loaded() {
  ns "lsmod 2>/dev/null | grep -q '^tenstorrent'" && return 0 || return 1
}

tt_device_present() {
  ns "ls /dev/tenstorrent/ >/dev/null 2>&1" && return 0 || return 1
}

# 현재 로드/설치된 tenstorrent 버전(installed) 반환. 없으면 빈 문자열.
# prebuilt 설치는 DKMS 기록을 남기지 않으므로 sysfs(/sys/module/tenstorrent/version)를
# 먼저 읽고, 값이 없으면 기존 dkms status 파싱으로 대체한다.
current_tt_version() {
  local v=""
  v="$(ns "cat /sys/module/tenstorrent/version 2>/dev/null || true" 2>/dev/null | tr -d ' ')" || true
  if [[ -n "$v" ]]; then
    echo "$v"
    return 0
  fi
  ns "dkms status tenstorrent 2>/dev/null | grep -m1 installed | sed -E 's#tenstorrent[/,] *([0-9][^,]*).*#\\1#' | tr -d ' '" 2>/dev/null || true
}

# 버전 비교: $1 > $2 이면 0(true). dpkg 로 판정, 실패 시 정수 major 비교 fallback.
ver_gt() {
  local a="$1" b="$2" am bm
  if ns "dpkg --compare-versions '${a}' gt '${b}'" >/dev/null 2>&1; then
    return 0
  elif ns "dpkg --compare-versions '${a}' le '${b}'" >/dev/null 2>&1; then
    return 1
  fi
  am="${a%%.*}"; bm="${b%%.*}"
  if [[ "$am" =~ ^[0-9]+$ && "$bm" =~ ^[0-9]+$ && "$am" -gt "$bm" ]]; then
    return 0
  fi
  return 1
}

# 기존(구버전) tenstorrent 모듈 언로드 + DKMS 제거. 업그레이드/다운그레이드 전 호출.
unload_old() {
  local old="$1"
  log_info "기존 tenstorrent ${old} 언로드 시작 (버전 변경 → ${TARGET_VERSION})"
  local i
  for i in $(seq 1 10); do
    ns "rmmod tenstorrent 2>/dev/null || true"
    if ! ns "lsmod | grep -q '^tenstorrent'"; then
      log_info "rmmod tenstorrent 성공 (시도 ${i})"
      break
    fi
    local refs
    refs=$(ns "cat /proc/modules 2>/dev/null | grep '^tenstorrent ' | awk '{print \$3}'" || echo "?")
    log_warn "tenstorrent 참조 카운트 ${refs} — 3초 후 재시도 ${i}/10"
    sleep 3
  done
  if ns "lsmod | grep -q '^tenstorrent'"; then
    log_error "rmmod 실패 — 모듈이 사용 중(refcount>0). drain 후 재시도 필요"
    return 1
  fi
  ns "dkms remove -m tenstorrent -v ${old} --all 2>/dev/null || true"
  return 0
}

# 호스트 PCI 를 순회하며 Tenstorrent(0x1e52) 장치의 "<total> <installable>" 개수를 낸다. installable 은 vfio-pci 가 아닌
#   (tenstorrent·미바인딩) 장치 수다. 집계는 ns 한 번(호스트 mount namespace)에서 한다.
tt_device_bindings() {
  ns 'total=0; installable=0
    for d in /sys/bus/pci/devices/*/; do
      [ "$(cat "${d}vendor" 2>/dev/null)" = "0x1e52" ] || continue
      total=$((total+1))
      bound=""
      [ -L "${d}driver" ] && bound="$(basename "$(readlink "${d}driver")")"
      [ "$bound" = "vfio-pci" ] || installable=$((installable+1))
    done
    echo "$total $installable"'
}

# tt_has_installable_device: 설치 대상 장치가 있으면 0 — vfio-pci 가 아닌 장치가 하나라도 있거나 장치가 아예 없는 노드(가드 미적용).
#   장치가 있는데 모두 vfio-pci(passthrough)에 묶였으면 1.
tt_has_installable_device() {
  local total=0 installable=0
  read -r total installable <<< "$(tt_device_bindings 2>/dev/null | tail -n1)" || true
  [[ "${total:-0}" =~ ^[0-9]+$ ]] || total=0
  [[ "${installable:-0}" =~ ^[0-9]+$ ]] || installable=0
  (( total == 0 || installable > 0 ))
}

# tt_apt_wait: 호스트 dpkg/apt 잠금이 풀릴 때까지 2초 간격으로 최대 180회(360초) 기다린다. 잠금 파일은 지우지 않는다 — 잡은 apt 가
#   도는 중에 지우면 두 프로세스가 dpkg 상태를 함께 써 깨진다. 시간이 넘으면 잠금을 잡은 프로세스를 사유로 오류 로그에 남기고 1.
tt_apt_wait() {
  local holders
  if holders="$(ns '
    locks="/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock"
    for i in $(seq 1 180); do
      fuser $locks >/dev/null 2>&1 || exit 0
      sleep 2
    done
    for l in $locks; do
      p="$(fuser "$l" 2>/dev/null | xargs)"
      [ -z "$p" ] || echo "$l: $(ps -o pid=,comm= -p "${p// /,}" 2>/dev/null | xargs)"
    done
    exit 1')"; then
    return 0
  fi
  log_error "dpkg/apt 잠금이 360초 넘게 풀리지 않았다(잡은 프로세스: $(printf '%s' "${holders:-확인 불가}" | paste -sd';' -)) — 잠금 파일은 지우지 않는다, 그 작업이 끝난 뒤 다시 시도한다"
  return 1
}

# tt_missing_build_pkgs <커널>: DKMS 빌드에 필요한데 호스트에 없는 패키지를 낸다 — dkms, build-essential(gcc·make 가 없을 때. 메타
#   패키지 자체는 빌드에 필요 없고, dkms 가 있는 노드는 gcc·make 가 있어도 build-essential 이 없을 수 있다), 그 커널의 헤더(커널
#   build 디렉터리도 linux-headers 패키지도 없을 때). 모두 있으면 빈 출력. command -v 는 이름 하나씩 본다(여러 이름은 하나만 있어도 0).
tt_missing_build_pkgs() {
  local k="$1" out=""
  ns "command -v dkms >/dev/null 2>&1" || out="dkms"
  ns "command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1" || out="${out:+${out} }build-essential"
  if ! ns "[ -d /lib/modules/${k}/build ]" && ! ns "dpkg -s linux-headers-${k} >/dev/null 2>&1"; then
    out="${out:+${out} }linux-headers-${k}"
  fi
  printf '%s' "${out}"
}

# ensure_tt_build_tools <커널>: 빠진 빌드 도구·헤더를 호스트 apt 로 설치한다(새 노드는 dkms 가 없어 "dkms: command not found" 로
#   실패했다). 새 노드는 apt 목록이 비어 있을 수 있어 먼저 갱신한다. 잠금은 기다린다. 설치가 실패해도 dkms·헤더가 있으면(빠진 것이
#   build-essential 뿐) 경고하고 빌드를 시도한다 — gcc·make 가 정말 없으면 DKMS 빌드가 그 사유로 실패한다. 설치는
#   NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l 환경에서 한다 — Ubuntu 24.04 의 needrestart 는 설치 뒤 호스트 서비스(containerd·
#   networkd·resolved·ssh 등)를 재시작해 노드의 컨테이너 런타임과 이름 해석을 끊는다(변수는 호스트 apt 프로세스의 환경에 있어야 훅이 읽는다).
#   억제는 재시작 판정을 미룰 뿐이다 — 억제된 실행은 훅이 /run/needrestart/unpacked 표식을 지우지 않으므로, 억제 없이 도는 다음 apt 실행
#   (unattended-upgrades·관리자)이 재시작을 판정한다(재부팅하면 표식이 사라진다).
#   반환: 0 다 있음·설치함·build-essential 만 실패, 1 잠금 대기 실패·dkms·헤더 설치 실패(사유는 로그).
ensure_tt_build_tools() {
  local pkgs left
  pkgs="$(tt_missing_build_pkgs "$1")"
  [[ -n "${pkgs}" ]] || return 0
  log_info "호스트에 없는 DKMS 빌드 도구 설치: ${pkgs}"
  tt_apt_wait || return 1
  ns "apt-get update -y" || log_warn "apt-get update 실패 — 있는 목록으로 설치를 시도한다"
  tt_apt_wait || return 1
  if ! ns "DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y --no-install-recommends ${pkgs}"; then
    left="$(tt_missing_build_pkgs "$1")"
    if [[ -z "${left}" || "${left}" == "build-essential" ]]; then
      log_warn "DKMS 빌드 도구 설치 실패: ${pkgs} — dkms·헤더는 있어 빌드를 시도한다${left:+(gcc·make 가 없으면 빌드가 실패한다)}"
      return 0
    fi
    log_error "DKMS 빌드 도구 설치 실패: ${pkgs} — 노드 apt 저장소 접근을 확인한다(빠진 것: ${left})"
    return 1
  fi
}

# tt_header_kernels: 헤더가 있는(/lib/modules/<커널>/build 가 디렉터리인) 설치 커널을 한 줄에 하나 낸다.
tt_header_kernels() {
  ns 'for d in /lib/modules/*/; do [ -d "${d}build" ] && basename "$d"; done; true'
}

# tt_dkms_build_install <버전> <커널>: 그 커널용 tenstorrent DKMS 모듈을 빌드·설치한다(로드하지 않는다). 실패면 make.log 꼬리를 남기고 1.
tt_dkms_build_install() {
  local ver="$1" k="$2"
  if ! ns "dkms build -m tenstorrent -v ${ver} -k ${k}"; then
    log_error "DKMS 빌드 실패 (tenstorrent/${ver}, kernel ${k})"
    ns "find /var/lib/dkms/tenstorrent/${ver} -name make.log 2>/dev/null -exec tail -n 60 {} \\;" || true
    return 1
  fi
  if ! ns "dkms install -m tenstorrent -v ${ver} -k ${k} --force"; then
    log_error "DKMS install 실패 (tenstorrent/${ver}, kernel ${k})"
    return 1
  fi
}

# tt_dkms_install_all <버전> <실행 커널>: 같은 버전의 DKMS 잔재를 지우고 다시 add 한 뒤 헤더가 있는 모든 설치 커널에 build·install
#   한다(로드하지 않는다). 실행 커널만 빌드하면 이미 설치된 다음 부팅 커널에는 모듈이 없다 — 옛 버전 DKMS 는 unload_old 가 모든
#   커널에서 지우므로 재부팅 뒤 장치가 사라진다. 실행 커널의 실패만 1 이고 다른 커널은 경고한다(그 커널로 부팅하면 설치 Job 이
#   다시 빌드한다).
tt_dkms_install_all() {
  local ver="$1" kver="$2" k kernels=()
  ns "dkms remove -m tenstorrent -v ${ver} --all 2>/dev/null || true"
  ns "dkms add -m tenstorrent -v ${ver} 2>/dev/null || true"
  tt_dkms_build_install "${ver}" "${kver}" || return 1
  mapfile -t kernels < <(tt_header_kernels)
  for k in "${kernels[@]}"; do
    [[ -n "${k}" && "${k}" != "${kver}" ]] || continue
    log_info "설치된 다른 커널 ${k} 에도 tenstorrent ${ver} 빌드"
    tt_dkms_build_install "${ver}" "${k}" || log_warn "커널 ${k} 용 tenstorrent ${ver} 빌드 실패 — 그 커널로 부팅하면 모듈이 없다"
  done
}

# baked tt-kmd 소스를 DKMS 로 빌드/설치 (air-gap: 런타임 clone 없음).
install_tt_dkms() {
  local ver="$1" kver
  kver=$(ns "uname -r")

  # prebuilt 분기: 이미지에 이 커널용 .ko 가 함께 구워져 있으면 DKMS 빌드 없이 설치한다.
  # install Job 은 host /lib/modules 를 컨테이너 /lib/modules 로 마운트하므로
  # (internal/driverjob/job.go 의 host-modules VolumeMount), 컨테이너에서 그 경로에 쓰면
  # host 의 /lib/modules 에 그대로 반영된다. depmod·modprobe 는 host 네임스페이스에서 수행한다.
  local host_modules_root="/lib/modules"   # host /lib/modules 의 컨테이너 마운트 지점(job.go 와 일치)
  local prebuilt_ko="/opt/tt-kmd-ko/${kver}/tenstorrent.ko"
  if [[ -f "${prebuilt_ko}" ]]; then
    local prebuilt_vermagic
    prebuilt_vermagic="$(cat "/opt/tt-kmd-ko/${kver}/vermagic" 2>/dev/null || true)"
    log_info "prebuilt module found for ${kver}: ${prebuilt_vermagic}"
    install -D -m 0644 "${prebuilt_ko}" "${host_modules_root}/${kver}/updates/dkms/tenstorrent.ko" || {
      log_error "prebuilt module copy failed for ${kver}"
      return 1
    }
    ns "depmod -a ${kver}" || {
      log_error "depmod failed for ${kver}"
      return 1
    }
    if ! ns "modprobe tenstorrent"; then
      log_error "prebuilt modprobe 실패 (vermagic 불일치 또는 Secure Boot 서명 거부 가능: ${prebuilt_vermagic})"
      ns "dmesg 2>/dev/null | grep -i tenstorrent | tail -20" || true
      return 1
    fi
    log_info "prebuilt module for ${kver} installed (dkms skipped)"
    return 0
  fi

  local src_host="/usr/src/tenstorrent-${ver}"   # host /usr/src (bind-mount) — DKMS 기본 sourcetree
  local src_baked="/opt/tt-kmd-src/${ver}"        # 이미지 baked (host /usr/src 마운트에 가려지지 않는 경로)

  if [[ ! -f "${src_baked}/dkms.conf" ]]; then
    log_error "baked tt-kmd 소스 없음: ${src_baked} (이미지 빌드 오류 — TT_KMD_GIT_TAG 확인)"
    return 1
  fi

  # 실행 커널용 빌드 도구(dkms·build-essential)와 헤더가 호스트에 없으면 apt 로 설치한다. 다 있으면(air-gap 포함) apt 를 부르지 않는다.
  ensure_tt_build_tools "${kver}" || return 1

  # baked 소스 → host /usr/src (컨테이너 /usr/src 는 host bind-mount 이므로 host 에 반영됨)
  log_info "baked tt-kmd ${ver} 소스를 ${src_host} 로 전개"
  rm -rf "${src_host}"
  cp -a "${src_baked}" "${src_host}"

  # 헤더가 있는 모든 설치 커널에 빌드·설치하고, 로드는 실행 커널에서만 한다.
  tt_dkms_install_all "${ver}" "${kver}" || return 1
  ns "modprobe tenstorrent" || {
    log_error "DKMS install 후 modprobe tenstorrent 실패"
    ns "dmesg 2>/dev/null | grep -i tenstorrent | tail -20" || true
    return 1
  }
  log_info "tenstorrent ${ver} DKMS 빌드·설치·로드 완료"
  return 0
}

health_check() {
  tt_module_loaded || { log_warn "tenstorrent 모듈 미로드"; return 1; }
  tt_device_present || { log_warn "/dev/tenstorrent/* 디바이스 없음"; return 1; }
  return 0
}

# 시험 전용 진입점: 함수 정의만 필요할 때 여기서 멈춘다(아래 marker-migrate source·main 미실행). 함수는 모두 이 위에 둔다.
if [[ "${ENTRYPOINT_LIB_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

# 마커 디렉터리 개명 이관(npu-operator → kcloud-operator). 1회 수행되고 멱등이다.
# 아래 어떤 MARKER_DIR 사용보다 먼저 와야 한다.
# shellcheck source=/dev/null
. /usr/local/bin/marker-migrate.sh
migrate_marker_dir "${MARKER_DIR}"

# ============================================================
# MAIN
# ============================================================
log_info "Tenstorrent tt-kmd driver installer 시작 (RUN_MODE=${RUN_MODE})"
require_host_ns
ns "mkdir -p ${MARKER_DIR}"

if [[ -z "${TARGET_VERSION}" ]]; then
  log_error "TT_KMD_VERSION(baked) 미설정 — 이미지 빌드 오류"
  exit 1
fi

# --- PASSTHROUGH GUARD ---
# 호스트의 Tenstorrent 장치가 모두 vfio-pci(passthrough)에 묶인 노드면 드라이버 설치를 보류한다. 장치가 없는 노드는 가드를
# 적용하지 않는다(종전 동작). vfio-pci 가 아닌 장치가 하나라도 있으면 그대로 설치한다.
if [[ "${SKIP_ON_PASSTHROUGH}" != "false" ]] && ! tt_has_installable_device; then
  log_info "모든 Tenstorrent 장치가 vfio-pci(passthrough) 바인딩 — 드라이버 설치 보류"
  ns "touch ${MARKER_DIR}/passthrough-skip" || true
  ns "touch ${MARKER_DIR}/driver.ready" || true
  touch /tmp/driver-ready
  if [[ "${RUN_MODE}" == "job" ]]; then
    log_info "RUN_MODE=job + passthrough skip — 설치 대상 없음, exit 0"
    exit 0
  fi
  log_info "passthrough 노드 — idle 루프 진입 (드라이버 설치/모듈 로드 미수행)"
  while true; do sleep "${HEALTH_CHECK_INTERVAL:-30}"; done
fi
if [[ -n "${DRIVER_VERSION}" && "${DRIVER_VERSION}" != "${TARGET_VERSION}" ]]; then
  log_warn "DIP DRIVER_VERSION(${DRIVER_VERSION}) != baked TT_KMD_VERSION(${TARGET_VERSION}) — baked 버전으로 진행"
fi

CURRENT_VERSION="$(current_tt_version)"
LOADED=1; tt_module_loaded && LOADED=0
[[ -n "${CURRENT_VERSION}" ]] && log_info "기존 설치 버전 감지: ${CURRENT_VERSION} (loaded=$([[ $LOADED -eq 0 ]] && echo true || echo false))"

SKIP_INSTALL=0

# (c) VERSION_SOURCE=Host: 호스트 로드 버전을 존중, 설치 보류.
if [[ "${VERSION_SOURCE}" == "Host" && $LOADED -eq 0 && -n "${CURRENT_VERSION}" ]]; then
  log_info "VERSION_SOURCE=Host: 호스트 버전 ${CURRENT_VERSION} 존중 — 설치 보류"
  SKIP_INSTALL=1
fi

# idempotency: 로드된 버전이 target 과 동일하면 재설치 불필요.
if [[ $SKIP_INSTALL -eq 0 && $LOADED -eq 0 && "${CURRENT_VERSION}" == "${TARGET_VERSION}" ]]; then
  log_info "요청 버전 ${TARGET_VERSION} 이미 로드됨 — 설치 보류(idempotent)"
  SKIP_INSTALL=1
fi

# (b) 다운그레이드 가드: 기존 > target 이고 ALLOW_DOWNGRADE!=true 이면 기존 유지.
if [[ $SKIP_INSTALL -eq 0 && -n "${CURRENT_VERSION}" ]] \
   && ver_gt "${CURRENT_VERSION}" "${TARGET_VERSION}" && [[ "${ALLOW_DOWNGRADE}" != "true" ]]; then
  log_warn "기존 ${CURRENT_VERSION} > target ${TARGET_VERSION}; ALLOW_DOWNGRADE=false → 다운그레이드 보류, 기존 유지"
  SKIP_INSTALL=1
fi

if [[ $SKIP_INSTALL -eq 1 ]]; then
  log_info "설치 단계 건너뜀 (기존 드라이버 존중)"
  # 모듈이 미로드 상태면 로드만 시도(설치 없이).
  tt_module_loaded || ns "modprobe tenstorrent 2>/dev/null || true"
else
  # 버전 변경(업그레이드/다운그레이드)이면 기존 모듈 먼저 언로드.
  if [[ $LOADED -eq 0 && -n "${CURRENT_VERSION}" && "${CURRENT_VERSION}" != "${TARGET_VERSION}" ]]; then
    unload_old "${CURRENT_VERSION}" || { log_error "기존 모듈 언로드 실패 — 설치 중단"; exit 1; }
  fi
  install_tt_dkms "${TARGET_VERSION}" || { log_error "tt-kmd ${TARGET_VERSION} 설치 실패 — 종료"; exit 1; }
fi

# --- 디바이스/진단 ---
if tt_device_present; then
  log_info "/dev/tenstorrent/ 디바이스 확인 완료"
else
  log_warn "/dev/tenstorrent/ 디바이스 없음 — 모듈 로드됐으나 HW 부재 가능"
fi

ns "lsmod 2>/dev/null | grep tenstorrent > ${MARKER_DIR}/tt-kmd.lsmod 2>/dev/null || true"
ns "dkms status tenstorrent > ${MARKER_DIR}/tt-kmd.dkms 2>/dev/null || true"
ns "ls -la /dev/tenstorrent/ > ${MARKER_DIR}/tt-kmd.devices 2>/dev/null || true"
ns "dmesg 2>/dev/null | grep -i tenstorrent | tail -20 > ${MARKER_DIR}/tt-kmd.dmesg 2>/dev/null || true"
ns "echo ok > ${MARKER_DIR}/driver.ok"

log_info "tt-kmd driver 처리 완료 (target=${TARGET_VERSION})"

# --- ready 마커 ---
touch /tmp/driver-ready
ns "touch ${MARKER_DIR}/driver.ready" || true

# RUN_MODE=job: self-check 1회 후 exit 0 (상주 루프 없음).
if [[ "${RUN_MODE}" == "job" ]]; then
  log_info "RUN_MODE=job — 설치 완료, self-check 후 exit 0"
  if ! health_check; then
    log_error "RUN_MODE=job self-check 실패 — Job 실패(exit 1)"
    exit 1
  fi
  log_info "RUN_MODE=job self-check 통과 — install Job 정상 종료(exit 0)"
  exit 0
fi

# DaemonSet 모드: 상시 헬스 모니터링 루프.
log_info "Ready 마커 생성 — 상시 모니터링 루프 시작 (interval=${HEALTH_CHECK_INTERVAL:-30}s)"
while true; do
  sleep "${HEALTH_CHECK_INTERVAL:-30}"
  if ! health_check; then
    log_error "tt-kmd 드라이버 이상 감지 — livenessProbe 트리거를 위해 종료"
    exit 1
  fi
done
