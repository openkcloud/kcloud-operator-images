#!/usr/bin/env bash
# ============================================================
# egl-purge_test.sh: 기존 메이저 purge 뒤에 남는 libnvidia-egl-* 자동 설치 패키지만 골라, 모의 실행(apt-get -s purge)이 선별한 이름만 제거할 때 purge 하는지 시험
# 상세: entrypoint.sh 함수만 source 하고 ns 를 가짜로 둔다. apt-mark 는 가짜 함수(자동 설치·hold 목록 고정 데이터)이고, 대상 선별
#       파이프라인(grep·sort·comm)은 실제로 돌린다. apt-get purge 는 실행하지 않고 명령 줄만 기록한다. 모의 실행은 가짜 ns 가 apt 와 같은
#       형식(Purg <이름> [<버전>] 줄)으로 낸다 — 선별 밖 패키지를 낸 사례와 실패한 사례는 purge 를 부르지 않아야 한다.
# 생성일: 2026-12-01 | 수정일: 2026-12-01
# ============================================================
# shellcheck disable=SC2034
# 파일 전체에 적용 — 전역 대입(AUTO·HOLD 등)은 가짜 apt-mark 가 읽는다.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
ep="$here/entrypoint.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
calls="$tmp/calls"; simcalls="$tmp/simcalls"; out="$tmp/out"; err="$tmp/err"

ENTRYPOINT_LIB_ONLY=1
# shellcheck source=/dev/null
source "$ep"
set +eE

AUTO=""; HOLD=""; PURGE_RC=0; SIM_RC=0; SIM_EXTRA=""; SEL_FAIL=0
apt-mark() {
  case "$1" in
    showauto) printf '%s' "${AUTO}" ;;
    showhold) printf '%s' "${HOLD}" ;;
    *)        echo "apt-mark $*" >> "$calls" ;;
  esac
}
# 모의 실행(apt-get -s -y purge <이름들>): 실제 apt 처럼 purge 대상 이름마다 "Purg <이름> [<버전>]" 줄을 내고, 의존해서 함께 제거될 패키지는 SIM_EXTRA 로 더한다.
ns() {
  local cmd="$*" n
  case "$cmd" in
    *"apt-get -s -y purge"*) echo "$cmd" >> "$simcalls"
                             for n in ${cmd##*purge }; do printf 'Purg %s [1.0-1]\n' "$n"; done
                             printf '%s' "${SIM_EXTRA}"; return "${SIM_RC}" ;;
    *"apt-get purge"*)       echo "$cmd" >> "$calls"; return "${PURGE_RC}" ;;
    *"comm -23"*)            [[ "${SEL_FAIL}" != 1 ]] || return 1; eval "$cmd" ;;
    *)                       eval "$cmd" ;;
  esac
}
reset() { : > "$calls"; : > "$simcalls"; : > "$out"; : > "$err"; AUTO=""; HOLD=""; PURGE_RC=0; SIM_RC=0; SIM_EXTRA=""; SEL_FAIL=0; }
# 운영과 같이 set -Eeuo pipefail 로 돌려, 대상이 없거나 purge 가 실패해도 중단하지 않는지까지 본다.
run() { ( set -Eeuo pipefail; purge_egl_leftovers ) >"$out" 2>"$err"; }

EGL=$'libnvidia-egl-gbm1\nlibnvidia-egl-wayland1\nlibnvidia-egl-xcb1\nlibnvidia-egl-xlib1\n'
WANT="${HOST_PKG_ENV} apt-get purge -y libnvidia-egl-gbm1 libnvidia-egl-wayland1 libnvidia-egl-xcb1 libnvidia-egl-xlib1"

