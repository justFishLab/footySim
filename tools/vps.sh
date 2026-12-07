#!/usr/bin/env bash
# vps.sh — jalankan perintah & transfer file ter-chunk ke/dari VPS via GitHub Actions.
#
# Kenapa lewat Actions: sandbox agent tidak bisa SSH keluar (hanya HTTPS ke
# api.github.com). Runner GitHub punya internet bebas dan mengirim hasil balik
# lewat Check Runs API / annotations di api.github.com.
#
# Pemakaian:
#   ./tools/vps.sh '<cmd>'                   # jalankan perintah (output panjang auto-chunked)
#   ./tools/vps.sh --file <script.sh>        # kirim & jalankan skrip (auto-chunked bila besar)
#   ./tools/vps.sh --get <remote> [local]    # unduh file ter-chunk + verifikasi SHA-256
#                                            # (jika [local] kosong atau '-', tulis raw ke stdout)
#   ./tools/vps.sh --put <local> <remote>    # unggah file ter-chunk + verifikasi SHA-256
#   ./tools/vps.sh --probe                   # jalankan probe TCP/banner/HTTP diagnostik
#
# Env opsional:
#   VPS_REPO=justFishLab/footySim
#   VPS_WORKFLOW=egress-test.yml
#   VPS_REF=main
#   VPS_MAX_BYTES_PER_RUN=524288             # batas byte mentah per run untuk cmd/--get (512 KiB)
#   VPS_PUT_CHUNK_BYTES=36000                # ukuran chunk upload per run (~48 KB base64)
#   VPS_RETRIES=2                            # jumlah retry otomatis per chunk
#   VPS_POLL_TIMEOUT=300                     # timeout tunggu run selesai (detik)
set -euo pipefail

REPO="${VPS_REPO:-justFishLab/footySim}"
WORKFLOW="${VPS_WORKFLOW:-egress-test.yml}"
REF="${VPS_REF:-main}"
MAX_BYTES="${VPS_MAX_BYTES_PER_RUN:-524288}"
PUT_CHUNK="${VPS_PUT_CHUNK_BYTES:-36000}"
RETRIES="${VPS_RETRIES:-2}"
POLL_TIMEOUT="${VPS_POLL_TIMEOUT:-300}"

usage() {
  cat >&2 <<'EOF'
Pemakaian:
  ./tools/vps.sh '<cmd>'
  ./tools/vps.sh --file <script.sh>
  ./tools/vps.sh --get <remote_path> [local_path|-]
  ./tools/vps.sh --put <local_path> <remote_path>
  ./tools/vps.sh --probe
EOF
}

if [ $# -eq 0 ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  exit $([ $# -eq 0 ] && echo 1 || echo 0)
fi

export VPS_REPO="$REPO"
export VPS_WORKFLOW="$WORKFLOW"
export VPS_REF="$REF"
export VPS_MAX_BYTES_PER_RUN="$MAX_BYTES"
export VPS_PUT_CHUNK_BYTES="$PUT_CHUNK"
export VPS_RETRIES="$RETRIES"
export VPS_POLL_TIMEOUT="$POLL_TIMEOUT"

exec python3 - "$@" <<'PY'
import base64
import hashlib
import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time

REPO = os.environ["VPS_REPO"]
WORKFLOW = os.environ["VPS_WORKFLOW"]
REF = os.environ["VPS_REF"]
MAX_BYTES = int(os.environ["VPS_MAX_BYTES_PER_RUN"])
PUT_CHUNK = int(os.environ["VPS_PUT_CHUNK_BYTES"])
RETRIES = int(os.environ["VPS_RETRIES"])
POLL_TIMEOUT = int(os.environ["VPS_POLL_TIMEOUT"])


def log(msg: str) -> None:
    sys.stderr.write(msg + "\n")
    sys.stderr.flush()


def die(msg: str, code: int = 1) -> None:
    log(f"ERR: {msg}")
    sys.exit(code)


def run_gh(args: list[str], check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        ["gh"] + args,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if check and proc.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])} gagal (rc={proc.returncode}): {proc.stderr.strip()}")
    return proc


