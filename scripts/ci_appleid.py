#!/usr/bin/env python3
"""Signs in with a free Apple ID on a CI runner and prepares Ferry's signing files.

Runs `ferry-appleid` (Packages/AppleAccount) and, when Apple asks for a two-factor code,
waits for the install page to send one: the page starts the "Apple ID code" workflow with the
code encrypted, so it never appears in a public run name in readable form.

Environment:
  APPLE_ID_EMAIL, APPLE_ID_PASSWORD   the Apple ID                         (secrets)
  DEVICE_UDID                          the iPhone to register              (secret)
  FERRY_TRANSFER_KEY                   random key from the install page    (secret)
  BUNDLE_ID                            bundle ID to sign Ferry as; "{team}" becomes the team ID
  ANISETTE_URL                         anisette v3 server (the job runs one locally)
  GITHUB_TOKEN, GITHUB_REPOSITORY, GITHUB_API_URL

Usage: ci_appleid.py path/to/ferry-appleid OUT_DIR
Writes OUT_DIR/appleid.enc (certificate, password, profile; encrypted with the transfer key)
and OUT_DIR/AppleIDSetup.enc (the sign-in state for the app; encrypted with the Apple ID
password, so only someone who knows it can use it).
"""
import datetime
import hashlib
import json
import os
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

CODE_WORKFLOW = "appleid-code.yml"
CODE_PREFIX = "Ferry code "


def log(message):
    print(message, file=sys.stderr, flush=True)


def decrypt_code(transfer_key, nonce, cipher_hex):
    """The page XORs the code with SHA-256(key + nonce). Returns digits or None."""
    try:
        cipher = bytes.fromhex(cipher_hex)
    except ValueError:
        return None
    pad = hashlib.sha256((transfer_key + nonce).encode()).digest()
    if len(cipher) > len(pad):
        return None
    code = bytes(c ^ p for c, p in zip(cipher, pad)).decode("ascii", "replace")
    return code if code.isdigit() else None


def parse_title(title):
    """'Ferry code <nonce>.<hex>' -> (nonce, hex) or None."""
    if not title.startswith(CODE_PREFIX):
        return None
    body = title[len(CODE_PREFIX):].strip()
    nonce, _, cipher = body.partition(".")
    if not nonce or not cipher:
        return None
    return nonce, cipher


def github(path):
    url = os.environ.get("GITHUB_API_URL", "https://api.github.com") + path
    request = urllib.request.Request(url, headers={
        "Authorization": "Bearer " + os.environ["GITHUB_TOKEN"],
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)


def watch_for_codes(code_file, since, stop):
    """Polls for code runs started after `since` and writes each new code to `code_file`."""
    repo = os.environ["GITHUB_REPOSITORY"]
    key = os.environ["FERRY_TRANSFER_KEY"]
    seen = set()
    while not stop.is_set():
        try:
            runs = github(f"/repos/{repo}/actions/workflows/{CODE_WORKFLOW}/runs?per_page=10").get("workflow_runs", [])
            for run in sorted(runs, key=lambda r: r["created_at"]):
                created = datetime.datetime.fromisoformat(run["created_at"].replace("Z", "+00:00"))
                if run["id"] in seen or created < since:
                    continue
                seen.add(run["id"])
                parsed = parse_title(run.get("display_title") or run.get("name") or "")
                code = decrypt_code(key, *parsed) if parsed else None
                if code:
                    with open(code_file, "w") as f:
                        f.write(code)
                    log("Got the code from the install page.")
        except Exception as error:  # network hiccups: keep polling
            log(f"(Still waiting for the code: {error})")
        stop.wait(3)


def openssl_encrypt(data, passphrase_env, out_path):
    subprocess.run(
        ["openssl", "enc", "-aes-256-cbc", "-pbkdf2", "-iter", "200000", "-salt",
         "-pass", "env:" + passphrase_env, "-out", out_path],
        input=data, check=True,
    )


def main():
    tool, out_dir = sys.argv[1], sys.argv[2]
    os.makedirs(out_dir, exist_ok=True)
    work = tempfile.mkdtemp()
    code_file = os.path.join(work, "code")
    p12_password = secrets.token_hex(16)
    udid = os.environ.get("DEVICE_UDID", "").strip()
    bundle_id = os.environ.get("BUNDLE_ID", "").strip() or "com.example.Ferry.{team}"

    request = {
        "email": os.environ["APPLE_ID_EMAIL"].strip(),
        "password": os.environ["APPLE_ID_PASSWORD"],
        "anisette_url": os.environ.get("ANISETTE_URL") or None,
        "storage_dir": os.path.join(work, "state"),
        "devices": [[udid, "iPhone"]] if udid else [],
        "bundles": [{"identifier": bundle_id, "name": "Ferry"}],
        "p12_password": p12_password,
    }

    since = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=30)
    stop = threading.Event()
    watcher = threading.Thread(target=watch_for_codes, args=(code_file, since, stop), daemon=True)
    watcher.start()

    env = dict(os.environ, FERRY_CODE_FILE=code_file, FERRY_CODE_TIMEOUT="600")
    process = subprocess.run([tool], input=json.dumps(request).encode(), capture_output=True, env=env)
    stop.set()
    sys.stderr.write(process.stderr.decode(errors="replace"))

    result = None
    for line in process.stdout.decode(errors="replace").splitlines():
        line = line.strip()
        if line.startswith("{"):
            result = json.loads(line)
    if process.returncode != 0 or not result or "error" in result:
        message = (result or {}).get("error") or "Signing in to Apple failed."
        print(f"::error::{message.splitlines()[0]}")
        sys.exit(1)
    if not result.get("profiles"):
        print("::error::Apple didn't return a profile for Ferry.")
        sys.exit(1)

    # For the macOS job: the same three values the certificate route uses.
    files = {
        "SIGNING_CERTIFICATE_P12": result["p12"],
        "SIGNING_CERTIFICATE_PASSWORD": p12_password,
        "PROVISIONING_PROFILE": result["profiles"][0]["profile"],
        "APP_BUNDLE_ID": result["profiles"][0]["bundle_identifier"],
        "TEAM_ID": result["team_id"],
        "FREE_ACCOUNT": "true" if result.get("free") else "false",
    }
    openssl_encrypt(json.dumps(files).encode(), "FERRY_TRANSFER_KEY", os.path.join(out_dir, "appleid.enc"))

    # For the app: the sign-in state (anisette device and the certificate's private key), so
    # Ferry carries on as the same device: no second 2FA, and the same certificate.
    state_path = os.path.join(request["storage_dir"], "state.json")
    if os.path.exists(state_path):
        with open(state_path, "rb") as f:
            state = f.read()
        bundle = json.dumps({
            "email": request["email"],
            "team_id": result["team_id"],
            "udid": udid,
            "free": bool(result.get("free")),
            "state": json.loads(state.decode()),
        }).encode()
        openssl_encrypt(bundle, "APPLE_ID_PASSWORD", os.path.join(out_dir, "AppleIDSetup.enc"))

    log(f"Signed in. Ferry will be signed as {files['APP_BUNDLE_ID']} (team {result['team_id']}).")


if __name__ == "__main__":
    main()
