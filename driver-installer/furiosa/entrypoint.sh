#!/usr/bin/env bash
# ============================================================
# entrypoint.sh: Furiosa NPU(Warboy·RNGD 공용) 드라이버 설치 및 상시 모니터링
# 상세: 모델 판별 → APT 소스 등록 → 드라이버 패키지 설치 → 모듈 로드 → 장치 검증 → 헬스
#       모니터링 루프. 사전 컴파일 모듈이 동봉돼 있으면 버전 결합을 fail-closed 로 확인한 뒤
#       그걸로 DKMS 빌드를 대체한다.
# 종료 상태(operator 가 install Job(RUN_MODE=job)의 종료 코드로 읽는다):
#       0  설치·검증 성공(passthrough 보류, 이미 설치돼 설치를 건너뛴 경우 포함)
#       1  그 밖의 실패(다시 시도하면 달라질 수 있다) — dpkg/apt 잠금 대기 초과, 서명 키 받기 실패, 인증 Secret 없음,
#          apt-get update·설치 실패, DKMS 빌드·모듈 로드·장치 검증 실패, 다운그레이드·버전 결합 거부
#       4  EXIT_VERSION_UNAVAILABLE — apt-get update 가 성공했는데 저장소에 요청한 드라이버 버전(DRIVER_VERSION)이 없다.
#          다시 시도해도 같아 operator 가 재시도하지 않는다. 4 는 check_driver_version_available 만 낸다 — 호스트 명령이 4 로
#          끝나도(wget 의 네트워크 실패 등) 호출부가 1 로 끝낸다.
# 생성일: 2026-09-09 | 수정일: 2026-11-29
# ============================================================
set -euo pipefail

# ----- 안전장치 env (기본값은 기존 동작과 하위호환) -----
#   SKIP_ON_PASSTHROUGH (기본 true) : (a) NPU 전량 vfio-pci 바인딩 시 설치 보류
#   ALLOW_DOWNGRADE     (기본 false): (b) 하위 버전 다운그레이드 허용 여부
#   VERSION_SOURCE      (기본 Policy): (c) Host=호스트 설치 버전을 desired 로 채택
SKIP_ON_PASSTHROUGH="${SKIP_ON_PASSTHROUGH:-true}"
ALLOW_DOWNGRADE="${ALLOW_DOWNGRADE:-false}"
VERSION_SOURCE="${VERSION_SOURCE:-Policy}"
MARKER_DIR="${MARKER_DIR:-/var/lib/kcloud-operator}"

# RUN_MODE: daemonset(기본)=상주 healthcheck 루프, job=설치 후 exit 0.
RUN_MODE="${RUN_MODE:-daemonset}"

# 저장소에 요청한 드라이버 버전이 없을 때의 종료 코드. operator 의 driverjob.ExitCodeVersionUnavailable 과 같은 값이다
#   (kcloud-operator internal/driverjob/preflightjob.go). 값을 바꾸면 두 곳을 함께 바꾼다.
EXIT_VERSION_UNAVAILABLE=4

# ----- helpers -----
# 호스트에서 패키지를 설치·설정하는 apt-get·dpkg 명령은 환경에 NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l 를 둔다(DEBIAN_FRONTEND 옆).
#   Ubuntu 24.04 는 apt 설치가 끝난 뒤 needrestart 가 containerd·ssh·systemd-networkd 등 호스트 서비스를 재시작하고, 그동안 설치기의
#   다음 네트워크 호출이 실패할 수 있다. apt 의 DPkg::Post-Invoke 훅(apt-pinvoke)은 NEEDRESTART_SUSPEND 가 비어 있지 않으면 needrestart 를
#   실행하지 않고, 실행되더라도 NEEDRESTART_MODE=l 이면 재시작 대상을 나열만 한다. 억제는 재시작 판정을 미룰 뿐이다 — 억제된 실행은 훅이
#   /run/needrestart/unpacked 표식을 지우지 않으므로, 억제 없이 도는 다음 apt 실행(unattended-upgrades·관리자)이 재시작을 판정한다(재부팅하면 표식이 사라진다).
ns() { nsenter --target 1 --mount --uts --ipc --net --pid -- bash -lc "$*"; }

# ----- 사전 컴파일(prebuilt) 모듈 -----
# 이미지에 이 variant·커널용 .ko 가 함께 구워져 있으면 DKMS 빌드 없이 그 모듈을 설치한다.
# build-precompiled 로 구운 이미지만 ${PREBUILT_ROOT}/<variant>/<kernel>/ 아래에 .ko 와
# vermagic 파일을 담는다. 시험(prebuilt-ko_test.sh)이 select_prebuilt_dir 만 source 로 불러
# 검사할 수 있게 아래 ENTRYPOINT_LIB_ONLY 가드로 함수 정의까지만 로드한다.
PREBUILT_ROOT="${PREBUILT_ROOT:-/opt/furiosa-ko}"

