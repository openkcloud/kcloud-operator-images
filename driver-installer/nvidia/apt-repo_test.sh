#!/usr/bin/env bash
# ============================================================
# apt-repo_test.sh: entrypoint.sh 의 드라이버 패키지 저장소 선택(NVIDIA_APT_REPO·NVIDIA_ADD_PPA)과 CUDA 저장소 설치 경로 시험
# 상세: ns·apt_wait 를 가짜로 두고 실제 함수를 source(ENTRYPOINT_LIB_ONLY=1)해 부른다. CUDA 저장소 키링·소스 준비,
#       고정 패키지(nvidia-driver-pinning-<버전>) 먼저 설치, 계열별 메타패키지 이름, 설치 버전 확인, 설치 전 점검의
#       판정 불가를 본다. docker·컨테이너·host 접촉 없이 도는 순수 bash 시험이다.
# 생성일: 2026-11-29 | 수정일: 2026-11-29
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 변수 대입은 source 한 entrypoint.sh 의 함수가 읽는다(이 파일에선 미참조로 보인다).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"; err="$tmp/err"; TERMINATION_LOG="$tmp/term"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$here/entrypoint.sh"
# source 가 entrypoint.sh 의 set -Eeuo 를 이 셸에 적용한다. errexit/ERR 트랩만 끈다(-u 는 유지).
set +eE

# apt-cache madison <pkg>: MADISON 이 있으면 실제 madison 처럼 그중 <pkg> 줄만 낸다. 비면 CUDA 저장소가 물은 패키지를 정책 버전의
#   CUDA 빌드(<DRIVER_VERSION>-1ubuntu1)로 가진 것으로 답한다.
madison_out() {
  if [[ -n "${MADISON}" ]]; then printf '%s\n' "${MADISON}" | awk -v p="$1" '$1 == p'; return 0; fi
  echo " $1 | ${DRIVER_VERSION}-1ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages"
}

# host 명령은 전부 ns 를 지나므로 ns 하나만 가짜로 둔다. 호출은 모두 기록한다. kcloud 고정 파일 쓰기는 내용을 $tmp/pin 에 남긴다.
ns() {
  echo "$*" >> "$calls"
  case "$*" in
    "cat > '/etc/apt/preferences.d/kcloud-nvidia-driver-pin'") cat > "$tmp/pin" ;;
    *"/etc/os-release"*)                 echo "${OS_RELEASE}" ;;
    "grep -rqsE "*)                      [[ "${SRC_PRESENT}" == "1" ]] ;;
    *"'nvidia-driver-pinning*'"*)        printf '%b' "${PIN_PKGS}" ;;
    "test -f '"*"nvidia.cuda-keyring.added'") [[ "${KEYRING_MARK}" == "1" ]] ;;
    *"apt-get purge -y"*)                return "${PURGE_RC}" ;;
    *"apt-cache madison"*)               madison_out "${*##* }" ;;
    *"cuda-keyring_1.1-1_all.deb"*)      return "${KEYRING_RC}" ;;
    *"apt-get install -y --allow-downgrades nvidia-driver-pinning-"*) return "${PINPKG_RC}" ;;
    *"apt-get -s -y install"*)           printf '%s\n' "${SIM_OUT}"; return "${SIM_RC}" ;;
    *"apt-get install"*)                 return "${APT_RC}" ;;
    *"apt-mark showhold"*)               printf '%s\n' "${HOLDS}" ;;
    *"add-apt-repository"*)              return "${PPA_RC}" ;;
    *"dpkg-query -W -f='\${Version}'"*)  printf '%s' "${INSTALLED_VER}" ;;
    # 모듈 소스 패키지(nvidia-dkms…): 기본은 메타패키지와 같은 버전으로 설치(ii)돼 dkms.conf 를 담는다.
    *"dpkg-query -W -f='\${db:Status-Abbrev} \${Version}' "*) printf '%s' "${DKMS_STATUS-ii  ${INSTALLED_VER}}" ;;
    *"dpkg-query -L "*)                  return "${DKMS_CONF_RC}" ;;
    *)                                   return 0 ;;
  esac
}
apt_wait() { return 0; }

reset() {
  : > "$calls"; : > "$err"; : > "$TERMINATION_LOG"; rm -f "$tmp/pin"
  OS_RELEASE="ubuntu 22.04"; SRC_PRESENT=1; KEYRING_RC=0; PINPKG_RC=0; APT_RC=0
  SIM_OUT=""; SIM_RC=0; HOLDS=""; INSTALLED_VER=""; INSTALL_FAIL_MSG=""; PIN_PKGS=""; KEYRING_MARK=0; PURGE_RC=0; MADISON=""
  NVIDIA_APT_REPO=cuda; NVIDIA_MODULE_FLAVOR=auto; DRIVER_VERSION=580.178.04; unset DKMS_STATUS; DKMS_CONF_RC=0; PPA_RC=0; unset NVIDIA_PPA_ADD_FAILED
}
installs() { grep 'apt-get install' "$calls"; }

