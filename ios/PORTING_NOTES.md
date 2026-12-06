# Porting a recompiled PC game to iOS: what we learned from DOOM (2016)

For a person or an AI agent starting another port (for example DOOM Eternal) on NightSight's Recomp-Framework. It is the
lessons, the pitfalls, and the debugging loop, not build steps: for those see [BUILDING.md](BUILDING.md) and
[AGENT_BUILD.md](AGENT_BUILD.md). The layout of this port is in [README.md](README.md). Facts below were measured on an iPhone with
an A20 Pro, iOS 26, 8 GB RAM, unless marked as a guess.

## Principles that paid off
- **Keep the framework submodule pristine.** Change copies at build time: `ios/Makefile` copies a framework file into `ios/build/`,
  applies a patch from `ios/patches/framework/`, and the Xcode target builds the copy (`ios/app/project.yml`). Patches 0002 and 0004 fix
  real framework bugs that probably also affect macOS: send them upstream.
- **Fixes to translated game code go in `ios/scripts/patch_gen.py`**, an idempotent script run by the Makefile (a workaround for
  the checkpoint-reload crash). Note `gen/` is shared with the Mac build.
- **Log first, theorize second.** Almost every wrong theory in this port (skip-intro, region limit, VRAM cap, 16 vs 8 GB, config file) was
  disproved by one more log line or one run on the Mac. A hypothesis that survives a Mac comparison is a framework or game issue; one that
  doesn't is iOS-specific.
- **Compare with the Mac early.** `build/boot` on the Mac with the same save separates "iOS port bug" from "recompiler bug" in minutes
  (the silent video audio and the elevator are the same on the Mac; the reload crash is not).
- **Say what is unverified.** Several confident claims here were later corrected. Do not report "installed" before checking the install
  output.

## Platform facts
- **Address layout.** The guest image is fixed at 0x140000000. iOS cannot re-exec and arm64 is always PIE, so a constructor claims the
  384 MiB strip with `mmap` (patch 0001); DLLs are rebased into it. The claim fails in roughly a quarter to a third of launches (libmalloc's
  arena lands there): the app asks the user to relaunch, and `devicectl` launches must be retried when the log says `claimed: 0`.
  A different game needs its own strip and its own DLL bases: do not copy the DOOM numbers.
- **No Vulkan loader.** KosmicKrisp (Mesa Vulkan on Metal) is built for iOS by `scripts/build-kosmickrisp-ios.sh`; `vk_ios.c` forwards
  `vkGetInstanceProcAddr` to its `vk_icdGetInstanceProcAddr`. It runs the game at 60 fps, but only with the extra-drawable Mesa patch
  (iOS cannot disable CAMetalLayer display sync; the game insists on exactly 2 swapchain images).
- **Memory.** The app limit is about 6144 MB with the `increased-memory-limit` entitlement (also add `extended-virtual-addressing`).
  `os_proc_available_memory()` is the headroom; `task_info(TASK_VM_INFO).phys_footprint` is what counts. Tracked by `[perf]` and `[vmtags]`
  lines in the log (tag 100 = GPU, 2 = malloc small, 3 = malloc large, 0 = guest mmaps). DOOM sat at 5.0-5.4 GB in play. The GPU heap cap
  (`RT_VRAM_MB`, default 2048) is advisory: 1536 changed nothing; going from 3 GB to 2 GB did help.
- **16 KB host pages.** Guest code uses 4 KB pages. Framework VirtualFree decommit with `mmap(MAP_FIXED)` at 4 KB wiped neighbors (patch
  0002).
- **The framework's VirtualAlloc region table (4096) filled during play**: frees of untracked regions are ignored, memory leaked, jetsam
  killed the app. iOS build uses 65536. A new game may need more: watch the `[vm] guest regions=` line, and `region table full`.
- **Backgrounding.** The GPU is not usable while inactive; submitting work makes the driver lose the device. Pause submission on
  `UIApplicationWillResignActive` (see `rt_ios_gpu_pause` in `vk_ios.c`). Sockets die too: `Net_GetUDPPacket` then spins on `WSAENOTCONN`
  (millions of log repeats; unfixed).
- **Remaining unexplained:** `VK_ERROR_DEVICE_LOST` with gpuEvent "DSF Pause Timeout" (signature 704) after long sessions with nothing
  else wrong (resolution scale 75% seemed to help); the checkpoint reload crash (all variants went through one guest function; skipping it
  works); a double load per death; a slow creep of malloc memory (~75 MB per level cycle); autoreleased Metal objects leaking on guest
  threads (pools around submit/present/acquire did not reduce it).
- **iOS 26** requires the UIScene lifecycle (scene manifest + `UIWindowSceneDelegate`) or the app crashes at launch.

## Audio: how it is wired (this cost a day)
- **Wwise** (game sound effects, music, voice-overs) writes to `wasapi.c`, which plays through a CoreAudio unit. `[wasapi] Initialize`
  appears in the log.