# select_prebuilt_dir <variant> <kernel>: 동봉된 그 variant·커널용 디렉터리에 .ko 가 있으면
#   경로를 출력하고 0, 없으면 아무것도 출력하지 않고 비0 을 반환한다.
select_prebuilt_dir() {
  local d="${PREBUILT_ROOT}/$1/$2" f
  [ -d "$d" ] || return 1
  for f in "$d"/*.ko; do
    [ -e "$f" ] && { echo "$d"; return 0; }
  done
  return 1
}

# install_prebuilt_modules <variant> <kernel> <dir>: 동봉된 .ko 를 host module tree
#   (/lib/modules/<kernel>/updates/dkms)로 설치하고 depmod 후 MODULES 순서로 modprobe 한다.
#   저장된 vermagic 이 실행 커널로 시작하지 않으면(빌드 커널 불일치) 설치를 거부한다.
#   .ko 는 컨테이너 안 파일이므로 기존 apt 키 복사와 같은 방식(ns 'cat >host' < file)으로
#   호스트 네임스페이스에 쓴다. 각 단계 fail-closed. 성공 0, 실패 1.
install_prebuilt_modules() {
  local variant="$1" kver="$2" dir="$3" vermagic ko base mod
  vermagic="$(cat "${dir}/vermagic" 2>/dev/null || true)"
  case "${vermagic}" in
    "${kver} "*|"${kver}") ;;
    *)
      echo "[ERR] prebuilt vermagic '${vermagic}' 가 실행 커널 ${kver} 로 시작하지 않는다 — 설치 거부" >&2
      return 1
      ;;
  esac
  echo "[INFO] prebuilt module found for ${kver} (${variant}): ${vermagic}"
  for ko in "${dir}"/*.ko; do
    base="$(basename "${ko}")"
    ns "mkdir -p /lib/modules/${kver}/updates/dkms && cat >/lib/modules/${kver}/updates/dkms/${base} && chmod 0644 /lib/modules/${kver}/updates/dkms/${base}" < "${ko}" \
      || { echo "[ERR] prebuilt ${base} 설치 실패 → host /lib/modules/${kver}/updates/dkms" >&2; return 1; }
  done
  ns "depmod -a ${kver}" || { echo "[ERR] depmod 실패 (${kver})" >&2; return 1; }
  for mod in ${MODULES}; do
    ns "modprobe ${mod}" \
      || { echo "[ERR] prebuilt modprobe ${mod} 실패 (vermagic 불일치 또는 Secure Boot 서명 거부 가능)" >&2; return 1; }
  done
  ns "lsmod | grep -q ${HEALTH_MODULE}" \
    || { echo "[ERR] ${HEALTH_MODULE} 모듈이 로드되지 않음" >&2; return 1; }
  echo "[INFO] prebuilt module for ${kver} installed (동봉 .ko 로 덮어씀)"
  return 0
}

# furiosa_pkg_version_from_tag <version.txt 태그> <variant>: 이미지 태그에서 패키지 버전 접두를
#   출력한다. 태그 규약은 "<pkgVersion>-<variant>-k<kernel>-vN" 이라 "-<variant>-k" 앞부분만 남긴다.
#   "2026.3.1-rngd-k6.8.0-138-generic-v1" + variant "rngd" → "2026.3.1". 규약과 안 맞으면 원본 그대로.
furiosa_pkg_version_from_tag() {
  local tag="$1" variant="$2"
  printf '%s\n' "${tag%%-"${variant}"-k*}"
}

# furiosa_prebuilt_version_ok <version.txt 태그> <variant> <정책DRIVER_VERSION>: 버전 결합 판정.
#   태그의 패키지 버전 접두가 정책 DRIVER_VERSION 과 같으면 0. 다르면 두 값을 찍고 1(fail-closed).
#   .ko 에 MODULE_VERSION 이 없어 런타임 탐지가 불가하므로, 정책이 2026.3.0 인데 이미지가 2026.3.1
#   .ko 를 조용히 덮어쓰는 것을 여기서 막는다. 정책 버전이 비면 결합 대상이 아니므로 통과한다.
furiosa_prebuilt_version_ok() {
  local tag="$1" variant="$2" want="$3" pfx
  pfx="$(furiosa_pkg_version_from_tag "${tag}" "${variant}")"
  [ -n "${want}" ] || return 0
  if [ "${pfx}" != "${want}" ]; then
    echo "[ERR] prebuilt 버전 결합 실패: 이미지 태그 버전='${pfx}', 정책 DRIVER_VERSION='${want}' — 불일치, 설치 거부" >&2
    return 1
  fi
  return 0
}

require_host_ns() {
  if ! [ -e /proc/1/ns/mnt ]; then
    echo "[ERR] Need --pid=host & privileged to nsenter host" >&2
    exit 1
  fi
}

# ============================================================
# 모델 표. 두 모델의 차이는 전부 여기에 있다 — 새 모델은 case 분기 하나로 추가한다.
#   PCI_DEVICE_ID/PKG: Furiosa(0x1ed2) 장치 id·드라이버 패키지명(dpkg/apt/dkms 공통).
#   EXTRA_PKGS/OPTIONAL_PKGS: 필수/실패해도 계속 가는 선택 패키지. HOLD_PKGS: 자동
#   업그레이드 방지용 apt-mark hold 집합. MODULES: modprobe 순서(마지막이 헬스 판정 모듈).
#   HEALTH_DEV(ns 안 장치 검사)·APT_LIST_NAME/APT_AUTH(sources.list.d 파일명과 저장소·인증: secret/gar/anon).
#   FURIOSA_APT_REPO(기본 archive)는 Warboy 저장소를 고른다 — archive 는 archive.furiosa.ai(/secrets 인증 필수), gar 는 Google
#   Artifact Registry 의 warboy-<codename>(익명). RNGD 는 값과 무관하게 GAR 다. 받지 않는 값은 호스트 작업 전에 끝낸다.
select_model() {
  case "${FURIOSA_APT_REPO:-archive}" in
    archive|gar) ;;
    *) echo "[ERR] FURIOSA_APT_REPO=${FURIOSA_APT_REPO} 은 받지 않는다(archive|gar)" >&2; exit 1 ;;
  esac
  case "$1" in
    warboy)
      PCI_DEVICE_ID="0x0000"
      PKG="furiosa-driver-warboy"
      EXTRA_PKGS="furiosa-libnux furiosa-libhal-warboy"
      OPTIONAL_PKGS="furiosa-compiler furiosa-toolkit"
      HOLD_PKGS="furiosa-driver-warboy furiosa-libhal-warboy furiosa-libnux"
      MODULES="npu_mgmt npu_pdma"
      HEALTH_DEV='ls /dev/npu* >/dev/null 2>&1'
      APT_LIST_NAME="furiosa.list"
      APT_AUTH="secret"
      [[ "${FURIOSA_APT_REPO:-archive}" != "gar" ]] || APT_AUTH="gar"
      ;;
    rngd)
      PCI_DEVICE_ID="0x0001"
      PKG="furiosa-driver-rngd"
      # furiosa-libsmi 를 함께 설치한다. furiosa-smi 2026.4.0 부터 libsmi 의존이 빠져
      # smi 만 설치한 노드에는 libfuriosa_smi.so 가 없고, exporter 의 hostPath 마운트가 실패한다.
      EXTRA_PKGS="furiosa-smi furiosa-libsmi"
      OPTIONAL_PKGS=""
      HOLD_PKGS="furiosa-driver-rngd furiosa-smi furiosa-libsmi"
      MODULES="furiosa_rngd"
      HEALTH_DEV='test -c /dev/rngd/npu0mgmt'
      APT_LIST_NAME="furiosa-rngd.list"
      APT_AUTH="anon"
      ;;
    *)
      echo "[ERR] unknown FURIOSA_MODEL '$1' (warboy|rngd)" >&2
      exit 1
      ;;
  esac
  HEALTH_MODULE="${MODULES##* }"
}

# 호스트 PCI 에서 Furiosa(0x1ed2) 장치의 device id 를 한 줄에 하나씩 출력한다.
host_furiosa_device_ids() {
  ns 'for d in /sys/bus/pci/devices/*/; do
      [ -r "${d}vendor" ] || continue
      [ "$(cat "${d}vendor" 2>/dev/null)" = "0x1ed2" ] || continue
      cat "${d}device" 2>/dev/null
    done' | sort -u
}

