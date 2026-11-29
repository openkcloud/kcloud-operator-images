#!/usr/bin/env bash
# ============================================================
# entrypoint_test.sh: Tenstorrent entrypoint.sh 시험 — 함수만 불러오기, 빌드 도구 설치(needrestart 억제 포함), passthrough 보류(기본값 포함), 모든 커널 DKMS 빌드, 잠금 대기, root 실행 거부
# 상세: 함수 정의만 source(ENTRYPOINT_LIB_ONLY=1)하고 ns 를 가짜로 둔다. 호스트 스크립트(PCI 순회·헤더 커널 목록·잠금 대기)는
#       경로를 임시 디렉터리로 바꾸거나 가짜 fuser·ps·sleep 을 PATH 앞에 두고 로컬에서 실제 본문을 돌린다. 실행부의 passthrough
#       블록은 sed 로 뽑아 eval 한다. host 접촉 없이 도는 순수 bash 시험이다.
# 생성일: 2026-11-29 | 수정일: 2026-11-29
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 변수 대입은 source 한 entrypoint.sh 의 함수·블록이 읽는다(이 파일에선 미참조로 보인다).
set -uo pipefail
# 호스트 스크립트 본문(PCI 순회·잠금 대기 등)을 이 기계에서 bash 로 돌리므로 root 로는 실행하지 않는다 — 본문이 잘못 바뀌면 실제 apt·dpkg·잠금 파일을
#   건드릴 수 있다. 건너뛰기(종료 0)는 통과로 집계되므로 거부(종료 1)한다.
[[ "$(id -u)" -ne 0 ]] || { echo "REFUSE: root 로 실행하지 않는다 — 일반 사용자로 실행한다" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"; err="$tmp/err"

# (1) lib-only source: 함수가 정의되고 실행부(마커 이관 source·설치)는 돌지 않는다 — 새 프로세스에서 확인한다.
out1="$(ENTRYPOINT_LIB_ONLY=1 bash -c 'ns() { echo "ns $*"; }; source "$1" || exit 9
  for f in install_tt_dkms tt_dkms_install_all ensure_tt_build_tools tt_has_installable_device tt_header_kernels tt_apt_wait; do
    declare -F "$f" >/dev/null || echo "missing $f"; done; echo sourced' _ "$ep" 2>&1)"
[[ "$out1" == "sourced" ]] || { echo "FAIL case1: lib-only source 결과=[$out1]"; exit 1; }

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +e

# 가짜 ns: 호출을 남기고, 사례가 정한 호스트 상태(HOST_HAS: 있는 것 목록)로 답한다.
HOST_HAS=""; APT_RC=0; BUILD_FAIL_K=""
ns() {
  echo "$*" >> "$calls"
  case "$*" in
    "command -v dkms >/dev/null 2>&1")              [[ " ${HOST_HAS} " == *" dkms "* ]] ;;
    "dpkg -s build-essential >/dev/null 2>&1")      [[ " ${HOST_HAS} " == *" build-essential "* ]] ;;
    "command -v gcc >/dev/null 2>&1 && command -v make >/dev/null 2>&1") [[ " ${HOST_HAS} " == *" gcc-make "* ]] ;;
    "[ -d /lib/modules/"*"/build ]")                [[ " ${HOST_HAS} " == *" build-dir "* ]] ;;
    "dpkg -s linux-headers-"*)                      [[ " ${HOST_HAS} " == *" headers-pkg "* ]] ;;
    *"apt-get install"*)                            return "${APT_RC}" ;;
    *'for d in /lib/modules/*/'*)                   printf '%s\n' ${HEADER_KERNELS:-} ;;
    "dkms build -m tenstorrent -v "*)               [[ -z "${BUILD_FAIL_K}" || "$*" != *" -k ${BUILD_FAIL_K}" ]] ;;
    *)                                              return 0 ;;
  esac
}
tt_apt_wait() { echo "tt_apt_wait" >> "$calls"; return 0; }
reset() { : > "$calls"; : > "$err"; HOST_HAS=""; APT_RC=0; BUILD_FAIL_K=""; HEADER_KERNELS=""; }
apt_lines() { grep 'apt-get' "$calls"; }