def gh_api_json(endpoint: str):
    proc = run_gh(["api", endpoint])
    return json.loads(proc.stdout)


def list_all_annotations(check_run_id: int | str) -> list[dict]:
    anns: list[dict] = []
    page = 1
    while True:
        sep = "&" if "?" in str(check_run_id) else "?"
        batch = gh_api_json(
            f"repos/{REPO}/check-runs/{check_run_id}/annotations{sep}per_page=50&page={page}"
        )
        if not batch:
            break
        anns.extend(batch)
        if len(batch) < 50:
            break
        page += 1
    return anns


def make_req_id() -> str:
    return f"{time.strftime('%Y%m%d%H%M%S', time.gmtime())}-{secrets.token_hex(3)}"


def dispatch_and_wait(fields: dict[str, str], req_id: str) -> tuple[int, int, str]:
    cmd = ["workflow", "run", WORKFLOW, "--repo", REPO, "--ref", REF]
    for k, v in fields.items():
        cmd.extend(["-f", f"{k}={v}"])
    run_gh(cmd)

    tag = f"[{req_id}]"
    run_id = None
    deadline_find = time.monotonic() + 60

    while time.monotonic() < deadline_find:
        time.sleep(2.5)
        proc = run_gh([
            "run", "list",
            "--repo", REPO,
            "--workflow", WORKFLOW,
            "--limit", "15",
            "--json", "databaseId,displayTitle,event,createdAt",
        ])
        runs = json.loads(proc.stdout)
        for r in runs:
            if r.get("event") != "workflow_dispatch":
                continue
            if tag in (r.get("displayTitle") or ""):
                run_id = int(r["databaseId"])
                break
        if run_id is not None:
            break

    # Fallback jika menargetkan workflow lama yang belum memakai run-name [req_id]
    if run_id is None:
        proc = run_gh([
            "run", "list",
            "--repo", REPO,
            "--workflow", WORKFLOW,
            "--limit", "5",
            "--json", "databaseId,event",
        ])
        for r in json.loads(proc.stdout):
            if r.get("event") == "workflow_dispatch":
                run_id = int(r["databaseId"])
                break

    if run_id is None:
        raise RuntimeError(f"tidak menemukan run untuk req_id={req_id} (pastikan workflow ada di ref {REF})")

    log(f"→ run {run_id} ({tag})")

    deadline_wait = time.monotonic() + POLL_TIMEOUT
    conclusion = ""
    consecutive_api_errs = 0
    while time.monotonic() < deadline_wait:
        try:
            info = gh_api_json(f"repos/{REPO}/actions/runs/{run_id}")
            consecutive_api_errs = 0
        except RuntimeError as exc:
            # Eventual consistency: run baru kadang mengembalikan 404 sesaat setelah muncul di run list
            consecutive_api_errs += 1
            if consecutive_api_errs >= 6:
                raise exc
            time.sleep(2)
            continue
        status = info.get("status", "")
        if status == "completed":
            conclusion = info.get("conclusion") or ""
            break
        time.sleep(3)
    else:
        raise RuntimeError(f"timeout menunggu run {run_id} (> {POLL_TIMEOUT}s)")

    jobs = []
    for _ in range(5):
        jobs = gh_api_json(f"repos/{REPO}/actions/runs/{run_id}/jobs").get("jobs", [])
        if jobs:
            break
        time.sleep(1.5)
    if not jobs:
        raise RuntimeError(f"tidak ada job pada run {run_id}")
    job = jobs[0]
    job_id = int(job["id"])
    job_conclusion = job.get("conclusion") or conclusion
    if job_conclusion == "skipped":
        raise RuntimeError(
            f"job {job_id} di-skip (cek guard github.actor == 'justFishLab'). "
            f"URL: https://github.com/{REPO}/actions/runs/{run_id}"
        )
    return run_id, job_id, job_conclusion


