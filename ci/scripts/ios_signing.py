"""App Store signing on a CI Mac without Apple's cloud signing (that needs an Admin API key). Previews build.

setup:   make a key + CSR, create an Apple Distribution certificate and an App Store profile
         through the App Store Connect API, install both, and print the names Xcode needs.
cleanup: delete the profile and revoke the certificate made by setup. Builds already uploaded
         to App Store Connect / TestFlight stay valid; Apple re-signs them.

Copied from bizbrain-os/mobile/ci/scripts (build infrastructure, not product code); only this header differs.
The App ID must already be registered: scripts/asc.py app does that in the job before this one. The per-run
certificate and profile are still named "Agentic OS CI"; cleanup removes both at the end of every run.
Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, BUNDLE_ID, RUNNER_TEMP, GITHUB_ENV (setup writes to it).
"""
import base64, json, os, subprocess, sys, time, urllib.error, urllib.request, uuid

import jwt  # PyJWT

API = "https://api.appstoreconnect.apple.com/v1"
TMP = os.environ.get("RUNNER_TEMP", "/tmp")
STATE = os.path.join(TMP, "signing-state.json")


def token():
    key = open(os.environ["ASC_KEY_PATH"]).read()
    now = int(time.time())
    return jwt.encode({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      key, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})


def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")
        raise SystemExit(f"App Store Connect API {method} {path} failed ({e.code}): {detail}")


def sh(*cmd, **kw):
    return subprocess.run(cmd, check=True, capture_output=True, text=True, **kw).stdout


def setup():
    bundle = os.environ["BUNDLE_ID"]
    key, csr = os.path.join(TMP, "dist.key"), os.path.join(TMP, "dist.csr")
    sh("openssl", "genrsa", "-out", key, "2048")
    sh("openssl", "req", "-new", "-key", key, "-out", csr, "-subj", "/CN=Agentic OS CI/C=IN")
    csr_text = "".join(l for l in open(csr).read().splitlines() if "CERTIFICATE REQUEST" not in l)

    cert = call("POST", "/certificates", {"data": {"type": "certificates",
        "attributes": {"certificateType": "DISTRIBUTION", "csrContent": csr_text}}})["data"]
    state = {"certificate": cert["id"]}
    json.dump(state, open(STATE, "w"))
    der = os.path.join(TMP, "dist.cer")
    open(der, "wb").write(base64.b64decode(cert["attributes"]["certificateContent"]))

    # Temporary keychain holding the key and certificate.
    kc, kc_pw, p12_pw = os.path.join(TMP, "ci.keychain-db"), uuid.uuid4().hex, uuid.uuid4().hex
    pem, p12 = os.path.join(TMP, "dist.pem"), os.path.join(TMP, "dist.p12")
    sh("openssl", "x509", "-inform", "DER", "-in", der, "-out", pem)
    sh("openssl", "pkcs12", "-export", "-legacy", "-inkey", key, "-in", pem, "-out", p12, "-passout", f"pass:{p12_pw}")
    sh("security", "create-keychain", "-p", kc_pw, kc)
    sh("security", "set-keychain-settings", "-lut", "21600", kc)
    sh("security", "unlock-keychain", "-p", kc_pw, kc)
    sh("security", "import", p12, "-k", kc, "-P", p12_pw, "-T", "/usr/bin/codesign", "-T", "/usr/bin/security")
    sh("security", "set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-s", "-k", kc_pw, kc)
    existing = [l.strip().strip('"') for l in sh("security", "list-keychains", "-d", "user").splitlines()]
    sh("security", "list-keychains", "-d", "user", "-s", kc, *existing)
    identity = sh("security", "find-identity", "-v", "-p", "codesigning", kc)
    print(identity)

    ids = call("GET", f"/bundleIds?filter[identifier]={bundle}&limit=200")["data"]
    match = [b for b in ids if b["attributes"]["identifier"] == bundle]
    if not match:
        raise SystemExit(f"Bundle ID {bundle} is not registered in the developer account.")
    name = f"Agentic OS CI {int(time.time())}"
    prof = call("POST", "/profiles", {"data": {"type": "profiles",
        "attributes": {"name": name, "profileType": "IOS_APP_STORE"},
        "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": match[0]["id"]}},
                          "certificates": {"data": [{"type": "certificates", "id": cert["id"]}]}}}})["data"]
    state["profile"] = prof["id"]
    json.dump(state, open(STATE, "w"))
    d = os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles")
    os.makedirs(d, exist_ok=True)
    uid = prof["attributes"]["uuid"]
    open(os.path.join(d, f"{uid}.mobileprovision"), "wb").write(base64.b64decode(prof["attributes"]["profileContent"]))

    with open(os.environ["GITHUB_ENV"], "a") as env:
        env.write(f"PROFILE_NAME={name}\nPROFILE_UUID={uid}\n")
    print(f"Signing ready: certificate {cert['id']}, profile '{name}' ({uid})")


def cleanup():
    if not os.path.exists(STATE):
        return
    state = json.load(open(STATE))
    for kind, key in (("profiles", "profile"), ("certificates", "certificate")):
        if state.get(key):
            try:
                call("DELETE", f"/{kind}/{state[key]}")
                print(f"Removed {kind[:-1]} {state[key]}")
            except SystemExit as e:
                print(e)


if __name__ == "__main__":
    {"setup": setup, "cleanup": cleanup}[sys.argv[1]]()
