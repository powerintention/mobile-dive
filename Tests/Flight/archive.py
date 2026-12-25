"""Local inspection only. Never log device IDs, profile bytes or signing identities."""
import json, plistlib, subprocess, sys
from pathlib import Path

args = [a for a in sys.argv[1:] if not a.startswith("--")]
unsigned = "--unsigned" in sys.argv[1:]
archive = Path(args[0])
apps = list((archive / "Products/Applications").glob("*.app"))
assert len(apps) == 1 and apps[0].name == "MobileDive.app", f"Expected MobileDive.app, got {apps}"
root = apps[0]
assert not list(root.rglob("*.xctest")) and not list(root.rglob("*.dmg"))
assert not list(root.rglob("*.app")) and not list(root.rglob("*.mobiledevicepairing"))
assert not [p for p in root.rglob("*") if "luxtts" in p.name.lower()], "GPL word list"

appexes = list(root.rglob("*.appex"))
root_info = plistlib.loads((root / "Info.plist").read_bytes())
bundle = root_info["CFBundleIdentifier"]
sideload = bundle == "io.github.powerintention.mobiledive"

def run(*cmd):
    return subprocess.check_output(cmd, stderr=subprocess.DEVNULL)

if sideload or unsigned:
    assert appexes == [], f"Sideload build must not embed extensions, found: {appexes}"
    assert not (root / "PlugIns/MobileDiveRoute.appex").exists()
    assert not (root / "PlugIns/DiveControls.appex").exists()
    assert root_info.get("CFBundleShortVersionString"), "Missing CFBundleShortVersionString"
    assert root_info.get("CFBundleVersion"), "Missing CFBundleVersion"
    assert root_info.get("MinimumOSVersion"), "Missing MinimumOSVersion"
    assert root_info.get("UIDeviceFamily") in ([1], [1, 2]), f"Unexpected UIDeviceFamily: {root_info.get('UIDeviceFamily')}"
    assert "NSCameraUsageDescription" in root_info
    assert root_info.get("NSMicrophoneUsageDescription")
    assert set(root_info["UIBackgroundModes"]) == {"audio", "screen-capture"}
    assert set(root_info["NSBonjourServices"]) == {"_remotepairing-pairable-host._tcp", "_remotepairing._tcp"}
    assert root_info["BGTaskSchedulerPermittedIdentifiers"] == [bundle + ".pairing.*"]
    assert not any(
        path.name in ("BuildManifest.plist", "Image.dmg", "DeveloperImage")
        or path.suffix in (".trustcache", ".cryptex_info", ".root_hash")
        for path in root.rglob("*")
    )
    exe_path = root / root_info["CFBundleExecutable"]
    assert exe_path.is_file(), f"Missing executable {exe_path}"
    exe = exe_path.read_bytes()
    assert b"https://gs.apple.com/TSS/controller?action=2" in exe
    assert b"raw.githubusercontent.com/doronz88/DeveloperDiskImage/" in exe
    assert b"--test-missing" not in exe and b"--test-signed-in" not in exe
    assert b"selfcheck.json" not in exe and b"Troubleshooting.md" in exe
    assert b"local-probe.json" not in exe and b"flight-live.json" in exe
    libs = run("otool", "-L", exe_path)
    for library in [b"XCTest", b"XCUIAutomation"]:
        assert library not in libs, library
    for library in [b"WebRTC.framework", b"ScreenCaptureKit.framework"]:
        assert library in libs, library
    # Check entitlements if present; must NEVER include packet-tunnel-provider
    try:
        raw_ent = run("codesign", "-d", "--entitlements", "-", "--xml", root)
        if raw_ent.strip():
            ent = plistlib.loads(raw_ent)
            assert "com.apple.developer.networking.networkextension" not in ent
    except subprocess.CalledProcessError:
        if not unsigned:
            raise
    result = {
        "products": [
            {
                "product": root.name,
                "bundleIdentifier": bundle,
                "version": root_info["CFBundleShortVersionString"],
                "build": root_info["CFBundleVersion"],
                "minOSVersion": root_info["MinimumOSVersion"],
                "deviceFamily": root_info["UIDeviceFamily"],
                "extensions": [],
                "signature": "unsigned" if unsigned else "valid",
                "role": "voice and control (external VPN sideload)",
            }
        ],
        "testBundleCount": 0,
        "XCTest": False,
        "mic": True,
        "screenCapture": True,
        "mediaUpload": True,
    }
    print(json.dumps(result, indent=2))
    sys.exit(0)

# Original signed upstream verification
route = root / "PlugIns/MobileDiveRoute.appex"
widget = root / "PlugIns/DiveControls.appex"
assert set(appexes) == {route, widget}
group = root_info.get("DiveControlGroup")

def verify(b, identifier):
    run("codesign", "--verify", "--deep", "--strict", b)
    i = plistlib.loads((b / "Info.plist").read_bytes())
    assert i["CFBundleIdentifier"] == identifier
    assert ("NSCameraUsageDescription" in i) == (b == root)
    if int(i["CFBundleVersion"]) >= 6:
        assert i["UIDeviceFamily"] == [1]
    live = b == root and int(i["CFBundleVersion"]) >= 3
    ent = plistlib.loads(run("codesign", "-d", "--entitlements", "-", "--xml", b))
    vpn = "com.apple.developer.networking.networkextension"
    if b == widget:
        assert vpn not in ent
    else:
        assert ent.get(vpn) == ["packet-tunnel-provider"]
    profile = plistlib.loads(run("security", "cms", "-D", "-i", b / "embedded.mobileprovision"))
    role = {root: "voice and control" if live else "visible target", route: "local route", widget: "Control Center"}
    return dict(
        product=b.name,
        build=i["CFBundleVersion"],
        version=i["CFBundleShortVersionString"],
        developerProfile=bool(profile["Entitlements"].get("get-task-allow")),
        signature="valid",
        role=role[b],
    )

data = [verify(root, bundle), verify(route, bundle + ".route"), verify(widget, bundle + ".Controls")]
assert all(p["build"] == data[0]["build"] and p["version"] == data[0]["version"] for p in data)
live = int(data[0]["build"]) >= 3
print(json.dumps({"products": data, "testBundleCount": 0, "XCTest": False, "mic": live, "screenCapture": live, "mediaUpload": live}, indent=2))