- **XAudio2** (`xaudio2.c`) carries Bink video audio (including in-game video terminals) and voice chat. One global engine.
- The game calls `StopEngine`, resets devices and creates a new mastering voice, **never** `StartEngine`; real XAudio2 restarts on
  `CreateMasteringVoice`, the framework did not, so video audio was silent for the rest of the session (patch 0004; found by `sample` on the
  running process showing the audio thread only in the silence path, plus `RT_AUDIO_TRACE=1`).
- `RT_AUDIO_TRACE=1` logs every 5 s the playing XAudio2 voices and output peak; its absence for minutes means the engine is stopped.
- Patch 0003 logs `[audio-io]` for failed, short, or >30 ms reads of `.pck/.wem/.bnk`: if a streamed voice-over is missing, check these first.

## Touch, controller, and UI (cocoa_ios.m)
- Floating left stick (WASD), FIRE drag-to-aim, ALT FIRE (latched), gyro aiming (gyro axes derived from gravity: on this phone gravity
  lies along device y), SENS, SWITCH MODE (R), CROUCH (C), GYRO toggle, weapon/equipment buttons, an edit mode (gear at top right) for
  moving buttons and a global opacity slider (`ctlOffsets` and `ctlAlpha` in NSUserDefaults).
- Game controllers use the framework's `gamepad.m`; with one connected only GYRO and SENS stay on screen, and the gyro still aims.
- Settings app > DOOM: "Skip intro videos" (cvars `com_skipIntroVideo`, `com_skipKeyPressOnLoadScreens`) and "Show memory usage" (an
  on-screen MEM / FREE readout).

## The debug loop (phone must be unlocked)
```bash
# build (xcodegen generate after project.yml changes; make -f ios/Makefile libs -j8 first when patches change)
cd ios/app && xcodebuild -project DOOM.xcodeproj -scheme DOOM -destination 'id=<UDID>' -allowProvisioningUpdates build
# install; retry on CoreDeviceError 3002, and check the output says "App installed" before telling anyone it is installed
xcrun devicectl device install app --device <UDID> <DerivedData>/DOOM.app
# launch with environment variables (they last for that run only); relaunch while the log says "claimed: 0"
xcrun devicectl device process launch --device <UDID> --terminate-existing --environment-variables '{"RT_VRAM_MB":"1536"}' com.yoshisuga.doom
# logs: Documents/DOOM-recomp.log, rotated to .prev.log, .prev2.log, .prev3.log on each launch; copies fail now and then, retry
xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer --domain-identifier com.yoshisuga.doom --source Documents/DOOM-recomp.log --destination ./a.log
# crash reports: --domain-type systemCrashLogs --source .   (DOOM-*.ips, JetsamEvent-*, gpuEvent-*)
```
- Per-launch switches: `RT_FPS` (frame rate every 5 s), `RT_AUDIO_TRACE`, `RT_VRAM_MB`, `DOOM_ONLINE_LOGIN=1`, and
  `OBJC_DEBUG_MISSING_POOLS=YES` (autorelease leaks).
- To read a hung or silent process on the Mac: `sample <pid> 5 1 -file out.txt`, then look at where the interesting thread spends its
  samples.
- The Mac run: `VK_DRIVER_FILES=$A/Resources/kosmickrisp/kosmickrisp_icd.json RT_VULKAN_LIB=$A/Frameworks/kosmickrisp/libvulkan.1.dylib DRIRC_CONFIGDIR=$A/Resources/kosmickrisp/drirc.d ./build/boot orig.exe <gamedir>` where `$A` is an installed `DOOM.app/Contents`; its
  log is `~/Library/Logs/DOOM-recomp.log`. Saves live under `~/Library/Application Support/doom-recomp/c/users/Player/Saved Games/...`
  on both Mac and iPhone, so a phone save can be copied to the Mac to reproduce a problem (back up the target first).

## Reading the logs
- `[perf]` every 5 s: per-thread CPU, `footprint=` and `avail=` (MB), thermal state, display-link period. `[vm]`/`[vmtags]` every 30 s.
- `Subtitle Length:` lines mark game voice-over events; `wwise: failed to start sound ...` is the game's own message; `Did not find a
  valid sound brush around the door!` spam is normal (also on the Mac).
- Jetsam reports saying `per-process-limit` mean memory. A `gpuEvent` plus `VK_ERROR_DEVICE_LOST` means the GPU reset, not memory.

## If starting DOOM Eternal (or another title)
1. Check the executable's image base and size, the DLL bases, and whether the game needs exact swapchain image counts; set the strip and
   rebase numbers from the translated image, not from here.
2. Expect a much higher memory need than DOOM 2016: watch `[vmtags]` from the first launch and keep the region table large.
3. Run the same build on the Mac before blaming iOS.
4. Add `[audio-io]`-style logging early; silent audio paths here were found only by tracing both Wwise (wasapi) and XAudio2.
5. Keep the iOS-only code in `ios/` and the changes to framework files as patch files.