# (1) 이름 규칙: CUDA 저장소의 590 이상 계열은 계열 번호 없는 이름이다. 615 이상(auto)은 open 이름이다. ubuntu 는 종전 그대로.
reset
for c in "cuda auto nvidia-driver 580 nvidia-driver-580" "cuda open nvidia-driver 580 nvidia-driver-580-open" \
         "cuda auto nvidia-driver 595 nvidia-driver" "cuda open nvidia-dkms 595 nvidia-dkms-open" \
         "cuda auto nvidia-driver 615 nvidia-driver-open" "cuda auto nvidia-kernel-source 620 nvidia-kernel-source-open" \
         "ubuntu auto nvidia-driver 595 nvidia-driver-595"; do
  read -r repo fl base mj want <<< "$c"
  got="$(NVIDIA_APT_REPO="$repo" NVIDIA_MODULE_FLAVOR="$fl" nvidia_pkg_name "$base" "$mj")"
  [[ "$got" == "$want" ]] || { echo "FAIL case1: repo=$repo flavor=$fl $base $mj → $got ($want 기대)"; exit 1; }
done

# (2) env 확인: 받지 않는 저장소 값과 DRIVER_VERSION 없는 cuda 는 사유를 낸다. 계열 번호·전체 버전은 받는다.
reset
[[ "$(NVIDIA_APT_REPO=CUDA nvidia_env_error)" == *"NVIDIA_APT_REPO=CUDA"* ]] || { echo "FAIL case2a: 받지 않는 값을 통과시켰다"; exit 1; }
[[ "$(DRIVER_VERSION='' nvidia_env_error)" == *"DRIVER_VERSION"* ]] || { echo "FAIL case2b: 버전 없는 cuda 를 통과시켰다"; exit 1; }
[[ -z "$(DRIVER_VERSION=580 nvidia_env_error)" && -z "$(nvidia_env_error)" ]] || { echo "FAIL case2c: 정상 값에 사유: $(nvidia_env_error)"; exit 1; }
[[ -z "$(NVIDIA_APT_REPO=ubuntu DRIVER_VERSION='' nvidia_env_error)" ]] || { echo "FAIL case2d: ubuntu 는 버전 없이도 받는다"; exit 1; }

# (3) 노드 릴리스 → CUDA 저장소 디렉터리 이름. Ubuntu 가 아니거나 버전이 없으면 1.
reset
for c in "ubuntu 22.04=ubuntu2204" "ubuntu 24.04=ubuntu2404"; do
  OS_RELEASE="${c%%=*}"; got="$(nvidia_cuda_repo_release)"
  [[ "$got" == "${c#*=}" ]] || { echo "FAIL case3: [$OS_RELEASE] → [$got] (${c#*=} 기대)"; exit 1; }
done
for OS_RELEASE in "debian 12" "ubuntu" ""; do
  nvidia_cuda_repo_release >/dev/null && { echo "FAIL case3: [$OS_RELEASE] 를 받았다"; exit 1; }
done

# (4) CUDA 저장소 준비. (a) 소스가 이미 있으면 키링을 받지 않는다(같은 주소를 다른 키링으로 다시 적으면 apt update 가 실패).
reset; SRC_PRESENT=1
rc=0; setup_cuda_apt_source >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] && ! grep -q 'cuda-keyring' "$calls" || { echo "FAIL case4a: rc=$rc $(cat "$calls")"; exit 1; }
grep -q "grep -rqsE '^\[^#\]\*developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64' /etc/apt/sources.list /etc/apt/sources.list.d" "$calls" \
  || { echo "FAIL case4a: 소스 확인 명령이 다르다: $(cat "$calls")"; exit 1; }
# (b) 없으면 노드 릴리스의 키링 패키지를 받아 dpkg -i 한다(24.04 → ubuntu2404).
reset; SRC_PRESENT=0; OS_RELEASE="ubuntu 24.04"
rc=0; setup_cuda_apt_source >/dev/null 2>"$err" || rc=$?
kr="$(grep 'cuda-keyring' "$calls")"
[[ "$rc" -eq 0 && "$kr" == *"curl -fsSL -o \"\$f\" 'https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb'"* \
   && "$kr" == *'dpkg -i "$f"'* ]] || { echo "FAIL case4b: rc=$rc 키링 명령=[$kr]"; exit 1; }
# (c) 키링 설치 실패 → 1, 사유에 주소.
reset; SRC_PRESENT=0; KEYRING_RC=1
rc=0; setup_cuda_apt_source >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 1 && "$INSTALL_FAIL_MSG" == *"ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb"* ]] \
  || { echo "FAIL case4c: rc=$rc msg=[$INSTALL_FAIL_MSG]"; exit 1; }
# (d) Ubuntu 가 아니면 1 — 소스 확인·키링 설치 없이(호스트를 바꾸지 않고) 사유를 남긴다.
reset; OS_RELEASE="debian 12"
rc=0; setup_cuda_apt_source >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 1 && "$INSTALL_FAIL_MSG" == *"Ubuntu"* ]] && ! grep -qE 'grep -rqsE|cuda-keyring' "$calls" \
  || { echo "FAIL case4d: rc=$rc msg=[$INSTALL_FAIL_MSG] calls=$(cat "$calls")"; exit 1; }