# (2) 새 노드(dkms·build-essential·헤더 없음): 목록을 갱신하고 셋을 한 번에 설치한다(--no-install-recommends). 잠금은 매번 기다린다.
reset; HOST_HAS=""
rc=0; ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
want2=$'apt-get update -y\nDEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get install -y --no-install-recommends dkms build-essential linux-headers-5.15.0-198-generic'
[[ "$rc" -eq 0 && "$(apt_lines)" == "$want2" ]] || { echo "FAIL case2: rc=$rc apt=[$(apt_lines)]"; exit 1; }
[[ "$(grep -c '^tt_apt_wait$' "$calls")" -eq 2 ]] || { echo "FAIL case2: 잠금 대기 $(grep -c '^tt_apt_wait$' "$calls")회 (2 기대)"; exit 1; }
# (3) 빠진 것만 설치한다: dkms 만 없음 → dkms 만. 헤더는 커널 build 디렉터리나 headers 패키지 중 하나가 있으면 있는 것이다.
reset; HOST_HAS="gcc-make headers-pkg"
ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>&1
[[ "$(apt_lines | tail -1)" == *"--no-install-recommends dkms" ]] || { echo "FAIL case3: apt=[$(apt_lines)]"; exit 1; }
# (4) 다 있으면 apt 를 부르지 않는다(air-gap 노드 포함).
reset; HOST_HAS="dkms gcc-make build-dir"
rc=0; ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 && -z "$(apt_lines)" ]] && ! grep -q tt_apt_wait "$calls" || { echo "FAIL case4: rc=$rc calls=$(cat "$calls")"; exit 1; }
# (5) 설치 실패는 1 과 사유(설치하려던 패키지).
reset; APT_RC=100
rc=0; ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q 'dkms build-essential linux-headers-5.15.0-198-generic' "$err" || { echo "FAIL case5: rc=$rc err=$(cat "$err")"; exit 1; }
# (5b) build-essential 메타패키지는 판정 기준이 아니다: dkms·gcc·make·헤더가 있고 build-essential 만 없는 노드(apt 도 실패)는 apt 없이 0.
reset; HOST_HAS="dkms gcc-make build-dir"; APT_RC=100
rc=0; ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && -z "$(apt_lines)" ]] || { echo "FAIL case5b: rc=$rc apt=[$(apt_lines)]"; exit 1; }
# (5c) gcc·make 만 없고 설치가 실패하면 경고하고 0(빌드는 DKMS 가 판정한다). dkms 나 헤더가 빠진 채 실패하면 1.
reset; HOST_HAS="dkms build-dir"; APT_RC=100
rc=0; ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 && "$(apt_lines | tail -1)" == *"--no-install-recommends build-essential" ]] && grep -q '\[WARN\]' "$err" \
  || { echo "FAIL case5c: rc=$rc apt=[$(apt_lines)] err=$(cat "$err")"; exit 1; }
for has in "gcc-make build-dir" "dkms gcc-make"; do
  reset; HOST_HAS="$has"; APT_RC=100
  rc=0; ensure_tt_build_tools 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
  [[ "$rc" -eq 1 ]] || { echo "FAIL case5d: 있는 것=[$has] 인데 설치 실패를 rc=$rc 로 넘겼다"; exit 1; }
