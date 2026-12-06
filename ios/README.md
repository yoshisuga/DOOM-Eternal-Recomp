# DOOM Eternal for iOS

An iOS build of DOOM Eternal Recomp. The renderer is the native Metal one in `src/render` (no Vulkan, no KosmicKrisp), so
the work here is the platform layer. Read [PORTING_NOTES.md](PORTING_NOTES.md) first: it records what was learned
porting DOOM (2016) on the same framework.

Status: the campaign plays on iPhone at 60 fps, with saves, within iOS's memory limit (about 700-800 MB to spare).

**To build it, see [BUILDING.md](BUILDING.md) (step by step) or [AGENT_BUILD.md](AGENT_BUILD.md) (for an AI coding agent).**

## Layout
- `runtime/cocoa_ios.m`  UIKit replacement for the framework's cocoa.m (windows, touch controls, gyro, controllers).
- `runtime/boot_ios.m`   replaces boot.c: UIApplicationMain, the guest on a 64 MiB thread, game folder = `Documents/DOOMEternal`.
- `runtime/display_ios.c` generated from the framework's display.c by `scripts/gen_display_ios.py`.
- `runtime/gpu_gate.c`   blocks command buffer commits while the app is inactive (the GPU is unusable then).
- `Makefile`             builds libgame.a, the three DLL libraries and librender.a for iOS, plus patched copies of framework files.
- `patches/framework/`   build-time patches to copies of framework files (the submodule stays pristine).
- `app/project.yml`      xcodegen project.

## Address layout
The exe is at 0x140000000 (0x7431000 bytes) and the translated DLLs are already rebased by the Mac build into
0x160000000-0x164000000 (away from the dyld shared cache), so the iOS build reuses `gen*/` unchanged. An iOS app cannot re-exec
itself, so both ranges are claimed with `mmap` from an early constructor (patch 0001); on the launches where libmalloc got there
first, the app asks the user to relaunch.

## Build (summary; details in BUILDING.md)
1. Mac build first (`scripts/build.sh <game folder>`): translates the game (`gen*/`) and captures the shaders (`build/spirv`).
2. `make -f ios/Makefile libs -j8`
3. Shaders for iOS: `RT_SHADER_TARGET=ios .venv/bin/python -I tools/shaders.py build/spirv ios/build/shaders` (Apple's Metal toolchain).
4. `cd ios/app && xcodegen generate && xcodebuild -project DOOMEternal.xcodeproj -scheme DOOMEternal -destination 'id=<UDID>' -allowProvisioningUpdates build`
5. Install with `xcrun devicectl device install app`, and copy the game folder to the app's Documents/DOOMEternal (it is large:
   the whole install is about 90 GB).