# (5) 저장소 선택: cuda 는 NVIDIA_ADD_PPA 와 무관하게 PPA 를 더하지 않고 CUDA 저장소를 준비한다. ubuntu 는 NVIDIA_ADD_PPA=true(기본)
#     일 때만 PPA 를 더하고, false 면 호스트 명령 없이 0 이다.
reset; NVIDIA_ADD_PPA=true
setup_driver_apt_source >/dev/null 2>&1
! grep -q 'add-apt-repository' "$calls" && grep -q 'grep -rqsE' "$calls" || { echo "FAIL case5a: $(cat "$calls")"; exit 1; }
reset; NVIDIA_APT_REPO=ubuntu; unset NVIDIA_ADD_PPA
setup_driver_apt_source >/dev/null 2>&1
grep -q 'add-apt-repository -y ppa:graphics-drivers/ppa' "$calls" && ! grep -q 'cuda-keyring_1.1-1_all.deb' "$calls" || { echo "FAIL case5b: $(cat "$calls")"; exit 1; }
reset; NVIDIA_APT_REPO=ubuntu; NVIDIA_ADD_PPA=false; SRC_PRESENT=0
rc=0; setup_driver_apt_source >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 ]] && ! grep -qE 'add-apt-repository|apt-get' "$calls" || { echo "FAIL case5c: rc=$rc calls=$(cat "$calls")"; exit 1; }
[[ "$(NVIDIA_ADD_PPA=yes nvidia_env_error)" == *"NVIDIA_ADD_PPA=yes"* && -z "$(NVIDIA_ADD_PPA=false nvidia_env_error)" ]] \
  || { echo "FAIL case5d: NVIDIA_ADD_PPA 값 확인이 어긋났다"; exit 1; }
# (5e) PPA 추가가 실패해도 설치는 계속한다(0). 그 실행은 표식(NVIDIA_PPA_ADD_FAILED=1)을 남겨 PPA 에만 있는 정책 버전을 저장소 부재(종료 코드 4)로
#      끝내지 않게 한다. 성공하면 표식이 없다.
for c in "1 1" "0 "; do
  read -r prc want <<< "$c"
  reset; NVIDIA_APT_REPO=ubuntu; NVIDIA_ADD_PPA=true; SRC_PRESENT=0; PPA_RC="$prc"
  rc=0; setup_driver_apt_source >/dev/null 2>&1 || rc=$?
  [[ "$rc" -eq 0 && "${NVIDIA_PPA_ADD_FAILED:-}" == "$want" ]] || { echo "FAIL case5e: PPA rc=$prc → rc=$rc 표식=[${NVIDIA_PPA_ADD_FAILED:-}]"; exit 1; }
done
unset NVIDIA_ADD_PPA

# (6) 580 계열(cuda): 메타패키지의 CUDA 빌드 apt 버전으로 kcloud 고정 파일을 쓰고, 고정 패키지를 먼저 설치한 뒤 메타패키지를 이름만으로
#     설치한다. 설치 버전이 정책과 같으면 0.
reset; INSTALLED_VER=580.178.04-1ubuntu1
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] || { echo "FAIL case6: rc=$rc"; cat "$err"; exit 1; }
want6="${HOST_PKG_ENV} apt-get install -y --allow-downgrades nvidia-driver-pinning-580.178.04"$'\n'"${HOST_PKG_ENV} apt-get install -y --allow-downgrades nvidia-driver-580"
[[ "$(installs)" == "$want6" ]] || { echo "FAIL case6: 설치 순서·인자=[$(installs)]"; exit 1; }
pw_at="$(grep -n "^cat > '/etc/apt/preferences.d/kcloud-nvidia-driver-pin'$" "$calls" | cut -d: -f1)"
pin_at="$(grep -n 'apt-get install -y --allow-downgrades nvidia-driver-pinning-' "$calls" | cut -d: -f1)"
[[ -n "$pw_at" && "$pw_at" -lt "$pin_at" && "$(cat "$tmp/pin")" == "$(nvidia_pin_prefs 580.178.04-1ubuntu1)" ]] \
  || { echo "FAIL case6: 고정 파일(CUDA 빌드 버전)을 고정 패키지보다 먼저 쓰지 않았다: pin=[$(cat "$tmp/pin" 2>/dev/null)] calls=$(cat "$calls")"; exit 1; }

# (7)(8) 590 이상은 계열 번호 없는 메타패키지, 615 이상(auto)은 open 메타패키지. 고정 패키지는 정책 버전이다.
for c in "595.112.13 nvidia-driver" "615.71.10 nvidia-driver-open"; do
  read -r v meta <<< "$c"
  reset; DRIVER_VERSION="$v"; INSTALLED_VER="${v}-1ubuntu1"
  pkg="$(nvidia_pkg_name nvidia-driver "${v%%.*}")"
  [[ "$pkg" == "$meta" ]] || { echo "FAIL case7: $v 메타패키지 이름 $pkg ($meta 기대)"; exit 1; }
  rc=0; install_driver_pkg_on_host "$pkg" >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq 0 && "$(installs | head -1)" == *" nvidia-driver-pinning-${v}" && "$(installs | tail -1)" == *" --allow-downgrades ${meta}" ]] \
    || { echo "FAIL case7: $v rc=$rc 설치=[$(installs)]"; cat "$err"; exit 1; }
done