done
# (5e) 실제 호스트 명령으로 본다: PATH 에 dkms·gcc 만 있고 make 가 없으면 build-essential 이 빠진 것이다(command -v 는 여러 이름 중
#      하나만 있어도 0 이라 이름마다 따로 확인해야 한다).
mkdir -p "$tmp/onlygcc"; printf '#!/bin/sh\n' > "$tmp/onlygcc/gcc"; cp "$tmp/onlygcc/gcc" "$tmp/onlygcc/dkms"; chmod +x "$tmp/onlygcc/"*
got5e="$( ns() { PATH="$tmp/onlygcc" "$BASH" -c "$*"; }; tt_missing_build_pkgs 5.15.0-198-generic )"
[[ " $got5e " == *" build-essential "* && " $got5e " != *" dkms "* ]] || { echo "FAIL case5e: make 가 없는데 빠진 것=[$got5e]"; exit 1; }
# (5f) 호스트에서 패키지를 설치·설정·갱신·제거하는 apt-get/dpkg 호출은 모두 needrestart 억제 환경(NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l)을
#      단다 — 이 디렉터리의 설치기 스크립트(시험 제외)의 코드 줄을 훑는다. 호출을 3개 미만으로 찾으면(정규식·소스 구조 변경) 훑기가 무효라
#      실패한다(entrypoint 1개 + check-kernel-headers 2개).
pkg_re='(apt(-get)?[^|;&"]* (install|reinstall|remove|purge|autoremove|upgrade|dist-upgrade|full-upgrade)|dpkg +(-i|--install|--configure|-r|--remove|-P|--purge|--unpack))'
found5f=0
for f in "$here"/*.sh; do
  [[ "$f" == *_test.sh ]] && continue
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ $pkg_re ]] || continue
    found5f=$((found5f+1))
    [[ "$line" == *"NEEDRESTART_SUSPEND=1"* && "$line" == *"NEEDRESTART_MODE=l"* ]] \
      || { echo "FAIL case5f: ${f##*/} 의 패키지 변경 호출에 needrestart 억제 환경이 없다: $line"; exit 1; }
  done < "$f"
done
[[ "$found5f" -ge 3 ]] || { echo "FAIL case5f: 패키지 변경 호출을 ${found5f}개만 찾았다(3개 이상 기대 — 훑기 무효)"; exit 1; }
# (5g) 호스트 apt-get 프로세스의 환경에 억제 변수가 실제로 들어간다: ns 를 PATH 에 가짜 apt-get 하나뿐인 로컬 bash 로 바꿔 apt-get 이 받은
#      환경을 기록한다(실제 apt-get·dpkg 는 부르지 않는다). 시험 환경에 같은 변수가 이미 있어도 통과하지 않도록 먼저 지우고, 커널 이름은
#      이 기계에 없는 값을 쓴다.
mkdir -p "$tmp/aptbin"
printf '#!/bin/sh\necho "$1 SUSPEND=${NEEDRESTART_SUSPEND-unset} MODE=${NEEDRESTART_MODE-unset} FRONTEND=${DEBIAN_FRONTEND-unset}" >> "$APT_ENV_LOG"\n' > "$tmp/aptbin/apt-get"
chmod +x "$tmp/aptbin/apt-get"
export APT_ENV_LOG="$tmp/apt-env"; : > "$APT_ENV_LOG"
reset
( unset NEEDRESTART_SUSPEND NEEDRESTART_MODE DEBIAN_FRONTEND; ns() { PATH="$tmp/aptbin" "$BASH" -c "$*"; }; ensure_tt_build_tools 9.9.9-kcloud-test ) >/dev/null 2>&1
[[ "$(cat "$APT_ENV_LOG")" == *$'install SUSPEND=1 MODE=l FRONTEND=noninteractive'* ]] \
  || { echo "FAIL case5g: 호스트 apt-get install 이 받은 환경=[$(cat "$APT_ENV_LOG")]"; exit 1; }
# (6) DKMS 경로는 빌드 도구 확인을 DKMS 작업보다 먼저 한다(실제 본문의 순서).
body6="$(sed -n '/^install_tt_dkms() {$/,/^}$/p' "$ep")"
e6="$(grep -n 'ensure_tt_build_tools' <<< "$body6" | head -1 | cut -d: -f1)"; d6="$(grep -n 'tt_dkms_install_all' <<< "$body6" | head -1 | cut -d: -f1)"
[[ -n "$e6" && -n "$d6" && "$e6" -lt "$d6" ]] || { echo "FAIL case6: 빌드 도구 확인($e6)이 DKMS($d6)보다 앞서지 않는다"; exit 1; }