def parse_kv_message(msg: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in msg.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v
    return out


def fetch_result(run_id: int, job_id: int, expect_req_id: str) -> tuple[dict, bytes, bytes]:
    # Eventual consistency: annotation ::notice:: kadang baru terindeks 1–4 detik setelah job completed
    anns: list[dict] = []
    meta_ann = None
    legacy = None
    for attempt in range(7):
        anns = list_all_annotations(job_id)
        meta_ann = next((a for a in anns if a.get("title") == "VPSMeta"), None)
        legacy = next((a for a in anns if a.get("title") == "VPSCommand"), None)
        if meta_ann is not None or legacy is not None:
            break
        if attempt < 6:
            time.sleep(2)

    if meta_ann is not None:
        meta = parse_kv_message(meta_ann["message"])
        got_id = meta.get("req_id", "")
        if expect_req_id and got_id and got_id != expect_req_id:
            raise RuntimeError(f"req_id tidak cocok: expected={expect_req_id}, got={got_id}")

        stderr_b = b""
        if meta.get("b64_stderr"):
            stderr_b = base64.b64decode(meta["b64_stderr"])

        channel = meta.get("channel", "inline")
        expected_chunks = int(meta.get("chunks", "0") or "0")

        if channel == "inline":
            b64_full = meta.get("b64_inline", "")
        elif channel == "check-run-api":
            cid = meta.get("check_run_id", "")
            if not cid:
                raise RuntimeError("channel=check-run-api tetapi check_run_id kosong")
            chunk_anns: list[dict] = []
            for attempt in range(5):
                chunk_anns = [
                    a for a in list_all_annotations(cid)
                    if (a.get("title") or "").startswith("VPSChunk-")
                ]
                if len(chunk_anns) == expected_chunks:
                    break
                if attempt < 4:
                    time.sleep(1.5)
            chunk_anns.sort(key=lambda a: int(a["title"].split("-", 1)[1]))
            if len(chunk_anns) != expected_chunks:
                raise RuntimeError(
                    f"jumlah chunk tidak cocok di check-run {cid}: got={len(chunk_anns)}, expected={expected_chunks}"
                )
            b64_full = "".join(a["message"] for a in chunk_anns)
        elif channel == "notice":
            chunk_anns = [
                a for a in anns
                if (a.get("title") or "").startswith("VPSChunk-")
            ]
            chunk_anns.sort(key=lambda a: int(a["title"].split("-", 1)[1]))
            if len(chunk_anns) != expected_chunks:
                raise RuntimeError(
                    f"jumlah chunk ::notice:: tidak cocok: got={len(chunk_anns)}, expected={expected_chunks}"
                )
            b64_full = "".join(a["message"] for a in chunk_anns)
        else:
            raise RuntimeError(f"channel tidak dikenal: {channel!r}")

        payload = base64.b64decode(b64_full) if b64_full else b""
        expected_size = int(meta.get("part_size", "0") or "0")
        expected_sha = meta.get("part_sha256", "")
        actual_sha = hashlib.sha256(payload).hexdigest()

        if len(payload) != expected_size:
            raise RuntimeError(
                f"ukuran part tidak cocok pada run {run_id}: got={len(payload)}, expected={expected_size}"
            )
        if expected_sha and actual_sha != expected_sha:
            raise RuntimeError(
                f"SHA-256 part tidak cocok pada run {run_id}: got={actual_sha[:12]}, expected={expected_sha[:12]}"
            )
        return meta, payload, stderr_b

    # Kompatibilitas mundur: workflow lama (VPSCommand, terpotong 4096 char)
    if legacy is not None:
        log("! PERINGATAN: ref target memakai format VPSCommand lama (batas 4096 char tanpa chunking).")
        kv = parse_kv_message(legacy["message"])
        raw_out = kv.get("b64_stdout", "")
        raw_err = kv.get("b64_stderr", "")
        pad_out = raw_out + "=" * ((4 - len(raw_out) % 4) % 4)
        pad_err = raw_err + "=" * ((4 - len(raw_err) % 4) % 4)
        payload = base64.b64decode(pad_out) if raw_out else b""
        stderr_b = base64.b64decode(pad_err) if raw_err else b""
        meta = {
            "v": "1",
            "rc": kv.get("rc", "1"),
            "channel": "legacy",
            "part_size": str(len(payload)),
            "total_size": str(len(payload)),
            "truncated": "1" if len(legacy["message"]) >= 4096 else "0",
            "chunks": "1" if payload else "0",
        }
        return meta, payload, stderr_b

    raise RuntimeError(
        f"tidak ada annotation VPSMeta/VPSCommand pada run {run_id}. "
        f"URL: https://github.com/{REPO}/actions/runs/{run_id}"
    )


def call_with_retry(fields: dict[str, str], label: str) -> tuple[dict, bytes, bytes]:
    last_err = None
    for attempt in range(1, RETRIES + 2):
        req_id = make_req_id()
        f = dict(fields)
        f["req_id"] = req_id
        try:
            log(f"→ dispatch {label} ke {REPO} ({WORKFLOW} @ {REF})" + (f" [retry {attempt-1}]" if attempt > 1 else ""))
            run_id, job_id, _ = dispatch_and_wait(f, req_id)
            return fetch_result(run_id, job_id, req_id)
        except Exception as exc:
            last_err = exc
            if attempt <= RETRIES:
                log(f"! gagal ({exc}), mengulang...")
                time.sleep(3)
    raise RuntimeError(str(last_err))


def print_stderr(stderr_b: bytes) -> None:
    if stderr_b:
        for line in stderr_b.decode("utf-8", "replace").splitlines():
            log(f"! {line}")


def do_cmd(command: str) -> int:
    if not command:
        die("perintah kosong")
    if len(command) > 60000:
        die(f"perintah terlalu panjang ({len(command)} chars > 60000); gunakan --file")
    meta, payload, stderr_b = call_with_retry(
        {"mode": "cmd", "command": command, "length": str(MAX_BYTES)},
        "cmd",
    )
    if payload:
        sys.stdout.buffer.write(payload)
        sys.stdout.buffer.flush()
    print_stderr(stderr_b)
    rc = int(meta.get("rc", "1"))
    if meta.get("truncated") == "1":
        log(
            f"! PERINGATAN: output terpotong pada {meta.get('part_size')} byte "
            f"(naikkan VPS_MAX_BYTES_PER_RUN atau tulis ke file lalu tarik dengan --get)."
        )
    log(
        f"--- exit={rc} channel={meta.get('channel')} "
        f"bytes={meta.get('part_size')} chunks={meta.get('chunks')} ---"
    )
    return rc


def do_get(remote_path: str, local_path: str | None) -> int:
    if not remote_path:
        die("butuh remote_path")
    to_stdout = local_path is None or local_path == "-"

    tmp_fd, tmp_path = tempfile.mkstemp(prefix="vps_get_")
    try:
        offset = 0
        total_size = None
        file_sha = ""
        part_num = 0
        total_chunks = 0

        with os.fdopen(tmp_fd, "wb") as out_f:
            while True:
                part_num += 1
                meta, payload, stderr_b = call_with_retry(
                    {
                        "mode": "get",
                        "remote_path": remote_path,
                        "offset": str(offset),
                        "length": str(MAX_BYTES),
                    },
                    f"get part {part_num} (off={offset})",
                )
                print_stderr(stderr_b)
                rc = int(meta.get("rc", "1"))
                if rc != 0:
                    log(f"--- exit={rc} ---")
                    return rc
                if meta.get("v") == "1":
                    die(
                        "workflow pada ref target masih versi lama (VPSCommand). "
                        "Arahkan VPS_REF ke branch dengan chunking atau merge PR lebih dulu."
                    )

                cur_total = int(meta["total_size"])
                cur_sha = meta["file_sha256"]
                if total_size is None:
                    total_size = cur_total
                    file_sha = cur_sha
                elif cur_total != total_size or cur_sha != file_sha:
                    die(
                        f"file remote berubah saat transfer berlangsung "
                        f"(size {total_size}->{cur_total}, sha {file_sha[:12]}->{cur_sha[:12]})"
                    )

                out_f.write(payload)
                offset += len(payload)
                total_chunks += int(meta.get("chunks", "0") or "0")
                pct = 100.0 if total_size == 0 else (offset * 100.0 / total_size)
                log(
                    f"  part {part_num}: +{len(payload)} B "
                    f"({offset}/{total_size} B, {pct:.1f}%) "
                    f"via {meta.get('channel')} ({meta.get('chunks')} chunk)"
                )

                if offset >= total_size:
                    break
                if len(payload) == 0:
                    die(f"transfer macet di offset {offset}/{total_size}")

        # Verifikasi ukuran & SHA-256 penuh
        h = hashlib.sha256()
        actual_size = 0
        with open(tmp_path, "rb") as f:
            while True:
                buf = f.read(65536)
                if not buf:
                    break
                actual_size += len(buf)
                h.update(buf)
        actual_sha = h.hexdigest()

        if actual_size != total_size:
            die(f"ukuran akhir tidak cocok: got={actual_size}, expected={total_size}")
        if file_sha and actual_sha != file_sha:
            die(f"SHA-256 akhir tidak cocok: got={actual_sha}, expected={file_sha}")

        if to_stdout:
            with open(tmp_path, "rb") as f:
                shutil.copyfileobj(f, sys.stdout.buffer)
            sys.stdout.buffer.flush()
            dest_label = "stdout"
        else:
            parent = os.path.dirname(os.path.abspath(local_path))
            if parent:
                os.makedirs(parent, exist_ok=True)
            shutil.move(tmp_path, local_path)
            tmp_path = ""
            dest_label = local_path

        log(
            f"--- OK get {remote_path} -> {dest_label} "
            f"({actual_size} B, {part_num} run, {total_chunks} chunk, sha256={actual_sha[:16]}) ---"
        )
        return 0
    finally:
        if tmp_path and os.path.exists(tmp_path):
            os.unlink(tmp_path)


def do_put(local_path: str, remote_path: str) -> int:
    if not os.path.isfile(local_path):
        die(f"file lokal tidak ada: {local_path}")
    if not remote_path:
        die("butuh remote_path")

    # Pastikan base64 tiap chunk aman di bawah limit 65535 char workflow_dispatch
    chunk_size = max(1024, min(PUT_CHUNK, 42000))
    total_size = os.path.getsize(local_path)
    h = hashlib.sha256()
    with open(local_path, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    local_sha = h.hexdigest()

    b64_dest = base64.b64encode(remote_path.encode("utf-8")).decode("ascii")
    tmp_remote_id = secrets.token_hex(4)

    # Kasus 1 chunk (termasuk file 0 byte)
    if total_size <= chunk_size:
        with open(local_path, "rb") as f:
            b64_data = base64.b64encode(f.read()).decode("ascii")
        cmd = (
            f"set -e; "
            f"D=$(printf '%s' '{b64_dest}' | base64 -d); "
            f"T=\"${{D}}.part.{tmp_remote_id}\"; "
            f"trap 'rm -f \"$T\"' ERR; "
            f"printf '%s' '{b64_data}' | base64 -d > \"$T\"; "
            f"H=$(sha256sum \"$T\" | awk '{{print $1}}'); "
            f"[ \"$H\" = '{local_sha}' ] || {{ echo \"ERR: sha256 mismatch $H != {local_sha}\" >&2; rm -f \"$T\"; exit 5; }}; "
            f"mv -f \"$T\" \"$D\"; "
            f"stat -c '%s %n' \"$D\""
        )
        meta, payload, stderr_b = call_with_retry(
            {"mode": "cmd", "command": cmd, "length": "8192"},
            f"put 1/1 ({total_size} B)",
        )
        print_stderr(stderr_b)
        rc = int(meta.get("rc", "1"))
        if rc != 0:
            if payload:
                log(payload.decode("utf-8", "replace").strip())
            return rc
        log(f"--- OK put {local_path} -> {remote_path} ({total_size} B, 1 run, sha256={local_sha[:16]}) ---")
        return 0

    total_parts = (total_size + chunk_size - 1) // chunk_size
    sent = 0
    with open(local_path, "rb") as f:
        for idx in range(total_parts):
            raw = f.read(chunk_size)
            b64_data = base64.b64encode(raw).decode("ascii")
            is_last = idx == total_parts - 1
            if is_last:
                tail = (
                    f"H=$(sha256sum \"$T\" | awk '{{print $1}}'); "
                    f"[ \"$H\" = '{local_sha}' ] || {{ echo \"ERR: sha256 mismatch $H != {local_sha}\" >&2; rm -f \"$T\"; exit 5; }}; "
                    f"mv -f \"$T\" \"$D\"; "
                    f"stat -c '%s %n' \"$D\""
                )
            else:
                tail = "stat -c '%s' \"$T\""

            cmd = (
                f"set -e; "
                f"D=$(printf '%s' '{b64_dest}' | base64 -d); "
                f"T=\"${{D}}.part.{tmp_remote_id}\"; "
                f"if [ {idx} -eq 0 ]; then : > \"$T\"; else "
                f"[ -f \"$T\" ] || {{ echo 'ERR: file part hilang' >&2; exit 4; }}; "
                f"truncate -s {sent} \"$T\"; fi; "
                f"printf '%s' '{b64_data}' | base64 -d >> \"$T\"; "
                f"{tail}"
            )
            meta, payload, stderr_b = call_with_retry(
                {"mode": "cmd", "command": cmd, "length": "8192"},
                f"put {idx+1}/{total_parts} (+{len(raw)} B)",
            )
            print_stderr(stderr_b)
            rc = int(meta.get("rc", "1"))
            if rc != 0:
                if payload:
                    log(payload.decode("utf-8", "replace").strip())
                die(f"put gagal pada part {idx+1}/{total_parts} (rc={rc})", rc)
            sent += len(raw)
            log(f"  part {idx+1}/{total_parts}: {sent}/{total_size} B ({sent*100.0/total_size:.1f}%)")

    log(f"--- OK put {local_path} -> {remote_path} ({total_size} B, {total_parts} run, sha256={local_sha[:16]}) ---")
    return 0


def do_file(script_path: str) -> int:
    if not os.path.isfile(script_path):
        die(f"file tidak ada: {script_path}")
    size = os.path.getsize(script_path)
    tag = secrets.token_hex(4)
    remote_tmp = f"/tmp/_vps_task_{tag}.sh"

    if size <= min(PUT_CHUNK, 42000):
        with open(script_path, "rb") as f:
            b64 = base64.b64encode(f.read()).decode("ascii")
        cmd = (
            f"printf '%s' '{b64}' | base64 -d > '{remote_tmp}' && "
            f"bash '{remote_tmp}'; rc=$?; rm -f '{remote_tmp}'; exit $rc"
        )
        return do_cmd(cmd)

    rc = do_put(script_path, remote_tmp)
    if rc != 0:
        return rc
    return do_cmd(f"bash '{remote_tmp}'; rc=$?; rm -f '{remote_tmp}'; exit $rc")


def do_probe() -> int:
    req_id = make_req_id()
    log(f"→ dispatch probe ke {REPO} ({WORKFLOW} @ {REF})")
    run_id, job_id, _ = dispatch_and_wait({"probe": "true", "req_id": req_id}, req_id)
    anns = list_all_annotations(job_id)
    res = next((a for a in anns if a.get("title") == "EgressResult"), None)
    if not res:
        die(f"tidak ada annotation EgressResult pada run {run_id}")
    print(res["message"].strip())
    return 0


def main() -> int:
    args = sys.argv[1:]
    flag = args[0]
    if flag == "--get":
        if len(args) < 2:
            die("pemakaian: vps.sh --get <remote_path> [local_path|-]")
        return do_get(args[1], args[2] if len(args) >= 3 else None)
    if flag == "--put":
        if len(args) < 3:
            die("pemakaian: vps.sh --put <local_path> <remote_path>")
        return do_put(args[1], args[2])
    if flag == "--file":
        if len(args) < 2:
            die("pemakaian: vps.sh --file <script.sh>")
        return do_file(args[1])
    if flag == "--probe":
        return do_probe()
    return do_cmd(flag)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        die(str(exc), 1)
PY