# (9) 계열 번호만 적은 정책(595)은 계열 고정 패키지(nvidia-driver-pinning-595)를 쓰고 계열을 비교한다.
M595=' nvidia-driver | 595.112.13-1ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages'
reset; DRIVER_VERSION=595; INSTALLED_VER=595.112.13-1ubuntu1; MADISON="$M595"
rc=0; install_driver_pkg_on_host nvidia-driver >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(installs | head -1)" == *" nvidia-driver-pinning-595" ]] || { echo "FAIL case9a: rc=$rc 설치=[$(installs)]"; exit 1; }
reset; DRIVER_VERSION=595; INSTALLED_VER=610.43.02-1ubuntu1; MADISON="$M595"
rc=0; install_driver_pkg_on_host nvidia-driver >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "FAIL case9b: 다른 계열이 깔렸는데 rc=$rc"; exit 1; }

# (10) 고정 패키지 설치 실패 → 메타패키지를 설치하지 않고 2(다른 후보로 대체하지 않음), 사유에 고정 패키지 이름.
reset; PINPKG_RC=100
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && "$(installs | wc -l)" -eq 1 && "$INSTALL_FAIL_MSG" == *"nvidia-driver-pinning-580.178.04"* ]] \
  || { echo "FAIL case10: rc=$rc 설치=[$(installs)] msg=[$INSTALL_FAIL_MSG]"; exit 1; }

# (11) 설치는 됐지만 버전이 정책과 다르면(노드의 다른 고정·hold) 성공으로 보고하지 않는다 — 2, 사유에 두 버전.
reset; INSTALLED_VER=580.196.11-1ubuntu1
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && "$INSTALL_FAIL_MSG" == *"580.196.11"* && "$INSTALL_FAIL_MSG" == *"580.178.04"* ]] \
  || { echo "FAIL case11: rc=$rc msg=[$INSTALL_FAIL_MSG]"; exit 1; }

# (12) 메타패키지 설치가 hold 에 막히면 같은 인자의 모의 설치로 진단해 3(EXIT_HOLD_CONFLICT).
reset; APT_RC=100; HOLDS=libnvidia-common-580; SIM_RC=100
SIM_OUT=$'The following packages have unmet dependencies:\n libnvidia-gl-580 : Depends: libnvidia-common-580 (= 580.178.04-1ubuntu1) but 580.159.03-1ubuntu1 is to be installed\nE: Unable to correct problems, you have held broken packages.'
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq "$EXIT_HOLD_CONFLICT" ]] && grep -q 'apt-get -s -y install --allow-downgrades nvidia-driver-580$' "$calls" \
  || { echo "FAIL case12: rc=$rc calls=$(cat "$calls")"; exit 1; }
# 대조: hold 가 아닌 설치 실패는 2(고정 상태 — 대체 없음).
reset; APT_RC=100; SIM_RC=100; SIM_OUT='E: Unable to locate package nvidia-driver-580'
rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 ]] || { echo "FAIL case12b: rc=$rc (2 기대)"; exit 1; }

# (13) 후보 선택(가드 뒤 정의)도 같은 이름 규칙이다 — 실제 본문을 뽑아 eval 한다.
body13="$(sed -n '/^choose_driver_candidates() {$/,/^}$/p' "$here/entrypoint.sh")"
[[ "$(head -n1 <<< "$body13")" == 'choose_driver_candidates() {' ]] || { echo "FAIL case13: 본문을 못 뽑았다"; exit 1; }
eval "$body13"
for c in "595.112.13 auto nvidia-driver" "580.178.04 open nvidia-driver-580-open"; do
  read -r v fl want <<< "$c"
  got="$(DRIVER_VERSION="$v"; NVIDIA_MODULE_FLAVOR="$fl"; NVIDIA_APT_REPO=cuda; LOCAL_DRIVER_CHOICE=; NVIDIA_DRIVER_CHOICE=
         choose_driver_candidates >/dev/null 2>&1; echo "${DRIVER_CANDIDATES[*]}")"
  [[ "$got" == "$want" ]] || { echo "FAIL case13: $v $fl 후보=[$got] ($want 기대)"; exit 1; }
done

# (14) 설치 전 점검: cuda 는 판정 불가(1)로 끝내고 사유를 종료 메시지에 남긴다. 목록 갱신·모의 설치를 부르지 않는다.
reset; PREBUILT_ROOT="$tmp/no-prebuilt"; SKIP_ON_PASSTHROUGH=true
nvidia_gpu_bindings() { echo "1 1"; }
rc=0; run_preflight >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 && "$(cat "$TERMINATION_LOG")" == *"NVIDIA_APT_REPO=cuda"* ]] && ! grep -q 'apt-get' "$calls" \
  || { echo "FAIL case14: rc=$rc term=$(cat "$TERMINATION_LOG") calls=$(cat "$calls")"; exit 1; }

# (15) 모든 후보 실패 종료는 설치 경로가 남긴 사유(INSTALL_FAIL_MSG)를 종료 메시지에 쓴다.
reset
rc=0; ( INSTALL_FAIL_MSG="CUDA 사유 X"; exit_install_failed ) >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 && "$(cat "$TERMINATION_LOG")" == "CUDA 사유 X" ]] || { echo "FAIL case15: rc=$rc term=$(cat "$TERMINATION_LOG")"; exit 1; }

# (16) 실행부는 저장소 준비를 setup_driver_apt_source 한 곳에서 하고, 실패하면 설치하지 않고 끝낸다(PPA 추가가 그 함수 밖에 없다).
ep="$here/entrypoint.sh"
[[ "$(grep -c 'add-apt-repository' "$ep")" == "1" ]] && grep -q '^if ! setup_driver_apt_source; then$' "$ep" \
  || { echo "FAIL case16: 실행부의 저장소 준비가 setup_driver_apt_source 한 곳이 아니다"; exit 1; }