# (7) 모든 커널 DKMS: 실행 커널을 먼저 빌드·설치하고, 헤더가 있는 다른 설치 커널도 빌드·설치한다. 로드(modprobe)는 하지 않는다.
reset; HEADER_KERNELS="5.15.0-198-generic 5.15.0-204-generic"
rc=0; tt_dkms_install_all 2.11.0 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
want7=$'dkms remove -m tenstorrent -v 2.11.0 --all 2>/dev/null || true\ndkms add -m tenstorrent -v 2.11.0 2>/dev/null || true\ndkms build -m tenstorrent -v 2.11.0 -k 5.15.0-198-generic\ndkms install -m tenstorrent -v 2.11.0 -k 5.15.0-198-generic --force\ndkms build -m tenstorrent -v 2.11.0 -k 5.15.0-204-generic\ndkms install -m tenstorrent -v 2.11.0 -k 5.15.0-204-generic --force'
[[ "$rc" -eq 0 && "$(grep '^dkms ' "$calls")" == "$want7" ]] && ! grep -q modprobe "$calls" \
  || { echo "FAIL case7: rc=$rc dkms=[$(grep '^dkms ' "$calls")]"; exit 1; }
# (8) 다른 커널의 빌드 실패는 경고만 하고 0. 실행 커널의 실패는 1 이고 다른 커널은 빌드하지 않는다.
reset; HEADER_KERNELS="5.15.0-198-generic 5.15.0-204-generic"; BUILD_FAIL_K=5.15.0-204-generic
rc=0; tt_dkms_install_all 2.11.0 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 0 ]] && grep -q '5.15.0-204-generic 용 tenstorrent 2.11.0 빌드 실패' "$err" || { echo "FAIL case8a: rc=$rc err=$(cat "$err")"; exit 1; }
reset; HEADER_KERNELS="5.15.0-198-generic 5.15.0-204-generic"; BUILD_FAIL_K=5.15.0-198-generic
rc=0; tt_dkms_install_all 2.11.0 5.15.0-198-generic >/dev/null 2>"$err" || rc=$?
[[ "$rc" -eq 1 ]] && ! grep -q -- '-k 5.15.0-204-generic' "$calls" || { echo "FAIL case8b: rc=$rc calls=$(cat "$calls")"; exit 1; }

