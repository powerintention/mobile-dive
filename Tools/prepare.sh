#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
d="$repo/build/TestFlight"
src="$d/src"
vendor="$repo/iOS/Vendor"
bash Tools/prepare-media.sh
mkdir -p "$src" "$d/engine"
rsync -a --delete iOS/App/ "$src/App/"
rsync -a --delete iOS/Route/ "$src/Route/"
rsync -a --delete iOS/Controls/ "$src/Controls/"
rsync -a --delete --exclude .build --exclude .swiftpm iOS/Voice/ "$src/Voice/"
cp iOS/{project.yml,Flight.entitlements} "$src/"
ln -sfn "$repo/build/SDK/WebRTC.xcframework" "$src/WebRTC.xcframework"
ln -sfn "$repo/build/SDK/llama.xcframework" "$src/llama.xcframework"
rsync -a --delete "$vendor/" "$d/engine/"
cd "$d/engine/RoamRun/RoamRunDevice"
sed -i '' '/^\[dependencies\]$/a\
ictl-ax = { path = "../../Context" }\
sha2 = "0.10"
' Cargo.toml
sed -i '' '/^idevice = { version/s/features = \[/features = ["cryptexd", "mobile_image_mounter", /' Cargo.toml
cp "$vendor/Context/DiveFlight.lock" Cargo.lock
cp "$repo/iOS/Native/Context.rs" "$repo/iOS/Native/Names.rs" "$repo/iOS/Native/Screen.rs" src/
cp "$repo/iOS/Native/Context.h" "$src/App/"
printf '\n#[path="Names.rs"] mod flight_names;\n#[path="Context.rs"] mod flight_context;\n#[path="Screen.rs"] mod flight_screen;\n' >>src/lib.rs
cp "$repo/iOS/Native/Pair.rs" src/Pair.rs
printf '\n#[path="Pair.rs"] mod flight_pair;\n' >>src/lib.rs
cp "$repo/iOS/Native/Pair.h" "$src/App/"
cp "$repo/iOS/Native/Image.rs" src/Image.rs
printf '\n#[path="Image.rs"] mod flight_image;\n' >>src/lib.rs
cp "$repo/iOS/Native/Image.h" "$src/App/"
cp "$repo/iOS/Native/Reach.rs" src/Reach.rs
printf '\n#[path="Reach.rs"] mod flight_reach;\n' >>src/lib.rs
cp "$repo/iOS/Native/Reach.h" "$src/App/"
if [[ "${FLIGHT_FETCH_LOCKED:-0}" == 1 ]]; then
    # Fetch every locked crate, including host-only x86_64 deps (cpufeatures 0.3.1)
    # that `cargo fetch --target aarch64-apple-ios` skips on Intel macOS.
    cargo fetch --locked
fi
IPHONEOS_DEPLOYMENT_TARGET=27.0 CARGO_TARGET_DIR="$d/runtime" cargo build --locked --offline --release --target aarch64-apple-ios >"$d/flight-core.log" 2>&1 || { tail -22 "$d/flight-core.log";exit 1; }
cp "$d/runtime/aarch64-apple-ios/release/libroamrun_device.a" "$src/"
cd "$src"; xcodegen generate >/dev/null