# (17) cuda → ubuntu: ubuntu 모드는 PPA·설치보다 먼저 CUDA 저장소 고정 패키지를 purge 한다(remove 는 conffile 인 고정 파일을 남긴다).
#      설치(ii)와 제거 뒤 설정만 남은(rc) 고정 패키지가 대상이고, 설치된 적 없는(un) 이름은 빼낸다. CUDA 소스·키링 표식이 없으면 경고하지 않는다.
reset; NVIDIA_APT_REPO=ubuntu; SRC_PRESENT=0
PIN_PKGS='ii  nvidia-driver-pinning-580.126.09\nrc  nvidia-driver-pinning-580\nun  nvidia-driver-pinning-595\n'
rc=0; setup_driver_apt_source >/dev/null 2>"$err" || rc=$?
purge_at="$(grep -n 'apt-get purge -y' "$calls" | cut -d: -f1)"; ppa_at="$(grep -n 'add-apt-repository' "$calls" | cut -d: -f1)"
[[ "$rc" -eq 0 && "$(grep 'apt-get purge' "$calls")" == "${HOST_PKG_ENV} apt-get purge -y nvidia-driver-pinning-580.126.09 nvidia-driver-pinning-580" \
   && -n "$ppa_at" && "$purge_at" -lt "$ppa_at" && ! -s "$TERMINATION_LOG" ]] \
  || { echo "FAIL case17a: rc=$rc calls=$(cat "$calls") term=$(cat "$TERMINATION_LOG")"; exit 1; }
# (17b) purge 가 실패하면 PPA 를 더하지 않고 1, 사유에 고정 패키지 이름 — 고정이 남은 채 설치로 가지 않는다.
reset; NVIDIA_APT_REPO=ubuntu; SRC_PRESENT=0; PIN_PKGS='ii  nvidia-driver-pinning-580.126.09\n'; PURGE_RC=100
rc=0; setup_driver_apt_source >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 1 && "$INSTALL_FAIL_MSG" == *"nvidia-driver-pinning-580.126.09"* ]] && ! grep -q 'add-apt-repository' "$calls" \
  || { echo "FAIL case17b: rc=$rc msg=[$INSTALL_FAIL_MSG] calls=$(cat "$calls")"; exit 1; }

# (18) 키링 표식(이 설치기가 키링을 더한 노드)이 있으면 키링 패키지를 purge 하고 표식을 지운다. 표식이 없는데 CUDA 소스가 남아 있으면
#      지우지 않고 경고를 로그와 종료 메시지에 남긴다. cuda 모드는 키링을 설치했을 때만 표식을 쓴다(소스가 이미 있으면 쓰지 않는다).
reset; NVIDIA_APT_REPO=ubuntu; SRC_PRESENT=0; KEYRING_MARK=1
setup_driver_apt_source >/dev/null 2>"$err"
[[ "$(grep -c 'apt-get purge -y cuda-keyring$' "$calls")" == "1" && "$(grep -cxF "rm -f '${NVIDIA_CUDA_KEYRING_MARKER}'" "$calls")" == "1" && ! -s "$TERMINATION_LOG" ]] \
  || { echo "FAIL case18a: calls=$(cat "$calls") term=$(cat "$TERMINATION_LOG")"; exit 1; }
reset; NVIDIA_APT_REPO=ubuntu; SRC_PRESENT=1; KEYRING_MARK=0
rc=0; setup_driver_apt_source >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(cat "$TERMINATION_LOG")" == *"CUDA 저장소 소스가 남아 있다"* && "$(cat "$err")" == *"CUDA 저장소 소스가 남아 있다"* ]] && ! grep -q 'purge -y cuda-keyring' "$calls" \
  || { echo "FAIL case18b: rc=$rc term=$(cat "$TERMINATION_LOG") calls=$(cat "$calls")"; exit 1; }
reset; SRC_PRESENT=0
setup_cuda_apt_source >/dev/null 2>"$err"
kr_at="$(grep -n 'cuda-keyring_1.1-1_all.deb' "$calls" | cut -d: -f1)"; mk_at="$(grep -n "touch '${NVIDIA_CUDA_KEYRING_MARKER}'" "$calls" | cut -d: -f1)"
[[ -n "$kr_at" && -n "$mk_at" && "$kr_at" -lt "$mk_at" ]] || { echo "FAIL case18c: 키링 설치 뒤 표식이 없다: $(cat "$calls")"; exit 1; }
reset; SRC_PRESENT=1
setup_cuda_apt_source >/dev/null 2>"$err"
! grep -q 'nvidia.cuda-keyring.added' "$calls" || { echo "FAIL case18d: 있던 소스를 쓴 노드에 표식을 썼다: $(cat "$calls")"; exit 1; }

