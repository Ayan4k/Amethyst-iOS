#!/usr/bin/env python3
"""Generate an AltStore/SideStore source for Amethyst releases.

AltStore needs a source.json with every version listed explicitly, so the file
has to be regenerated whenever a release is published:

    python3 scripts/generate-altstore-source.py

It reads the public GitHub API (no token needed) and writes
docs/altstore-source.json, which is served straight from the repository.
"""
import json
import os
import urllib.request

OWNER = "Ayan4k"
REPO = "Amethyst-iOS"
BUNDLE_ID = "org.angelauramc.amethyst"
MIN_IOS = "14.0"
ICON = ("https://raw.githubusercontent.com/%s/%s/main/"
        "Natives/Assets.xcassets/AppIcon-Light.appiconset/1024x1024.png" % (OWNER, REPO))
OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                   "docs", "altstore-source.json")


def api(path):
    request = urllib.request.Request(
        "https://api.github.com/repos/%s/%s%s" % (OWNER, REPO, path),
        headers={"Accept": "application/vnd.github+json", "User-Agent": "amethyst-source"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def versions():
    entries = []
    for release in api("/releases?per_page=30"):
        if release.get("draft"):
            continue
        ipa = None
        for asset in release.get("assets", []):
            name = asset["name"].lower()
            # The sideload IPA only; the trollstore .tipa is a different install path.
            if name.endswith(".ipa") and "trollstore" not in name:
                ipa = asset
                break
        if not ipa:
            continue
        notes = release.get("body") or ""
        entries.append({
            "version": release["tag_name"].lstrip("v"),
            "date": release["published_at"],
            "downloadURL": ipa["browser_download_url"],
            "size": ipa["size"],
            "minOSVersion": MIN_IOS,
            "localizedDescription": notes[:4000] or "Amethyst build %s" % release["tag_name"],
        })
    return entries


def main():
    app_versions = versions()
    if not app_versions:
        raise SystemExit("no releases with a sideload IPA found")
    source = {
        "name": "Amethyst (Ayan4k)",
        "subtitle": "Minecraft Java on iPhone and iPad",
        "description": (
            "The Ayan4k build of Amethyst: Minecraft Java Edition on iOS with "
            "built-in StikJIT, Zink and gl4es renderers, Fabric and Forge "
            "instances, and the Distant Horizons compatibility layer.\n\n"
            "Requires a JIT enabler (SideStore, LiveContainer or StikDebug) and "
            "iOS 17.4 or later for the built-in JIT."
        ),
        "iconURL": ICON,
        "headerURL": ICON,
        "website": "https://github.com/%s/%s" % (OWNER, REPO),
        "tintColor": "#5CA399",
        "featuredApps": [BUNDLE_ID],
        "apps": [{
            "name": "Amethyst",
            "bundleIdentifier": BUNDLE_ID,
            "developerName": "Ayan4k",
            "subtitle": "Minecraft Java on iOS",
            "localizedDescription": (
                "Minecraft Java Edition on iOS. Bring your own account and a "
                "JIT enabler; instances, mods, resource packs and shaders are "
                "managed inside the app."
            ),
            "iconURL": ICON,
            "tintColor": "#5CA399",
            "category": "utilities",
            "versions": app_versions,
        }],
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as handle:
        json.dump(source, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    print("wrote %s with %d versions" % (OUT, len(app_versions)))


if __name__ == "__main__":
    main()