# (1) 자동 설치된 libnvidia-egl-* 4개를 한 번에 purge 하고, 지운 이름을 log_info 한 줄로 남긴다. 무관한 자동 설치 패키지와 다른
#     libnvidia-*(libnvidia-gl-580)는 대상이 아니다.
#     이름 중간에 libnvidia-egl- 이 든 패키지(nvidia-libnvidia-egl-x)도 대상이 아니다(접두 일치). 모의 실행은 선별한 이름 전부를 한 번에 받는다.
reset; AUTO="libegl1"$'\n'"libgbm1"$'\n'"libnvidia-gl-580"$'\n'"nvidia-libnvidia-egl-x"$'\n'"${EGL}"
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "$WANT" && "$(cat "$out")" == "[INFO] Purging leftover libnvidia-egl packages: libnvidia-egl-gbm1 libnvidia-egl-wayland1 libnvidia-egl-xcb1 libnvidia-egl-xlib1" ]] \
  || { echo "FAIL case1: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
[[ "$(cat "$simcalls")" == "LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge libnvidia-egl-gbm1 libnvidia-egl-wayland1 libnvidia-egl-xcb1 libnvidia-egl-xlib1" ]] \
  || { echo "FAIL case1: 모의 실행 명령 줄 simcalls=[$(cat "$simcalls")]"; exit 1; }

# (2) showauto 에 있는 이름만 대상이다 — 하나만 있으면 그 하나만 purge 한다.
reset; AUTO=$'libnvidia-egl-gbm1\n'
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y libnvidia-egl-gbm1" ]] \
  || { echo "FAIL case2: rc=$rc calls=[$(cat "$calls")]"; exit 1; }

# (3) hold 된 패키지는 대상에서 빼고, hold 를 풀거나 바꾸지 않는다.
reset; AUTO="${EGL}"; HOLD=$'libnvidia-egl-wayland1\nlinux-image-generic\n'
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y libnvidia-egl-gbm1 libnvidia-egl-xcb1 libnvidia-egl-xlib1" ]] \
  || { echo "FAIL case3a: rc=$rc calls=[$(cat "$calls")]"; exit 1; }
! grep -q 'apt-mark' "$calls" || { echo "FAIL case3b: hold 를 건드렸다: $(cat "$calls")"; exit 1; }

# (4) 대상이 없으면(모두 hold 이거나 egl 이 없다) apt 를 부르지 않고 로그도 남기지 않으며 0 으로 끝난다.
reset; AUTO="${EGL}"; HOLD="${EGL}"
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" ]] || { echo "FAIL case4a: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }
reset; AUTO=$'libegl1\nlibgbm1\n'
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" ]] || { echo "FAIL case4b: rc=$rc calls=[$(cat "$calls")] out=[$(cat "$out")]"; exit 1; }

# (5) purge 가 실패해도 설치를 중단하지 않고(종료 0) 경고만 stderr 에 남긴다.
reset; AUTO="${EGL}"; PURGE_RC=100
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$err")" == "[WARN] libnvidia-egl 잔여 패키지 purge 실패("*") — 설치를 계속한다" ]] \
  || { echo "FAIL case5: rc=$rc err=[$(cat "$err")]"; exit 1; }

# (6) 일반 autoremove 는 쓰지 않는다.
! sed -n '/^egl_leftover_pkgs() {$/,/^}$/p;/^purge_egl_leftovers() {$/,/^}$/p' "$ep" | grep -v '^ *#' | grep -q autoremove \
  || { echo "FAIL case6: egl purge 함수가 autoremove 를 쓴다"; exit 1; }

# (7) 실행부는 기존 메이저 purge(dkms remove)와 잔여 패키지 확인 사이에서 한 번만 부른다.
calls_at="$(grep -n '^  purge_egl_leftovers$' "$ep" | cut -d: -f1)"
# shellcheck disable=SC2016  # 단일 따옴표 안의 ${OLD_MAJOR} 는 entrypoint.sh 본문의 글자 그대로 찾는다
dkms_at="$(grep -n 'dkms remove nvidia/\${OLD_MAJOR} --all' "$ep" | cut -d: -f1)"
remain_at="$(grep -n '^  # 잔여 패키지 확인$' "$ep" | cut -d: -f1)"
[[ "$(grep -c '^  purge_egl_leftovers$' "$ep")" == "1" && -n "$dkms_at" && -n "$remain_at" && "$dkms_at" -lt "$calls_at" && "$calls_at" -lt "$remain_at" ]] \
  || { echo "FAIL case7: 호출 위치 calls_at=$calls_at dkms_at=$dkms_at remain_at=$remain_at"; exit 1; }

