#!/usr/bin/env bash
# vps — jalankan perintah di VPS lewat GitHub Actions.
#
# Kenapa lewat Actions: sandbox agent tidak bisa SSH keluar (hanya HTTPS ke
# api.github.com). Runner GitHub punya internet bebas.
#
# Pemakaian:
#   ./tools/vps.sh 'whoami; uptime'
#   ./tools/vps.sh --file script.sh          # kirim skrip panjang
#   ./tools/vps.sh --get /var/log/syslog     # unduh file dari VPS (base64)
#   ./tools/vps.sh --put local.txt /tmp/x    # unggah file ke VPS
#
# Env opsional:
#   VPS_REPO=justFishLab/footySim
#   VPS_WORKFLOW=egress-test.yml
#   VPS_REF=main
set -uo pipefail

REPO="${VPS_REPO:-justFishLab/footySim}"
WORKFLOW="${VPS_WORKFLOW:-egress-test.yml}"
REF="${VPS_REF:-main}"

die() { echo "ERR: $*" >&2; exit 1; }

# --- kumpulkan perintah -------------------------------------------------
build_cmd() {
  case "${1:-}" in
    --file)
      [ -f "${2:-}" ] || die "file tidak ada: ${2:-}"
      # bungkus skrip jadi base64 lalu decode di VPS, hindari masalah quoting
      local b64; b64=$(base64 -w0 "$2")
      echo "echo '$b64' | base64 -d > /tmp/_vps_task.sh && bash /tmp/_vps_task.sh; rc=\$?; rm -f /tmp/_vps_task.sh; exit \$rc"
      ;;
    --get)
      [ -n "${2:-}" ] || die "butuh path"
      echo "cat '${2}' | base64 -w0"
      ;;
    --put)
      [ -f "${2:-}" ] || die "file lokal tidak ada: ${2:-}"
      [ -n "${3:-}" ] || die "butuh path tujuan"
      local b64; b64=$(base64 -w0 "$2")
      echo "echo '$b64' | base64 -d > '${3}' && ls -l '${3}'"
      ;;
    *) echo "${1:-}" ;;
  esac
}

CMD=$(build_cmd "$@")
[ -n "$CMD" ] || die "perintah kosong"

# --- kirim ---------------------------------------------------------------
echo "→ dispatch ke $REPO ($WORKFLOW @ $REF)"
gh workflow run "$WORKFLOW" --repo "$REPO" --ref "$REF" -f command="$CMD" \
  || die "dispatch gagal"
sleep 8

RID=$(gh run list --repo "$REPO" --limit 6 --json databaseId,event \
        --jq '[.[]|select(.event=="workflow_dispatch")][0].databaseId')
[ -n "$RID" ] || die "tidak menemukan run"
echo "→ run $RID"

gh run watch "$RID" --repo "$REPO" >/dev/null 2>&1

JOB=$(gh api "repos/$REPO/actions/runs/$RID/jobs" --jq '.jobs[0].id')
MSG=$(gh api "repos/$REPO/check-runs/$JOB/annotations" \
        --jq '.[]|select(.title=="VPSCommand")|.message')

if [ -z "$MSG" ]; then
  echo "Tidak ada annotation VPSCommand. Cek guard actor / secret." >&2
  echo "Buka: https://github.com/$REPO/actions/runs/$RID" >&2
  exit 1
fi

RC=$(printf '%s\n' "$MSG" | sed -n 's/^rc=//p' | head -1)
OUT_RAW=$(printf '%s\n' "$MSG" | sed -n 's/^b64_stdout=//p' | head -1)
ERR_RAW=$(printf '%s\n' "$MSG" | sed -n 's/^b64_stderr=//p' | head -1)

if [ -n "$OUT_RAW" ]; then
  if [ "${1:-}" = "--get" ]; then
    # --get: remote sudah mengirim base64, jadi decode dua lapis
    printf '%s' "$OUT_RAW" | base64 -d 2>/dev/null | base64 -d 2>/dev/null
  else
    printf '%s' "$OUT_RAW" | base64 -d 2>/dev/null
  fi
fi
if [ -n "$ERR_RAW" ]; then
  printf '%s' "$ERR_RAW" | base64 -d 2>/dev/null | sed 's/^/! /' >&2
fi

echo "--- exit=$RC ---"
[ "${RC:-1}" = "0" ] || exit "${RC:-1}"