# (19) ubuntu 모드의 버전 고정은 CUDA 저장소 빌드를 고르지 않는다 — 같은 업스트림의 CUDA 빌드가 revision 이 높아 madison 첫 줄이어도
#      Ubuntu 빌드를 고르고, CUDA 저장소에만 있는 버전은 없다(1)고 본다.
reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.178.04
MADISON=$' nvidia-driver-580 | 580.196.11-1ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages\n nvidia-driver-580 | 580.178.04-1ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages\n nvidia-driver-580 | 580.178.04-0ubuntu0.22.04.1 | http://archive.ubuntu.com/ubuntu jammy-updates/restricted amd64 Packages'
got="$(resolve_pinned_pkg_version nvidia-driver-580 2>/dev/null)"
[[ "$got" == "580.178.04-0ubuntu0.22.04.1" ]] || { echo "FAIL case19a: [$got] (Ubuntu 빌드 기대)"; exit 1; }
DRIVER_VERSION=580.196.11; rc=0; resolve_pinned_pkg_version nvidia-driver-580 >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 ]] || { echo "FAIL case19b: CUDA 저장소에만 있는 버전을 rc=$rc 로 받았다"; exit 1; }

# (20) cuda 전체 버전: 같은 소스 이름의 Ubuntu 전환용 빌드(570.211.01-0ubuntu1.22.04.1, nvidia-driver-580 에 의존)가 revision 이 높아 madison
#      첫 줄이어도 kcloud 고정 파일은 CUDA 빌드(570.211.01-0ubuntu1)를 1001 로 고정한다 — 고정 패키지(1000)만으로는 apt 가 전환용 빌드를 골라
#      580 세트를 끌어온다. 메타패키지는 이름만으로 설치한다.
reset; DRIVER_VERSION=570.211.01; INSTALLED_VER=570.211.01-0ubuntu1
MADISON=$' nvidia-driver-570 | 570.211.01-0ubuntu1.22.04.1 | https://snapshot.ubuntu.com/ubuntu jammy-updates/restricted amd64 Packages
 nvidia-driver-570 | 570.211.01-0ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages
 nvidia-driver-570 | 570.195.03-0ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages
 nvidia-driver-pinning-570.211.01 | 570.211.01-0ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages'
rc=0; install_driver_pkg_on_host nvidia-driver-570 >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(cat "$tmp/pin" 2>/dev/null)" == "$(nvidia_pin_prefs 570.211.01-0ubuntu1)" \
   && "$(installs | head -1)" == *" nvidia-driver-pinning-570.211.01" && "$(installs | tail -1)" == *" --allow-downgrades nvidia-driver-570" ]] \
  || { echo "FAIL case20: rc=$rc pin=[$(cat "$tmp/pin" 2>/dev/null)] 설치=[$(installs)]"; cat "$err"; exit 1; }
# (20b) CUDA 저장소에 그 버전의 메타패키지가 없으면(Ubuntu 전환용 빌드만 있음 — CUDA 에는 nvidia-driver-535-open 이 없다) 고정 패키지도
#       설치하지 않고 2.
reset; DRIVER_VERSION=535.309.01; NVIDIA_MODULE_FLAVOR=open
MADISON=' nvidia-driver-535-open | 535.309.01-0ubuntu0.22.04.2 | https://snapshot.ubuntu.com/ubuntu jammy-updates/restricted amd64 Packages'
rc=0; install_driver_pkg_on_host nvidia-driver-535-open >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && -z "$(installs)" ]] || { echo "FAIL case20b: rc=$rc 설치=[$(installs)]"; exit 1; }

# (21) 고정 패키지가 없는 CUDA 버전(580.65.06 — 고정 패키지는 580.105.08 부터): 메타패키지가 CUDA 저장소에 있으면 고정 패키지 없이 kcloud
#      고정 파일(CUDA 빌드 apt 버전)로 묶어 메타패키지를 설치한다. 메타패키지 설치 버전 확인은 그대로 한다(다르면 2 — 모듈 소스 패키지는 정책
#      버전으로 두어 메타패키지 확인만 가른다).
for c in "580.65.06-0ubuntu1 0" "580.196.11-1ubuntu1 2"; do
  read -r iv want_rc <<< "$c"
  reset; DRIVER_VERSION=580.65.06; INSTALLED_VER="$iv"; DKMS_STATUS="ii  580.65.06-0ubuntu1"
  MADISON=' nvidia-driver-580 | 580.65.06-0ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages'
  rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq "$want_rc" && "$(cat "$tmp/pin" 2>/dev/null)" == "$(nvidia_pin_prefs 580.65.06-0ubuntu1)" \
     && "$(installs)" == "${HOST_PKG_ENV} apt-get install -y --allow-downgrades nvidia-driver-580" ]] \
    || { echo "FAIL case21: 설치 버전 $iv rc=$rc ($want_rc 기대) pin=[$(cat "$tmp/pin" 2>/dev/null)] 설치=[$(installs)]"; cat "$err"; exit 1; }
done

# (22) 설치 뒤 모듈 소스 확인: 정책 계열·모듈 계열의 DKMS 패키지(nvidia-dkms-580-open)가 정책 버전으로 설치돼 dkms.conf 를 담아야 0. 메타패키지
#      버전이 맞아도 그 패키지가 없거나(전환용 메타패키지가 다른 계열을 가져옴), 버전이 다르거나, dkms.conf 가 없으면(전환용 패키지) 2 — 사유에 이름.
#      설치 여부는 상태 글자(db:Status-Abbrev 둘째 글자)만 본다 — apt-mark hold 된 설치 패키지(hi)는 설치된 것이고, hold 만 걸린 미설치 이름(hn)과
#      설정이 끝나지 않은 패키지(iF — 첫 글자는 i)는 아니다.
for st in "" "hi  580.178.04-1ubuntu1"; do
  reset; NVIDIA_MODULE_FLAVOR=open; INSTALLED_VER=580.178.04-1ubuntu1; [[ -z "$st" ]] || DKMS_STATUS="$st"
  rc=0; install_driver_pkg_on_host nvidia-driver-580-open >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq 0 ]] && grep -qxF "dpkg-query -L nvidia-dkms-580-open 2>/dev/null | grep -qxF '/usr/src/nvidia-580.178.04/dkms.conf'" "$calls" \
    || { echo "FAIL case22a: [${st:-ii}] rc=$rc calls=$(cat "$calls")"; cat "$err"; exit 1; }
