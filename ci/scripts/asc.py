"""App Store Connect chores for the Nora Glasses build. Uses the JWT and request helpers of ios_signing.py (same folder).

app:     registers the App ID (the bundle id) in the developer account when it is missing, then checks that the
         App Store Connect app exists. The build's key is App Manager level: it can register the App ID but not
         create the app, so a missing app stops the run with the steps to do by hand (README.md).
         With BUILD_ONLY=yes a missing app is only a warning: the archive can still prove that the app compiles.
testers: keeps the internal TestFlight group "Me" with TESTER_EMAIL in it and access to every build, so each upload
         reaches that phone without a visit to App Store Connect. Safe to re-run.

Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, BUNDLE_ID, APP_NAME, TESTER_EMAIL (testers), BUILD_ONLY (app).
"""
import os
import sys

from ios_signing import call


def find_app(bundle):
    apps = call("GET", f"/apps?filter[bundleId]={bundle}")["data"]
    return next((a for a in apps if a["attributes"]["bundleId"] == bundle), None)


def app():
    bundle = os.environ["BUNDLE_ID"]
    name = os.environ.get("APP_NAME", bundle)
    ids = call("GET", f"/bundleIds?filter[identifier]={bundle}&limit=200")["data"]
    if any(b["attributes"]["identifier"] == bundle for b in ids):
        print(f"App ID {bundle} is registered")
    else:
        call("POST", "/bundleIds", {"data": {"type": "bundleIds",
            "attributes": {"identifier": bundle, "name": name, "platform": "IOS"}}})
        print(f"Registered App ID {bundle} ({name})")
    found = find_app(bundle)
    if found:
        print(f"App Store Connect app: {found['attributes']['name']} ({found['id']})")
        return
    steps = (f"Create it by hand in App Store Connect: Apps > + > New App, iOS, name {name}, "
             f"bundle ID {bundle}, SKU noraglasses. Then push again.")
    if os.environ.get("BUILD_ONLY") == "yes":
        print(f"::warning::No App Store Connect app for {bundle} yet. {steps}")
        return
    print(f"::error::No App Store Connect app for {bundle}. {steps}")
    sys.exit(1)


def testers():
    bundle, email = os.environ["BUNDLE_ID"], os.environ["TESTER_EMAIL"].strip()
    found = find_app(bundle)
    if not found:
        raise SystemExit(f"No App Store Connect app for {bundle}.")
    app_id = found["id"]
    groups = call("GET", f"/apps/{app_id}/betaGroups?limit=200")["data"]
    group = next((g for g in groups if g["attributes"].get("isInternalGroup") and g["attributes"]["name"] == "Me"), None)
    if group:
        print("Internal group Me exists")
    else:
        group = call("POST", "/betaGroups", {"data": {"type": "betaGroups",
            "attributes": {"name": "Me", "isInternalGroup": True, "hasAccessToAllBuilds": True},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}}}})["data"]
        print("Created internal group Me with access to every build")
    members = call("GET", f"/betaGroups/{group['id']}/betaTesters?limit=200")["data"]
    if any(t["attributes"].get("email", "").lower() == email.lower() for t in members):
        print(f"{email} is in the group")
    else:
        call("POST", "/betaTesters", {"data": {"type": "betaTesters", "attributes": {"email": email},
            "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group["id"]}]}}}})
        print(f"Added {email} to Me; TestFlight mails the invite")
    for b in call("GET", f"/builds?filter[app]={app_id}&sort=-uploadedDate&limit=3")["data"]:
        a = b["attributes"]
        print(f"build {a.get('version')} uploaded {a.get('uploadedDate')} {a.get('processingState')}")


if __name__ == "__main__":
    {"app": app, "testers": testers}[sys.argv[1]]()