# (9) 헤더 커널 목록(실제 호스트 스크립트): /lib/modules/<커널>/build 가 디렉터리(헤더 심볼릭 링크 포함)인 커널만 낸다.
mkdir -p "$tmp/lib/modules/5.15.0-198-generic/build" "$tmp/lib/modules/5.15.0-100-generic/updates" "$tmp/headers-204" "$tmp/lib/modules/5.15.0-204-generic"
ln -s "$tmp/headers-204" "$tmp/lib/modules/5.15.0-204-generic/build"
ln -s "$tmp/missing" "$tmp/lib/modules/5.15.0-100-generic/build"   # 헤더 패키지가 지워져 끊긴 링크
got9="$( ns() { bash -c "${*//\/lib\/modules\//$tmp/lib/modules/}"; }; tt_header_kernels | paste -sd' ' - )"
[[ "$got9" == "5.15.0-198-generic 5.15.0-204-generic" ]] || { echo "FAIL case9: [$got9]"; exit 1; }

# (10) passthrough 판정(실제 호스트 스크립트): 가짜 PCI 트리에서 Tenstorrent(0x1e52) 장치만 센다.
pci="$tmp/pci"
dev() { mkdir -p "$pci/$1" "$tmp/drivers/$3"; echo "$2" > "$pci/$1/vendor"; [[ "$3" == none ]] || ln -sfn "$tmp/drivers/$3" "$pci/$1/driver"; }
judge() { ( ns() { bash -c "${*//\/sys\/bus\/pci\/devices\//$pci/}"; }; tt_has_installable_device ) && echo install || echo skip; }
rm -rf "$pci"; mkdir -p "$pci"; dev 0000:00:1f.0 0x8086 vfio-pci
[[ "$(judge)" == install ]] || { echo "FAIL case10a: 장치 없는 노드는 가드를 적용하지 않는다"; exit 1; }
dev 0000:af:00.0 0x1e52 vfio-pci; dev 0000:b1:00.0 0x1e52 vfio-pci
[[ "$(judge)" == skip ]] || { echo "FAIL case10b: 전부 vfio-pci 인데 설치 대상으로 봤다"; exit 1; }
dev 0000:b1:00.0 0x1e52 tenstorrent
[[ "$(judge)" == install ]] || { echo "FAIL case10c: tenstorrent 바인딩이 있는데 보류했다"; exit 1; }
rm -f "$pci/0000:b1:00.0/driver"
[[ "$(judge)" == install ]] || { echo "FAIL case10d: 미바인딩 장치가 있는데 보류했다"; exit 1; }

# (11) 실행부 passthrough 블록: 전부 vfio-pci 이고 SKIP_ON_PASSTHROUGH 가 false 가 아니면 설치 없이 마커를 남기고 job 모드는 0 으로 끝낸다.
#      SKIP_ON_PASSTHROUGH=false 이거나 설치 대상이 있으면 블록을 지나간다(다음 줄로 간다).
block="$(sed -n '/^# --- PASSTHROUGH GUARD ---$/,/^CURRENT_VERSION=/p' "$ep" | sed '$d')"
[[ "$block" == *"tt_has_installable_device"* ]] || { echo "FAIL case11: passthrough 블록을 못 뽑았다"; exit 1; }
run_block() {   # $1: 판정 결과(0 설치 대상, 1 전부 vfio-pci), $2: SKIP_ON_PASSTHROUGH
  ( verdict="$1"; tt_has_installable_device() { return "$verdict"; }; touch() { echo "touch $*" >> "$calls"; }
    sleep() { echo "idle-loop" >> "$calls"; exit 7; }   # job 모드인데 상주 루프로 들어가면 멈추지 않고 실패로 드러낸다
    SKIP_ON_PASSTHROUGH="$2"; RUN_MODE=job; MARKER_DIR=/var/lib/kcloud-operator
    eval "$block"; echo passed >> "$calls" ) >/dev/null 2>&1
}
reset; rc=0; run_block 1 true || rc=$?
[[ "$rc" -eq 0 ]] && grep -qx 'touch /var/lib/kcloud-operator/passthrough-skip' "$calls" && grep -qx 'touch /tmp/driver-ready' "$calls" \
  && ! grep -q '^passed$' "$calls" || { echo "FAIL case11a: rc=$rc calls=$(cat "$calls")"; exit 1; }
reset; run_block 1 false; grep -q '^passed$' "$calls" && ! grep -q passthrough-skip "$calls" || { echo "FAIL case11b: $(cat "$calls")"; exit 1; }
reset; run_block 0 true;  grep -q '^passed$' "$calls" && ! grep -q passthrough-skip "$calls" || { echo "FAIL case11c: $(cat "$calls")"; exit 1; }
# (11d) 기본값: run_block 은 SKIP_ON_PASSTHROUGH 를 늘 명시하므로 기본값을 못 본다. 값을 지운 새 프로세스에서 lib-only 로 source 하면 기본값은
#       true 이고, 전부 vfio-pci 라는 판정이면 값을 주지 않아도 설치 없이 마커를 남기고 job 모드는 0 으로 끝낸다.
out11d="$(env -u SKIP_ON_PASSTHROUGH ENTRYPOINT_LIB_ONLY=1 bash -c '
  source "$1" || exit 9
  echo "default=${SKIP_ON_PASSTHROUGH-<unset>}"
  ns() { echo "ns $*"; }; touch() { echo "touch $*"; }
  tt_has_installable_device() { return 1; }
  sleep() { echo idle-loop; exit 7; }
  RUN_MODE=job
  eval "$2"
  echo block-passed' _ "$ep" "$block" 2>&1)"; rc11d=$?
[[ "$rc11d" -eq 0 && "$out11d" == *"default=true"* && "$out11d" == *"ns touch /var/lib/kcloud-operator/passthrough-skip"* \
  && "$out11d" != *"block-passed"* && "$out11d" != *"idle-loop"* ]] || { echo "FAIL case11d: rc=$rc11d out=[$out11d]"; exit 1; }

# (12) 잠금 대기(실제 호스트 스크립트, 가짜 fuser·ps·sleep): 기다리는 잠금 파일(lock-frontend·lock·lists/lock) 하나가 계속 잡혀 있으면 180회에서
#      멈추고 그 파일과 잡은 프로세스를 사유로 남긴다. 가짜 fuser 는 BUSY_FILES 에 든 파일이 인자에 있을 때만 잡힌 것으로 답하므로(실제 fuser
#      와 같다) 기다리는 목록에서 파일 하나가 빠지면 그 파일의 사례가 실패한다.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/fuser" <<'EOF'
#!/usr/bin/env bash
rc=1
for f in "$@"; do
  [[ " ${BUSY_FILES-} " == *" $f "* ]] && { echo " 4242"; rc=0; }
done
exit "$rc"
EOF
printf '#!/usr/bin/env bash\n[[ "$*" == *"-p 4242"* ]] && echo "   4242 unattended-upgr"\n' > "$tmp/bin/ps"
printf '#!/usr/bin/env bash\necho x >> "$SLEEPS"\n' > "$tmp/bin/sleep"
chmod +x "$tmp/bin/"*
export SLEEPS="$tmp/sleeps"
unset -f tt_apt_wait; eval "$(sed -n '/^tt_apt_wait() {$/,/^}$/p' "$ep")"   # 앞 사례의 가짜를 실제 본문으로 되돌린다
for busy in "" /var/lib/dpkg/other-lock /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock; do
  : > "$SLEEPS"; rc=0
  ( export BUSY_FILES="$busy"; ns() { PATH="$tmp/bin:$PATH" bash -c "$*"; }; tt_apt_wait ) >/dev/null 2>"$err" || rc=$?
  if [[ -z "$busy" || "$busy" == */other-lock ]]; then   # 아무것도 안 잡혔거나 기다리는 목록에 없는 파일만 잡힘 → 기다리지 않는다
    [[ "$rc" -eq 0 && ! -s "$SLEEPS" ]] || { echo "FAIL case12a: 잡힌 파일=[$busy] rc=$rc"; exit 1; }
  else
    [[ "$rc" -eq 1 && "$(wc -l < "$SLEEPS")" -eq 180 && "$(cat "$err")" == *"$busy: 4242 unattended-upgr"* ]] \
      || { echo "FAIL case12b: 잡힌 파일=[$busy] rc=$rc sleeps=$(wc -l < "$SLEEPS") err=$(cat "$err")"; exit 1; }
  fi
done

# (13) root 로 실행하면 거부한다(id -u 가 0 을 답하는 가짜 id 를 PATH 앞에 두고 확인). 거부가 빠진 시험을 다시 부르면 이 사례가 끝없이 중첩되므로,
#      확인용 실행에는 ROOT_GUARD_PROBE 를 주어 이 사례를 건너뛴다.
if [[ -z "${ROOT_GUARD_PROBE:-}" ]]; then
  mkdir -p "$tmp/rootbin"
  printf '#!/usr/bin/env bash\nif [[ "$1" == -u ]]; then echo 0; else exec /usr/bin/id "$@"; fi\n' > "$tmp/rootbin/id"; chmod +x "$tmp/rootbin/id"
  out="$(ROOT_GUARD_PROBE=1 PATH="$tmp/rootbin:$PATH" bash "$here/entrypoint_test.sh" 2>&1)"; rc=$?
  [[ "$rc" -eq 1 && "$out" == "REFUSE: "* ]] || { echo "FAIL case13: root 에서 거부하지 않는다 rc=$rc out=[${out:0:200}]"; exit 1; }
fi

echo "PASS: entrypoint_test"