done
for c in "|0|설치되지 않았다" "hn  580.178.04-1ubuntu1|0|설치되지 않았다" "iF  580.178.04-1ubuntu1|0|설치되지 않았다" \
         "ii  580.196.11-1ubuntu1|0|580.196.11" "ii  580.178.04-1ubuntu1|1|전환용"; do
  IFS='|' read -r st conf want_msg <<< "$c"
  reset; NVIDIA_MODULE_FLAVOR=open; INSTALLED_VER=580.178.04-1ubuntu1; DKMS_STATUS="$st"; DKMS_CONF_RC="$conf"
  rc=0; install_driver_pkg_on_host nvidia-driver-580-open >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq 2 && "$INSTALL_FAIL_MSG" == *"nvidia-dkms-580-open"* && "$INSTALL_FAIL_MSG" == *"$want_msg"* ]] \
    || { echo "FAIL case22b: [$st|$conf] rc=$rc msg=[$INSTALL_FAIL_MSG]"; exit 1; }
done
# (22c) 계열만 지정한 cuda 정책도 메타패키지의 그 계열 CUDA 빌드가 없으면(nvidia-driver-535-open) 아무것도 설치하지 않고 2.
reset; DRIVER_VERSION=535; NVIDIA_MODULE_FLAVOR=open
MADISON=' nvidia-driver-535-open | 535.309.01-0ubuntu0.22.04.2 | https://snapshot.ubuntu.com/ubuntu jammy-updates/restricted amd64 Packages'
rc=0; install_driver_pkg_on_host nvidia-driver-535-open >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 && -z "$(installs)" ]] || { echo "FAIL case22c: rc=$rc 설치=[$(installs)]"; exit 1; }
# (22d) 그 실패는 DKMS 빌드·modprobe 전이다 — 실제 install_and_activate_driver 본문(가드 뒤 정의)을 뽑아 실제 설치 함수로 돌린다.
body22="$(sed -n '/^install_and_activate_driver() {$/,/^}$/p' "$here/entrypoint.sh")"
[[ "$(head -n1 <<< "$body22")" == 'install_and_activate_driver() {' ]] || { echo "FAIL case22d: 본문을 못 뽑았다"; exit 1; }
reset; NVIDIA_MODULE_FLAVOR=open; INSTALLED_VER=580.178.04-1ubuntu1; DKMS_STATUS=""
rc=0; ( eval "$body22"; CURRENT_KERNEL=5.15.0-test; PREBUILT_ROOT="$tmp/no-prebuilt"
        install_and_activate_driver nvidia-driver-580-open 580 ) >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 2 ]] && ! grep -qE '^dkms |modprobe' "$calls" || { echo "FAIL case22d: rc=$rc calls=$(cat "$calls")"; exit 1; }

# (23) 고정 설치의 설치 전 모의 설치(전환용 패키지 판별)는 CUDA 고정 패키지를 설치한 뒤, 메타패키지 설치 전에 돈다. 출력의 Inst 줄에 정책 밖 계열의
#      모듈 소스 패키지가 있으면 메타패키지를 설치하지 않고 고정 파일을 되돌린 뒤 4(받기 실패 없는 목록 갱신 뒤). 줄은 CUDA 저장소 실측 형식이다.
reset; DRIVER_VERSION=535.309.01; APT_UPDATE_OK=1
SIM_OUT='Inst nvidia-dkms-580 (580.196.11-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64])'
rc=0; install_driver_pkg_on_host nvidia-driver-535 >/dev/null 2>"$err" || rc=$?
pin_at="$(grep -n 'apt-get install -y --allow-downgrades nvidia-driver-pinning-535.309.01$' "$calls" | cut -d: -f1)"
sim_at="$(grep -n 'apt-get -s -y install --allow-downgrades nvidia-driver-535$' "$calls" | cut -d: -f1)"
rm_at="$(grep -n "^rm -f '/etc/apt/preferences.d/kcloud-nvidia-driver-pin'$" "$calls" | cut -d: -f1)"
[[ "$rc" -eq 4 && "$(installs | wc -l)" -eq 1 && -n "$pin_at" && -n "$sim_at" && -n "$rm_at" && "$pin_at" -lt "$sim_at" && "$sim_at" -lt "$rm_at" \
   && "$INSTALL_FAIL_MSG" == *"(nvidia-dkms-580 580.196.11-1ubuntu1)"* && "$INSTALL_FAIL_MSG" == *"저장소(NVIDIA_APT_REPO=cuda)"* ]] \
  || { echo "FAIL case23a: rc=$rc 설치=[$(installs)] 순서 고정패키지=$pin_at 모의=$sim_at 되돌림=$rm_at msg=[$INSTALL_FAIL_MSG]"; exit 1; }
