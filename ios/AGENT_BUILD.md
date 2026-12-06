# Build the iOS port with an AI coding agent

Hand this file to an agent (Claude Code, Codex, Cursor, ...) running in a terminal on the user's Mac, with the repo as the working
directory. Prompt: *"Follow ios/AGENT_BUILD.md to build and install DOOM Eternal Recomp on my iPhone."*

## Rules for the agent
- Run each step, check its output, and stop to ask the user only where marked **ASK**. Do not guess values.
- The user must own DOOM Eternal, **Windows** release from **Steam** (the only release tested on iOS). Never download game files
  or look for them online. Never commit them, nor anything generated from them (`gen*/`, `build/`, `ios/build/`).
- Do not modify `framework/` (a pristine git submodule). Changes for iOS live in `ios/` (and `src/render/` for the renderer).
- Long steps (the Mac build, the iOS libraries, the data copy) take 10-25 minutes or more: run them in the background and wait
  for them to finish.
- If a step fails, read the error, fix the cause (usually a missing tool), and retry. Do not skip steps.
- The phone locks often during long steps. `devicectl` then fails with "Locked" or error 4016/7000: **ASK** the user to unlock it,
  then retry the same command.

## 0. Preconditions (check, do not install blindly)
- Apple Silicon Mac with full **Xcode 26** installed (not only Command Line Tools): `xcodebuild -version`.
  If `xcode-select -p` is not under `/Applications/Xcode.app`, ask the user before running
  `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`.
- Xcode signed in to the user's Apple ID (Settings > Accounts).
- iPhone on iOS 26+ with Developer Mode on, about 8 GB RAM or more, connected by cable, unlocked, about 100 GB free.
- About 20 GB free on the Mac. Homebrew installed (`brew --version`); if missing, tell the user to install it from https://brew.sh.

## 1. Tools
```bash
brew install xcodegen spirv-cross python
git submodule update --init --recursive
xcodebuild -downloadComponent MetalToolchain    # Apple's Metal compiler, needed for the shaders
```

## 2. Game folder
**ASK** the user for the folder of their Steam copy of DOOM Eternal. Check that it contains `DOOMEternalx64vk.exe`,
`oo2core_8_win64.dll`, `bink2w64.dll`, `PartyWin.dll`, `base/` and `virtualtextures/`. Call it `$GAME` below.

## 3. Mac build (10-25 min)
```bash
scripts/build.sh "$GAME"
```
It verifies the files' SHA-256 against the supported release (if it reports a mismatch, tell the user to update the game through
Steam), symlinks them as `orig*.exe/dll`, translates the code into `gen*/`, builds the Mac app, then runs the game once with
`RT_RN_SHADER_CAPTURE` to collect its SPIR-V shaders into `build/spirv` (a black window that closes by itself; tell the user not to
close it). The iOS build reuses `gen*/` and `build/spirv`. `build/spirv/*.spv` must exist afterwards.

## 4. Shaders for iOS
```bash
RT_SHADER_TARGET=ios .venv/bin/python -I tools/shaders.py build/spirv ios/build/shaders --spirv-cross "$(which spirv-cross)"
```
Produces `ios/build/shaders/doom.metallib` and `manifest.txt` (the Xcode project bundles both).

## 5. Static libraries and patched runtime files (about 10 min)
```bash
make -f ios/Makefile libs -j8
```
Creates `ios/build/libgame.a`, `liboo2core.a`, `libbink2w64.a`, `libpartywin.a`, `librender.a`, and patched copies of `rt.c`,
`steam.c`, `kernel32.c`, `files.c`, `xaudio2.c`. Rerun this after any change to `src/render/` or to the iOS overrides of generated
functions (`ios/runtime/cvar_ios.c`, `memtag_ios.c` work through sed-renamed copies of `gen/code_*.c`, see `ios/Makefile`).

## 6. Signing: the user's own team and bundle ID
In `ios/app/project.yml` the values `DEVELOPMENT_TEAM: R72X3BF4KE`, `bundleIdPrefix: com.yoshisuga` and
`PRODUCT_BUNDLE_IDENTIFIER: com.yoshisuga.doometernal` belong to the original author. **ASK** the user for their Apple Developer
Team ID (Xcode > Settings > Accounts > Team; or the 10-character ID in `security find-identity -v -p codesigning`) and a unique
bundle ID such as `com.<theirname>.doometernal`. Replace all three. A free Apple ID works; the app then expires after 7 days.
Do not commit these personal values back to the shared branch.

