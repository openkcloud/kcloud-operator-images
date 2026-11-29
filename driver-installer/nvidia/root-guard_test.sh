#!/usr/bin/env bash
# ============================================================
# root-guard_test.sh: 호스트 명령 문자열을 실제 셸로 돌리는 시험이 root 로 실행하면 거부하는지 시험
# 상세: id -u 가 0 을 내는 가짜 PATH 로 각 시험을 돌려 본문 없이 stderr 의 REFUSE 한 줄·종료 1 로 끝나는지 본다(본문을 돌리면 PASS 가 나오고,
#       건너뛰기·종료 0 은 make test 가 통과로 집계한다).
# 생성일: 2026-11-29
# ============================================================
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf '#!/usr/bin/env bash\necho 0\n' > "$tmp/id"; chmod +x "$tmp/id"

for t in host-safety_test.sh nvidia-blacklist_test.sh; do
  out="$(PATH="$tmp:$PATH" bash "$here/$t" 2>"$tmp/err")"; rc=$?
  [[ "$rc" -eq 1 && -z "$out" && "$(cat "$tmp/err")" == REFUSE:* && "$(wc -l < "$tmp/err")" -eq 1 ]] \
    || { echo "FAIL: $t 가 root(id -u=0)에서 거부하지 않는다: rc=$rc stdout=$(head -c 200 <<< "$out") stderr=$(head -c 200 "$tmp/err")"; exit 1; }
done
echo "PASS: root-guard_test"