# (23b) 판정은 새로 설치될 패키지만 본다 — 590 → 595 계열 전환(590 세트 설치 노드, CUDA 실측)의 올림 줄(지금 버전 590 을 대괄호에 둔다)과 지울
#       옛 계열(Remv 줄, 형식은 같은 계열 모듈 계열 전환의 실측)은 보지 않는다. 고정 패키지와 메타패키지를 설치하고 0.
SIM_595="$(cat <<'OUT'
Remv nvidia-dkms-580 [580.178.04-1ubuntu1]
Remv nvidia-kernel-source-580 [580.178.04-1ubuntu1]
Inst nvidia-driver [590.48.01-0ubuntu1] (595.112.13-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64]) []
Inst nvidia-dkms [590.48.01-0ubuntu1] (595.112.13-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64]) []
Inst nvidia-kernel-source [590.48.01-0ubuntu1] (595.112.13-1ubuntu1 NVIDIA CUDA:developer.download.nvidia.com [amd64]) []
OUT
)"
reset; DRIVER_VERSION=595.112.13; INSTALLED_VER=595.112.13-1ubuntu1; APT_UPDATE_OK=1; SIM_OUT="$SIM_595"
rc=0; install_driver_pkg_on_host nvidia-driver >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(installs | wc -l)" -eq 2 && "$(installs | tail -1)" == *" --allow-downgrades nvidia-driver" ]] && grep -q 'apt-get -s -y install' "$calls" \
  || { echo "FAIL case23b: rc=$rc 설치=[$(installs)] msg=[$INSTALL_FAIL_MSG]"; cat "$err"; exit 1; }
unset APT_UPDATE_OK

# (24) 저장소 부재(4)의 사유: 저장소에 있는 그 패키지의 업스트림 버전을 겹침 없이 높은 버전부터 8개까지 담는다. 정책 버전이 다른 모듈 계열의 메타패키지에만
#      있으면 모듈 계열(NVIDIA_MODULE_FLAVOR)이 원인이라고 적는다(전체 버전·계열만 지정한 정책 모두). 사유는 확인이 불완전하다는 꼬리(종료 2)를 붙여도
#      600 바이트 아래다.
M24=""
for v in 580.196.11 580.178.04 580.159.03 580.142.06 580.126.09 580.105.08 580.95.05 580.82.09 580.76.05 580.65.06; do
  for pocket in jammy-updates jammy-security; do M24+=" nvidia-driver-580 | ${v}-0ubuntu0.22.04.1 | http://archive.ubuntu.com/ubuntu ${pocket}/restricted amd64 Packages"$'\n'; done
done
want24='저장소(NVIDIA_APT_REPO=ubuntu)에 없다(저장소의 버전: 580.196.11, 580.178.04, 580.159.03, 580.142.06, 580.126.09, 580.105.08, 580.95.05, 580.82.09) — 정책 version 을 저장소에'
for upd in 1 0; do
  reset; NVIDIA_APT_REPO=ubuntu; DRIVER_VERSION=580.120.01; MADISON="$M24"; APT_UPDATE_OK="$upd"
  rc=0; install_driver_pkg_on_host nvidia-driver-580 >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq $(( upd == 1 ? 4 : 2 )) && "$INSTALL_FAIL_MSG" == *"$want24"* && "$INSTALL_FAIL_MSG" != *"580.76.05"* && "$INSTALL_FAIL_MSG" != *"모듈 계열"* \
     && "$(printf '%s' "$INSTALL_FAIL_MSG" | wc -c)" -lt 600 ]] \
    || { echo "FAIL case24a: [갱신=$upd] rc=$rc $(printf '%s' "$INSTALL_FAIL_MSG" | wc -c)B msg=[$INSTALL_FAIL_MSG]"; exit 1; }
done
M24B=' nvidia-driver-535-open | 535.309.01-0ubuntu0.22.04.2 | https://snapshot.ubuntu.com/ubuntu jammy-updates/restricted amd64 Packages
 nvidia-driver-535 | 535.309.01-1ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages
 nvidia-driver-535 | 535.288.01-0ubuntu1 | https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64  Packages'
for pv in 535.309.01 535; do for upd in 1 0; do
  reset; DRIVER_VERSION="$pv"; NVIDIA_MODULE_FLAVOR=open; MADISON="$M24B"; APT_UPDATE_OK="$upd"
  rc=0; install_driver_pkg_on_host nvidia-driver-535-open >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq $(( upd == 1 ? 4 : 2 )) && "$INSTALL_FAIL_MSG" == *"nvidia-driver-535-open 가 저장소(NVIDIA_APT_REPO=cuda)에 없다(저장소의 버전: 없음)"* \
     && "$INSTALL_FAIL_MSG" == *"다른 모듈 계열의 nvidia-driver-535 에만"* && "$INSTALL_FAIL_MSG" == *"NVIDIA_MODULE_FLAVOR=open"* \
     && "$(printf '%s' "$INSTALL_FAIL_MSG" | wc -c)" -lt 600 && -z "$(installs)" ]] \
    || { echo "FAIL case24b: [정책 $pv 갱신=$upd] rc=$rc $(printf '%s' "$INSTALL_FAIL_MSG" | wc -c)B msg=[$INSTALL_FAIL_MSG]"; exit 1; }
done; done
unset APT_UPDATE_OK

echo "PASS: apt-repo_test"