# FURIOSA_MODEL 이 비어 있으면 PCI 로 판별한다. 두 모델이 한 노드에 섞여 있으면 실패한다 —
# 어느 드라이버를 깔지 정할 수 없고, 잘못 고르면 다른 모델의 장치가 조용히 빠진다.
detect_model() {
  local ids
  ids="$(host_furiosa_device_ids | tr -d '\r')"
  local warboy=0 rngd=0
  while IFS= read -r id; do
    case "$id" in
      0x0000) warboy=1 ;;
      0x0001) rngd=1 ;;
    esac
  done <<<"$ids"
  if [[ "$warboy" -eq 1 && "$rngd" -eq 1 ]]; then
    echo "[ERR] Warboy 와 RNGD 가 한 노드에 함께 있다 — FURIOSA_MODEL 을 명시하라" >&2
    exit 1
  fi
  if [[ "$warboy" -eq 1 ]]; then echo warboy; return; fi
  if [[ "$rngd" -eq 1 ]]; then echo rngd; return; fi
  echo "[ERR] Furiosa 장치가 없어 모델을 정할 수 없다 — FURIOSA_MODEL 을 명시하라" >&2
  exit 1
}

# 호스트 PCI 를 순회하며 이 모델 NPU 의 "<total> <installable>" 개수를 출력한다.
#   total       : Furiosa(0x1ed2) & 이 모델 device id 장치 총 개수
#   installable : 그 중 driver 바인딩이 vfio-pci 가 아닌(=furiosa/미바인딩) 장치 개수
# 집계는 단일 ns 호출(호스트 mount namespace)에서 수행하여 왕복/쿼팅을 최소화한다.
npu_bindings() {
  ns "total=0; installable=0
    for d in /sys/bus/pci/devices/*/; do
      [ -r \"\${d}vendor\" ] || continue
      vendor=\$(cat \"\${d}vendor\" 2>/dev/null || echo \"\")
      device=\$(cat \"\${d}device\" 2>/dev/null || echo \"\")
      [ \"\$vendor\" = \"0x1ed2\" ] || continue
      [ \"\$device\" = \"${PCI_DEVICE_ID}\" ] || continue
      total=\$((total+1))
      bound=\"\"
      if [ -L \"\${d}driver\" ]; then
        bound=\$(basename \"\$(readlink \"\${d}driver\")\" 2>/dev/null || echo \"\")
      fi
      [ \"\$bound\" != \"vfio-pci\" ] && installable=\$((installable+1))
    done
    echo \"\$total \$installable\""
}

# 설치 대상 NPU 존재 여부.
#   반환 0(true)  : installable NPU 가 1개 이상 있거나, NPU 가 아예 없는 비-NPU 노드(가드 미적용)
#   반환 1(false) : NPU 는 있으나 전량 vfio-pci 바인딩(passthrough)
has_installable_npu() {
  local out total installable
  out=$(npu_bindings 2>/dev/null | tail -n1 || echo "0 0")
  # POSIX 파라미터 확장으로 파싱(awk 의존 제거 — nsenter 컨텍스트 PATH 문제 회피)
  total=${out%% *}; installable=${out##* }
  case "$total" in ''|*[!0-9]*) total=0 ;; esac
  case "$installable" in ''|*[!0-9]*) installable=0 ;; esac
  [ "${total:-0}" -eq 0 ] && return 0
  [ "${installable:-0}" -gt 0 ] && return 0
  return 1
}

health_check() {
  ns "${HEALTH_DEV} || exit 1"
  ns "lsmod | grep -q ${HEALTH_MODULE} || exit 1"
}

pkg_version() { ns "dpkg-query -W -f='\${Version}' ${PKG} 2>/dev/null" || echo ""; }
pkg_state()   { ns "dpkg-query -W -f='\${db:Status-Status}' ${PKG} 2>/dev/null" || echo ""; }

# DKMS 빌드 실패 시 make.log tail 출력.
print_dkms_logs_if_any() {
  local kver="$1" pkg_ver
  pkg_ver=$(pkg_version)
  if [ -z "${pkg_ver}" ]; then
    echo "[DEBUG] ${PKG} 미설치 상태 — DKMS 로그 없음"
    return 0
  fi
  local build_dir="/var/lib/dkms/${PKG}/${pkg_ver}/build"
  local kver_log_dir="/var/lib/dkms/${PKG}/${pkg_ver}/${kver}/x86_64/log"
  echo "[DEBUG] DKMS build log dump (pkg=${pkg_ver}, kernel=${kver}):"
  ns "ls -la ${build_dir} 2>/dev/null" || true
  echo "[DEBUG] --- tail -n 80 ${build_dir}/make.log ---"
  ns "tail -n 80 ${build_dir}/make.log 2>/dev/null" || echo "[DEBUG] ${build_dir}/make.log not readable"
  if ns "[ -d ${kver_log_dir} ]"; then
    echo "[DEBUG] --- tail -n 40 ${kver_log_dir}/make.log ---"
    ns "tail -n 40 ${kver_log_dir}/make.log 2>/dev/null" || true
  fi
}

# apt_lock_wait_and_fix: 호스트 dpkg/apt 잠금이 풀릴 때까지 10초 간격으로 최대 30회(300초) 기다린 뒤 끝나지 않은 패키지 설정을
#   마무리한다(dpkg --configure -a). 잠금 파일은 지우지 않고 apt 작업(apt-daily 등)을 멈추거나 죽이지 않는다 — 도는 apt 와
#   dpkg 상태를 함께 쓰면 깨진다. 시간이 넘으면 잠금을 잡은 프로세스를 사유로 stderr 에 남기고 1.
apt_lock_wait_and_fix() {
  ns '
    locks="/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock"
    for i in $(seq 1 30); do
      if ! fuser $locks >/dev/null 2>&1; then
        NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l dpkg --configure -a || true
        exit 0
      fi
      echo "[INFO] apt busy, wait 10s ($i/30)"
      sleep 10
    done
    held=""
    for l in $locks; do
      p="$(fuser "$l" 2>/dev/null | xargs)"
      [ -z "$p" ] || held="${held}${held:+; }$l: $(ps -o pid=,comm= -p "${p// /,}" 2>/dev/null | xargs)"
    done
    echo "[ERR] dpkg/apt 잠금이 300초 넘게 풀리지 않았다(잡은 프로세스: ${held:-확인 불가}) — 잠금 파일은 지우지 않는다, 그 작업이 끝난 뒤 다시 시도한다" >&2
    exit 1
  '
}

# 호스트 codename 감지 (ubuntu 가정)
detect_codename() {
  local codename
  codename=$(ns 'source /etc/os-release 2>/dev/null || true; echo ${VERSION_CODENAME:-}' | tr -d '\r')
  [[ -z "${codename}" ]] && codename="jammy"
  echo "${codename}"
}

# fetch_gar_key <tmpdir>: Google Artifact Registry apt 서명 키를 컨테이너에서 받아 <tmpdir>/furiosa-cloud.google.gpg 로 만든다.
#   실패하면 종료한다. RNGD 와 Warboy(gar) 저장소가 같은 키를 쓴다.
fetch_gar_key() {
  echo "[INFO] Fetching APT key (container side)..."
  if ! curl -fsSL "https://packages.cloud.google.com/apt/doc/apt-key.gpg" \
       | gpg --dearmor > "$1/furiosa-cloud.google.gpg" 2>/dev/null; then
    echo "[ERR] APT GPG 키 fetch 실패"; exit 1
  fi
}

# fetch_archive_key <tmpdir>: archive.furiosa.ai 서명 키를 컨테이너에서 받아 <tmpdir>/furiosa-apt-key.gpg 로 만든다. 실패하면 1 로
#   종료한다 — 파이프라인 상태를 그대로 두면 wget 의 네트워크 실패(종료 4)가 종료 코드가 돼 EXIT_VERSION_UNAVAILABLE 로 오인된다.
fetch_archive_key() {
  echo "[INFO] Fetching Furiosa public key (container side)..."
  if ! wget -qO- https://archive.furiosa.ai/furiosa-apt-key.gpg | gpg --dearmor > "$1/furiosa-apt-key.gpg"; then
    echo "[ERR] Furiosa 공개 키 fetch 실패"; exit 1
  fi
}

# APT 저장소 등록. 모델(과 Warboy 는 FURIOSA_APT_REPO)마다 저장소와 인증 방식이 다르다.
#   secret: Warboy archive.furiosa.ai (restricted, /secrets 의 auth.conf 필수)
#   gar   : Warboy Google Artifact Registry warboy-<codename> (anonymous, signed-by 키링 — Secret 불필요)
#   anon  : RNGD Google Artifact Registry <codename> (anonymous)
setup_apt_source() {
  local tmpdir="$1" codename
  codename="$(detect_codename)"
  case "${APT_AUTH}" in
    secret)
      ns 'mkdir -p /etc/apt/keyrings /etc/apt/auth.conf.d /etc/apt/sources.list.d'
      if [[ ! -f /secrets/furiosa.conf ]]; then
        echo "[ERR] /secrets/furiosa.conf not found (mount Secret) — ${MODEL} 저장소는 인증이 필요하다"; exit 1
      fi
      if [[ -f /secrets/furiosa-apt-key.gpg ]]; then
        cp /secrets/furiosa-apt-key.gpg "${tmpdir}/furiosa-apt-key.gpg"
      else
        fetch_archive_key "${tmpdir}"
      fi
      ns 'cat >/etc/apt/keyrings/furiosa-apt-key.gpg' < "${tmpdir}/furiosa-apt-key.gpg"
      ns 'cat >/etc/apt/auth.conf.d/furiosa.conf' < /secrets/furiosa.conf
      ns 'chmod 400 /etc/apt/auth.conf.d/furiosa.conf'
      if [[ -f /secrets/furiosa.list ]]; then
        ns "cat >/etc/apt/sources.list.d/${APT_LIST_NAME}" < /secrets/furiosa.list
      else
        printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/furiosa-apt-key.gpg] https://archive.furiosa.ai/ubuntu %s restricted\n' "${codename}" > "${tmpdir}/${APT_LIST_NAME}"
        ns "cat >/etc/apt/sources.list.d/${APT_LIST_NAME}" < "${tmpdir}/${APT_LIST_NAME}"
      fi
      ;;
    gar)
      ns 'mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d'
      fetch_gar_key "${tmpdir}"
      ns 'cat >/etc/apt/keyrings/furiosa-cloud.google.gpg' < "${tmpdir}/furiosa-cloud.google.gpg"
      printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/furiosa-cloud.google.gpg] http://asia-northeast3-apt.pkg.dev/projects/furiosa-ai warboy-%s main\n' "${codename}" > "${tmpdir}/${APT_LIST_NAME}"
      ns "cat >/etc/apt/sources.list.d/${APT_LIST_NAME}" < "${tmpdir}/${APT_LIST_NAME}"
      ;;
    anon)
      ns 'mkdir -p /etc/apt/trusted.gpg.d /etc/apt/sources.list.d'
      fetch_gar_key "${tmpdir}"
      ns 'cat >/etc/apt/trusted.gpg.d/furiosa-cloud.google.gpg' < "${tmpdir}/furiosa-cloud.google.gpg"
      printf 'deb [arch=amd64] http://asia-northeast3-apt.pkg.dev/projects/furiosa-ai %s main\n' "${codename}" > "${tmpdir}/${APT_LIST_NAME}"
      ns "cat >/etc/apt/sources.list.d/${APT_LIST_NAME}" < "${tmpdir}/${APT_LIST_NAME}"
      ;;
  esac
}

# check_driver_version_available: apt-get update 가 성공한 뒤 부른다. 정책 버전(DRIVER_VERSION)이 apt 의 이 패키지 버전 목록
#   (apt-cache madison — 설정된 저장소가 내는 버전만 나온다)에 있는지 보고, 다른 버전은 있는데 그 버전만 없으면 다시 시도해도 같으므로
#   사유를 종료 메시지(TERMINATION_LOG)와 stderr 에 남기고 EXIT_VERSION_UNAVAILABLE 로 끝낸다. 버전 지정이 없거나 목록에 이 패키지가
#   전혀 없으면(색인을 못 읽은 경우와 구분되지 않는다) 판정하지 않고 돌아간다 — 설치 단계의 apt 가 실패(1)로 처리한다.
#   apt-get update 는 저장소 하나가 일시적으로 안 받아져도 0 으로 끝나고 옛 목록을 남기므로, 없다고 판정하기 전에 오류 모드를 엄격히
#   한 update 를 한 번 더 해 모든 목록이 갱신됐는지 확인하고 목록을 다시 본다. 그 update 가 실패하거나 출력에 받기 실패가 있으면 판정하지 않고 사유를
#   종료 메시지와 stderr 에 남긴 뒤 1 로 끝낸다(operator 는 install Job 의 사유를 로그가 아니라 종료 메시지에서 읽는다) — 오류 모드 옵션
#   (APT::Update::Error-Mode, apt 2.1.16 부터)을 모르는 apt(Ubuntu 20.04 의 2.0.x)는 옵션을 무시하고 받기 실패에도 0 으로 끝나므로, LC_ALL=C 출력의
#   받기 실패 문구(NVIDIA 설치기 apt_update 와 같은 식)도 실패로 본다.
check_driver_version_available() {
  [[ -n "${DRIVER_VERSION:-}" ]] || return 0
  local pass out ver avail n msg repo fix upd
  for pass in 1 2; do
    avail=""; n=0
    out="$(ns "apt-cache madison ${PKG}" 2>/dev/null || true)"
    while IFS='|' read -r _ ver _; do
      ver="${ver//[[:space:]]/}"
      [[ -n "${ver}" ]] || continue
      if [[ "${ver}" == "${DRIVER_VERSION}" ]]; then return 0; fi
      n=$((n + 1))
      if [[ "${n}" -le 10 ]]; then avail="${avail:+${avail}, }${ver}"; fi
    done <<<"${out}"
    if [[ "${n}" -eq 0 ]]; then return 0; fi
    if [[ "${pass}" -eq 1 ]]; then
      if ! upd="$(ns 'LC_ALL=C apt-get -o APT::Update::Error-Mode=any update' 2>&1)" \
         || grep -qE '^(Err:|[WE]: Failed to fetch|[WE]: Some index files failed to download)' <<<"${upd}"; then
        msg="저장소 목록을 모두 갱신하지 못해(일시적 네트워크 실패 등) ${PKG} ${DRIVER_VERSION} 버전의 유무를 판정하지 못한다"
        echo "[ERR] ${msg}" >&2
        printf '%s' "${msg}" 2>/dev/null > "${TERMINATION_LOG:-/dev/termination-log}" || true
        exit 1
      fi
    fi
  done
  if [[ "${n}" -gt 10 ]]; then avail="${avail}, ..."; fi
  # 저장소 설정을 버전 목록 옆에 적는다 — Warboy 는 FURIOSA_APT_REPO(archive|gar)마다 버전이 다르고, RNGD(APT_AUTH=anon)는 그 값과 무관하게 GAR 다.
  repo="FURIOSA_APT_REPO=${FURIOSA_APT_REPO:-archive}"; fix="정책의 드라이버 버전을 저장소에 있는 버전으로 바꾸거나 FURIOSA_APT_REPO(archive|gar)를 바꾼다"
  if [[ "${APT_AUTH:-}" == anon ]]; then repo="RNGD 는 GAR"; fix="정책의 드라이버 버전을 저장소에 있는 버전으로 바꾼다"; fi
  msg="저장소(${repo})에 ${PKG} ${DRIVER_VERSION} 버전이 없다(저장소의 버전: ${avail}) — ${fix}"
  echo "[ERR] apt-get update 는 성공했지만 ${msg}" >&2
  printf '%s' "${msg}" 2>/dev/null > "${TERMINATION_LOG:-/dev/termination-log}" || true
  exit "${EXIT_VERSION_UNAVAILABLE}"
}

# 시험 전용 진입점: 함수 정의만 필요할 때 여기서 멈춘다(아래 marker-migrate source·main 미실행). 함수는 모두 이 위에 둔다.
if [ "${ENTRYPOINT_LIB_ONLY:-0}" = "1" ]; then
  return 0 2>/dev/null || exit 0
fi

# 마커 디렉터리 개명 이관(npu-operator → kcloud-operator). 1회 수행되고 멱등이다.
# 아래 어떤 MARKER_DIR 사용보다 먼저 와야 한다.
# shellcheck source=/dev/null
. /usr/local/bin/marker-migrate.sh
migrate_marker_dir "${MARKER_DIR}"

# ----- main -----
require_host_ns

MODEL="${FURIOSA_MODEL:-}"
if [[ -z "${MODEL}" ]]; then
  MODEL="$(detect_model)"
  echo "[INFO] FURIOSA_MODEL 미지정 — PCI 로 판별: ${MODEL}"
fi
select_model "${MODEL}"
echo "[INFO] model=${MODEL} pkg=${PKG} modules=(${MODULES})"

ns "mkdir -p ${MARKER_DIR}"

KVER=$(ns 'uname -r')
echo "[INFO] Host kernel: ${KVER}"

# --- PASSTHROUGH GUARD (a) ---
if [[ "${SKIP_ON_PASSTHROUGH}" != "false" ]] && ! has_installable_npu; then
  echo "[INFO] 모든 ${MODEL} NPU 가 vfio-pci(passthrough) 바인딩 — 드라이버 설치 보류"
  ns "touch ${MARKER_DIR}/passthrough-skip" || true
  ns "touch ${MARKER_DIR}/driver.ready" || true
  touch /tmp/driver-ready
  if [[ "${RUN_MODE}" == "job" ]]; then
    echo "[INFO] RUN_MODE=job + passthrough skip — 설치 대상 없음, exit 0"
    exit 0
  fi
  echo "[INFO] passthrough 노드 — idle 루프 진입 (드라이버 설치/모듈 로드 미수행)"
  while true; do sleep "${HEALTH_CHECK_INTERVAL:-30}"; done
fi

# 기존 설치 버전·dpkg 상태 감지 (a/b/c 가드 및 idempotency 공용)
# 상태를 함께 읽는 이유: `dpkg -s` 는 설정이 끝나지 않은 패키지에도 성공하고 버전도 그대로
# 돌려준다. 버전만 보면 half-configured 를 "정상 설치" 로 오인해 손대지 않는다.
EXISTING_VER=""
EXISTING_STATE=""
if ns "dpkg -s ${PKG} >/dev/null 2>&1"; then
  EXISTING_VER=$(pkg_version)
  EXISTING_STATE=$(pkg_state)
  [ -n "${EXISTING_VER}" ] && echo "[INFO] 기존 ${PKG} 설치 감지: ${EXISTING_VER} (dpkg 상태=${EXISTING_STATE:-unknown})"
fi

# --- HOST VERSION RESPECT (c) ---
if [[ "${VERSION_SOURCE}" == "Host" ]]; then
  if [[ -n "${EXISTING_VER}" ]]; then
    echo "[INFO] VERSION_SOURCE=Host — 기존 호스트 드라이버 ${EXISTING_VER} 를 desired 로 채택 (설치 skip)"
    DRIVER_VERSION="${EXISTING_VER}"
  else
    echo "[INFO] VERSION_SOURCE=Host 지만 호스트 드라이버 없음 — policy DRIVER_VERSION=${DRIVER_VERSION:-<unset>} 로 fallback"
  fi
fi

# idempotency guard + 다운그레이드 가드 + 설정 미완 복구.
# 판단은 install-decision.sh 의 순수 함수 하나가 내린다(시험: install-decision_test.sh).
# shellcheck source=install-decision.sh
source /usr/local/bin/install-decision.sh

ACTION="$(decide_install_action "${EXISTING_VER}" "${EXISTING_STATE}" "${DRIVER_VERSION:-}" "${ALLOW_DOWNGRADE}")"

# 설정이 끝나지 않은 패키지는 먼저 마무리를 시도한다. 이 상태로 두면 dpkg 가 버전을 정상
# 보고하지 못해 operator 의 업그레이드 검증이 영원히 실패한다.
if [[ "${ACTION}" == "repair" ]]; then
  echo "[WARN] ${PKG} ${EXISTING_VER} 이 dpkg 상태 '${EXISTING_STATE}' 로 남아 있다 — 설정 마무리 시도"
  apt_lock_wait_and_fix || { echo "[ERR] apt/dpkg 잠금 대기 실패 — 설정 마무리를 하지 못했다" >&2; exit 1; }
  EXISTING_VER=$(pkg_version)
  EXISTING_STATE=$(pkg_state)
  if [[ "${EXISTING_STATE}" == "installed" ]]; then
    echo "[INFO] dpkg 설정 마무리 완료: ${EXISTING_VER}"
    ACTION="$(decide_install_action "${EXISTING_VER}" "${EXISTING_STATE}" "${DRIVER_VERSION:-}" "${ALLOW_DOWNGRADE}")"
  else
    echo "[WARN] 설정 마무리 실패 (dpkg 상태='${EXISTING_STATE:-unknown}') — 전량 재설치로 승격"
    EXISTING_VER=""
    ACTION="install"
  fi
fi

SKIP_INSTALL=0
case "${ACTION}" in
  skip)
    echo "[INFO] ${PKG} ${EXISTING_VER} 이미 설치됨 — APT 설치 skip"
    SKIP_INSTALL=1
    ;;
  skip-downgrade)
    echo "[WARN] 기존 드라이버 ${EXISTING_VER} > desired ${DRIVER_VERSION}; 다운그레이드 비활성(ALLOW_DOWNGRADE=false) → 기존 유지, 설치 skip"
    if refusal_is_fatal "${RUN_MODE}"; then
      echo "[ERR] job 모드에서 요청받은 버전을 설치하지 못했다 — 성공으로 보고하지 않는다"
      exit 1
    fi
    SKIP_INSTALL=1
    ;;
  *)
    [[ -n "${EXISTING_VER}" ]] && echo "[INFO] 버전 변경 감지: ${EXISTING_VER} → ${DRIVER_VERSION}"
    ;;
esac

# --- 버전 결합 가드 (fail-closed) ---
# 이 variant·커널용 prebuilt .ko 가 동봉돼 있으면, 이미지 태그의 패키지 버전과 정책 DRIVER_VERSION 이
# 같은지 apt 작업 전에 확인한다. 다르면 apt 는 정책 버전 userspace 를 깔고 prebuilt 가 다른 버전 .ko 로
# 조용히 덮어써 불일치가 된다(모듈에 MODULE_VERSION 이 없어 런타임 탐지 불가). 어긋나면 거부한다.
if select_prebuilt_dir "${MODEL}" "${KVER}" >/dev/null 2>&1; then
  PREBUILT_TAG="$(cat /opt/furiosa/version.txt 2>/dev/null || true)"
  furiosa_prebuilt_version_ok "${PREBUILT_TAG}" "${MODEL}" "${DRIVER_VERSION:-}" || {
    echo "[ERR] 사전 컴파일 버전 결합 실패 (${MODEL}/${KVER}, 태그='${PREBUILT_TAG}') — 설치 거부"
    exit 1
  }
fi

if [[ "${SKIP_INSTALL}" -eq 0 ]]; then
  TMPDIR="$(mktemp -d)"
  trap 'rm -rf "$TMPDIR"' EXIT

  setup_apt_source "${TMPDIR}"

  echo "[INFO] Waiting for APT locks & pre-fix..."
  apt_lock_wait_and_fix || { echo "[ERR] apt/dpkg 잠금 대기 실패 — 설치하지 않는다" >&2; exit 1; }

  echo "[INFO] Installing ${PKG} on host..."
  ns 'apt-get update' || { echo "[ERR] apt-get update 실패 — 저장소 접근·인증을 확인한다" >&2; exit 1; }
  check_driver_version_available

  # 커널 빌드 의존을 드라이버보다 먼저 깐다. 드라이버 postinst 의 DKMS 빌드가 헤더를 요구한다.
  # 단, 이 variant·커널용 prebuilt .ko 가 동봉돼 있으면 헤더를 깔지 않는다. 헤더가 없는 호스트는
  # 드라이버 postinst 의 DKMS AUTOINSTALL 이 빌드를 건너뛰므로, 없애려던 노드 빌드가 사라지고 동봉
  # .ko 만 남는다. 헤더가 이미 있는 호스트는 postinst 가 여전히 컴파일하며, 아래 정직 로그로 드러난다.
  if select_prebuilt_dir "${MODEL}" "${KVER}" >/dev/null 2>&1; then
    echo "[INFO] prebuilt .ko 동봉(${MODEL}/${KVER}) — 커널 빌드 의존(헤더) 설치 생략(DKMS 빌드 차단)"
  else
    echo "[INFO] 호스트 커널 빌드 의존 패키지 설치 (kernel=${KVER})..."
    # 컴파일러(build-essential)와 이 커널의 헤더는 필수, linux-modules-extra 는 선택이라 따로 설치한다. 한 번에 설치하면 modules-extra
    # 패키지가 없는 커널(noble 7.0)에서 apt 가 전체를 거부해 헤더도 깔리지 않고, 드라이버 postinst 의 DKMS 빌드가 건너뛰어진다.
    # 필수 설치가 실패해도 이 커널의 빌드 디렉터리가 이미 있으면 계속한다(gcc·make 가 없으면 DKMS 빌드가 그 사유로 실패한다).
    ns "DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y build-essential linux-headers-${KVER}" || {
      ns "[ -d /lib/modules/${KVER}/build ]" \
        || { echo "[ERR] linux-headers-${KVER} 설치에 실패했고 호스트에 /lib/modules/${KVER}/build 도 없다 — DKMS 로 빌드할 수 없다" >&2; exit 1; }
      echo "[WARN] build-essential·linux-headers-${KVER} 설치 실패 — 호스트에 이 커널의 빌드 디렉터리가 있어 계속한다"
    }
    ns "DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y linux-modules-extra-${KVER}" \
      || echo "[WARN] linux-modules-extra-${KVER} 설치 실패 — 이 커널용 패키지가 저장소에 없을 수 있다, 건너뛴다"
  fi

  # DKMS 빌드 전: 이전 실패한 빌드가 남긴 crash report 삭제.
  # 남아있으면 apport 가 동일 파일 재기록을 거부하여 "File exists" 에러가 로그를 덮는다.
  ns "rm -f /var/crash/${PKG}*.crash 2>/dev/null || true"

  if [ -n "${DRIVER_VERSION:-}" ]; then
    echo "[INFO] 지정 버전 설치: ${PKG}=${DRIVER_VERSION}"
    ns "apt-mark unhold ${HOLD_PKGS} 2>/dev/null || true"
    ns "DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y --allow-downgrades ${PKG}=${DRIVER_VERSION} ${EXTRA_PKGS}" \
      || { echo "[ERR] ${PKG}=${DRIVER_VERSION} 설치 실패" >&2; exit 1; }
  else
    ns "DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y ${PKG} ${EXTRA_PKGS}" \
      || { echo "[ERR] ${PKG} 설치 실패" >&2; exit 1; }
  fi

  if [ -n "${OPTIONAL_PKGS}" ]; then
    ns "DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y ${OPTIONAL_PKGS} || true"
  fi

  if ! ns "dpkg -s ${PKG} >/dev/null 2>&1"; then
    echo "[ERR] ${PKG} not installed"; exit 1
  fi

  # 정직한 로그: 드라이버 postinst 가 이 커널로 실제 DKMS 빌드를 했는지 dkms status 로 확인해 사실대로
  # 남긴다. 헤더 없는 호스트(위에서 빌드 의존 생략)는 빌드하지 않고, 헤더 있는 호스트는 prebuilt 동봉
  # 여부와 무관하게 postinst 가 컴파일한다(그 경우 뒤 prebuilt 분기가 그 .ko 를 동봉본으로 덮어쓴다).
  if ns "dkms status ${PKG} 2>/dev/null" | grep -q "${KVER}"; then
    echo "[INFO] DKMS 가 ${PKG} 를 커널 ${KVER} 로 빌드함(호스트에 헤더 존재)"
  else
    echo "[INFO] DKMS 빌드 없음(${PKG}, kernel=${KVER}) — 동봉 .ko 또는 apt 제공 in-tree 모듈 사용"
  fi

  WANT_VER="${DRIVER_VERSION:-}"
  HOST_VER=$(pkg_version)
  if [ -n "${WANT_VER}" ] && [ -n "${HOST_VER}" ] && [ "${WANT_VER}" != "${HOST_VER}" ]; then
    echo "[WARN] Driver version drift: chart declares '${WANT_VER}', host has '${HOST_VER}'"
  fi
fi

# hold 재적용은 설치 분기 **밖**이다. 설치를 건너뛴 회차나 도중에 죽어 복구된 회차에도
# hold 가 빠진 채로 남으면 노드의 apt 자동 업그레이드가 드라이버를 갈아 끼운다 —
# 실제로 이렇게 빠진 채 남은 적이 있다.
if ns "dpkg -s ${PKG} >/dev/null 2>&1"; then
  ns "apt-mark hold ${HOLD_PKGS} 2>/dev/null || true"
fi

# --- prebuilt 분기: 이미지에 이 variant·커널용 .ko 가 구워져 있으면 DKMS 빌드와
#     아래 modprobe 루프를 대신한다. 동봉본이 없으면 기존 DKMS 경로가 그대로 돈다. ---
PREBUILT_DONE=0
if PREBUILT_DIR="$(select_prebuilt_dir "${MODEL}" "${KVER}")"; then
  install_prebuilt_modules "${MODEL}" "${KVER}" "${PREBUILT_DIR}" || {
    echo "[ERR] prebuilt 모듈 설치 실패 (${MODEL}/${KVER}) — 종료"
    exit 1
  }
  PREBUILT_DONE=1
fi

if [[ "${PREBUILT_DONE}" -eq 0 ]]; then
  # --- DKMS 빌드 확인 ---
  echo "[INFO] DKMS 상태 확인 (${PKG}, kernel=${KVER})..."
  DKMS_STATUS=$(ns "dkms status ${PKG} 2>/dev/null" || true)
  if ! echo "${DKMS_STATUS}" | grep -q "${KVER}"; then
    if [ -z "${DKMS_STATUS}" ]; then
      echo "[INFO] DKMS 등록 없음 — pre-built .ko 가정, skip"
    else
      # 이 드라이버 모듈만 빌드한다 — dkms autoinstall 은 노드의 모든 DKMS 모듈(다른 벤더 포함)을 빌드한다. 벤더 패키지
      # postinst 가 dpkg 버전(예: 1.9.9-3)으로 DKMS 에 등록하므로 설치된 패키지 버전을 쓴다.
      DKMS_VER="$(pkg_version)"
      echo "[INFO] Running dkms install -m ${PKG} -v ${DKMS_VER} -k ${KVER}..."
      ns "dkms install -m ${PKG} -v ${DKMS_VER} -k ${KVER}" || {
        echo "[ERR] DKMS 빌드 실패"
        print_dkms_logs_if_any "${KVER}"
        exit 1
      }
    fi
  fi

  # 사전 의존 모듈 (videobuf2_common → frame_vector 심볼 제공). 실패는 무시.
  ns 'modprobe videobuf2_common 2>/dev/null || true'

  # --- 커널 모듈 로드 (모델 표의 순서대로) ---
  for mod in ${MODULES}; do
    echo "[INFO] Loading ${mod} kernel module..."
    if ! ns "modprobe ${mod} 2>/dev/null"; then
      echo "[ERR] Failed to load ${mod} module"
      ns "dmesg | grep -i ${mod%%_*} | tail -10" || true
      exit 1
    fi
  done
  if ! ns "lsmod | grep -q ${HEALTH_MODULE}"; then
    echo "[ERR] ${HEALTH_MODULE} module not loaded after modprobe"
    exit 1
  fi
  echo "[INFO] kernel modules loaded: ${MODULES}"
fi

# 장치 검증
if ! ns "${HEALTH_DEV}"; then
  echo "[ERR] ${MODEL} device not ready (${HEALTH_DEV})"
  ns 'ls /dev/npu* /dev/rngd/ 2>/dev/null' || true
  exit 1
fi
echo "[INFO] ${MODEL} device verified"

# 마커/로그
ns "dpkg -l | grep -i furiosa > ${MARKER_DIR}/furiosa-${MODEL}.dpkg 2>/dev/null || true"
ns "echo ok >${MARKER_DIR}/driver.ok"

echo "[INFO] Done. ${MODEL} driver installed and loaded."

# ----- DaemonSet 모드: Ready 마커 + 상시 모니터링 루프 -----
touch "${MARKER_DIR}/driver.ready"
touch /tmp/driver-ready

if [[ "${RUN_MODE}" == "job" ]]; then
  echo "[INFO] RUN_MODE=job — 설치 완료, health_check self-check 후 exit 0"
  if ! health_check; then
    echo "[ERR] RUN_MODE=job self-check 실패 — Job 실패(exit 1)" >&2
    exit 1
  fi
  echo "[INFO] RUN_MODE=job self-check 통과 — install Job 정상 종료(exit 0)"
  exit 0
fi

echo "[INFO] Ready marker created. Starting health monitoring loop..."
while true; do
  sleep "${HEALTH_CHECK_INTERVAL:-30}"
  if ! health_check; then
    echo "[ERR] ${MODEL} driver unhealthy (${HEALTH_MODULE} not loaded or device missing), exiting..." >&2
    exit 1
  fi
done