# (8) purge 는 선별한 패키지에 의존하는 설치된 패키지도 지우므로 모의 실행(apt-get -s purge)이 선별 밖 패키지를 제거 대상으로 내면 purge 를 부르지 않는다.
#     경고 한 줄에 그 패키지 이름을 남기고 종료 0(설치 계속). 실제 apt 는 purge 대상을 Purg 줄로 내므로 그 형식을 기본으로 하고, remove 형식(Remv)도 같다.
GL_EXTRA=$'Purg libnvidia-gl [595.112.07-1ubuntu1]\nPurg nvidia-driver-open [595.112.07-1ubuntu1] [xserver-xorg-video-nvidia:amd64 ]\n'
for fmt in Purg Remv; do
  reset; AUTO="${EGL}"; SIM_EXTRA="${GL_EXTRA//Purg/$fmt}"
  run; rc=$?
  [[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" && "$(cat "$err")" == "[WARN] libnvidia-egl 잔여 패키지 purge 가 선별 밖 패키지(libnvidia-gl nvidia-driver-open)도 제거하므로 건너뛰고 설치를 계속한다" ]] \
    || { echo "FAIL case8a: [$fmt] rc=$rc purge=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
done
#     선별한 이름의 일부일 뿐인 다른 이름(libnvidia-egl-gbm)은 선별한 이름이 아니다(이름 전체 일치).
reset; AUTO=$'libnvidia-egl-gbm1\n'; SIM_EXTRA=$'Purg libnvidia-egl-gbm [1.0-1]\n'
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && "$(cat "$err")" == *"(libnvidia-egl-gbm)"* ]] || { echo "FAIL case8b: rc=$rc purge=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
#     모의 실행이 실패하면(출력이 선별한 이름뿐이어도) purge 를 건너뛰고 경고만 남긴다.
reset; AUTO="${EGL}"; SIM_RC=100
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$out" && "$(cat "$err")" == "[WARN] libnvidia-egl 잔여 패키지 purge 의 모의 실행 실패("*") — purge 를 건너뛰고 설치를 계속한다" ]] \
  || { echo "FAIL case8c: rc=$rc purge=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }
#     대상이 없으면 모의 실행도 하지 않는다.
reset; AUTO=$'libegl1\n'
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$simcalls" ]] || { echo "FAIL case8d: 대상이 없는데 모의 실행했다 simcalls=[$(cat "$simcalls")]"; exit 1; }

# (9) 선별 파이프라인의 보호 장치 — comm 은 정렬된 입력이 전제라 양쪽 sort -u 가 필요하고(정렬되지 않은 목록에서도 정확히 차집합만 purge),
#     선별 명령이 실패해도 set -Eeuo pipefail 에서 설치를 중단하지 않는다(대상 없음으로 본다).
reset; AUTO=$'libnvidia-egl-xlib1\nlibnvidia-egl-xcb1\nlibnvidia-egl-wayland1\nlibnvidia-egl-gbm1\nlibnvidia-egl-xcb1\n'; HOLD=$'libnvidia-egl-xcb1\nlibnvidia-egl-gbm1\n'
run; rc=$?
[[ "$rc" -eq 0 && "$(cat "$calls")" == "${HOST_PKG_ENV} apt-get purge -y libnvidia-egl-wayland1 libnvidia-egl-xlib1" ]] \
  || { echo "FAIL case9a: 정렬되지 않은 목록 rc=$rc purge=[$(cat "$calls")] err=[$(cat "$err")]"; exit 1; }
reset; AUTO="${EGL}"; SEL_FAIL=1
run; rc=$?
[[ "$rc" -eq 0 && ! -s "$calls" && ! -s "$simcalls" && ! -s "$out" ]] || { echo "FAIL case9b: 선별이 실패했는데 rc=$rc purge=[$(cat "$calls")] out=[$(cat "$out")] err=[$(cat "$err")]"; exit 1; }

echo "PASS: egl-purge_test"