## 7. Build and install
```bash
cd ios/app
xcodegen generate
xcodebuild -project DOOMEternal.xcodeproj -scheme DOOMEternal -destination 'generic/platform=iOS' -allowProvisioningUpdates build
xcrun devicectl list devices            # find the iPhone's UDID
APP=$(ls -dt ~/Library/Developer/Xcode/DerivedData/DOOMEternal-*/Build/Products/Debug-iphoneos/DOOMEternal.app | head -1)
xcrun devicectl device install app --device <UDID> "$APP"
```
Run `xcodegen generate` again after editing `project.yml` (for example after adding a file to `ios/runtime`). If install fails with
a trust error, tell the user: Settings > General > VPN & Device Management > trust their developer profile.

## 8. Game data on the phone
The app reads `Documents/DOOMEternal` (Files app: On My iPhone > DOOMEternal > DOOMEternal), which must contain
`DOOMEternalx64vk.exe`, `base/` and `virtualtextures/`: copy the whole game folder, about 90 GB. Either tell the user to drag the
game folder onto the app in Finder (iPhone > Files tab), or do it from here (run in the background; the phone must stay unlocked):
```bash
xcrun devicectl device copy to --device <UDID> --domain-type appDataContainer --domain-identifier <bundle id> \
  --source "$GAME" --destination Documents/DOOMEternal
```
Reinstalling the app keeps the data. Deleting the app deletes it.

## 9. Launch and diagnose
```bash
xcrun devicectl device process launch --device <UDID> --terminate-existing <bundle id>      # phone must be unlocked
xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer --domain-identifier <bundle id> \
  --source Documents/DOOMEternal-recomp.log --destination ./eternal.log
```
The two previous logs are kept as `DOOMEternal-recomp.prev.log` and `.prev2.log`. Crash reports:
`xcrun devicectl device copy from --device <UDID> --domain-type systemCrashLogs --source . --destination ./crashes`.

Known behavior and the knobs behind it:
- **Memory** is the main risk: iOS kills the app at about 6.1 GB ("per-process-limit" / jetsam in the crash logs). In gameplay it
  runs with about 700-800 MB free; the on-screen readout shows it. The levers, all iOS-only:
  - `ios/runtime/cvar_ios.c` changes game cvar defaults (world geometry pools 512, staging buffer 64 MB, shadow atlas 4096x2048)
    and caps the texture pool `is_poolSize` at 512 MB (`RT_TEX_POOL_MB`). The game's presets reset pool cvars, so the command line
    and `DOOMEternalConfig.local` can not change them; this file is the place. `RT_CVAR_DEFAULTS="name=value,..."` overrides it.
  - `src/render/rn_resource.m`: deferred engine heaps (each resource gets its own Metal allocation instead of a big heap; on by
    default on iOS, `RT_RN_HEAPS=1` turns it off). `src/render/rn_mtl.m`: at most 24 pooled command allocators (`RT_RN_POOL_MAX`).
  - Memory report by game allocator tag: write `1` to `Documents/mem_sample` (or set `RT_MEM_SAMPLE=1`) and read the `[memtag]`
    and `[memsite]` lines in the log. Write `0` to turn it off again, as it costs a little speed.
- **Extra game arguments**: `RT_GAME_ARGS="+cmd value ..."` is appended to the game's command line. Environment variables reach
  the app only when it is launched by `devicectl`, with a `DEVICECTL_CHILD_` prefix in the calling shell, for example
  `DEVICECTL_CHILD_RT_GAME_ARGS="+listCvars r_" xcrun devicectl device process launch ...`.
- **Saves**: Steam is offline; `ios/runtime/steam_local_storage.inc` implements Steam remote storage on files in
  `Documents/DOOMEternal-saves`.
- **Touch controls** are defined in `defs[]` in `ios/runtime/cocoa_ios.m` (key codes are macOS virtual key codes, mapped to the
  game's default PC bindings).

## Reference
`ios/README.md` (design notes), `ios/PORTING_NOTES.md` (lessons from the DOOM 2016 port), `ios/runtime/` (UIKit layer and iOS
overrides), `ios/patches/` (framework patches), top-level `README.md` and `Makefile` (the Mac build and the recompilation
pipeline), `framework/README.md`.
