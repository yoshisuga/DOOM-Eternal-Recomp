# Building DOOM Eternal Recomp for iPhone (step by step, for Mac beginners)

You build the game yourself from your own copy of DOOM Eternal. No game files are in this repository.

**Prefer to let an AI agent do it?** Open this repo in Claude Code, Codex, Cursor or similar, and tell it:
*"Follow ios/AGENT_BUILD.md to build and install DOOM Eternal Recomp on my iPhone."* The agent guide has the same steps in a
form an agent can follow, and it stops to ask you for the things only you can supply (your game folder, your Apple Team ID and
your iPhone). See [AGENT_BUILD.md](AGENT_BUILD.md).

The steps below are the manual route.

## What you need
- An Apple Silicon Mac with **Xcode 26** installed (App Store). Open it once so it installs its extra components.
- A free Apple ID, added in Xcode > Settings > Accounts.
- An iPhone with about 8 GB of memory or more (iPhone 15 Pro or later) on **iOS 26** or later, with **Developer Mode** on
  (Settings > Privacy & Security > Developer Mode). Tested on an iPhone 17-class device.
- The **Windows** version of DOOM Eternal from **Steam**, fully downloaded and updated. On a Mac you can get it with Steam for
  Windows in CrossOver, or by copying the game folder from a PC. About 90 GB.
- About 100 GB free on the iPhone for the game data, and about 20 GB free on the Mac.
- About an hour. Translating the game takes 10-25 minutes, and copying the data to the phone takes a while.

## 1. Install the tools
Open Terminal. Install Homebrew (the Mac package manager) if you don't have it:
```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```
Then the build tools, point the system at the full Xcode, and add Apple's Metal shader compiler:
```bash
brew install xcodegen spirv-cross python
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
xcodebuild -downloadComponent MetalToolchain
```

## 2. Get the code
Keep `--recursive`: the recompilation framework is a git submodule.
```bash
git clone --recursive -b ios-port https://github.com/yoshisuga/DOOM-Eternal-Recomp.git
cd DOOM-Eternal-Recomp
```

## 3. Build the Mac version first (10-25 minutes)
The iPhone build reuses the translated code and the game's shaders from the Mac build. Pass the folder of your Steam copy of
the game (the one containing `DOOMEternalx64vk.exe`):
```bash
scripts/build.sh "/path/to/steamapps/common/DOOMEternal"
```
This checks that your game files are the supported Steam release, translates the game's Windows code into C, and starts the game
once to collect its shaders: **a black window opens for about a minute and closes by itself. Leave it alone.** If it says a file
is not from the supported release, update the game in Steam and try again.

## 4. Convert the shaders for iPhone
```bash
RT_SHADER_TARGET=ios .venv/bin/python -I tools/shaders.py build/spirv ios/build/shaders --spirv-cross "$(which spirv-cross)"
```

## 5. Build the game libraries for iPhone (about 10 minutes)
```bash
make -f ios/Makefile libs -j8
```

## 6. Set up signing
Open `ios/app/project.yml` in a text editor and change three values to your own:
- `DEVELOPMENT_TEAM`: your Apple Team ID (Xcode > Settings > Accounts > select your team; it is 10 characters).
- `bundleIdPrefix` and `PRODUCT_BUNDLE_IDENTIFIER`: something unique, such as `com.yourname` and `com.yourname.doometernal`.

Optional: for a home-screen icon, put a 1024x1024 `icon.png` and its `Contents.json` in `ios/app/Assets.xcassets/AppIcon.appiconset/`
(not in the repository, as it is game artwork; without it the app gets a blank icon).

Then generate the Xcode project and open it:
```bash
cd ios/app
xcodegen generate
open DOOMEternal.xcodeproj
```
In Xcode, select the **DOOMEternal** target > **Signing & Capabilities**, and check that your team is selected.

## 7. Run it on your phone
Plug in the iPhone and unlock it. Choose it as the run destination at the top of Xcode and press **Play**. The first time, trust
your developer profile on the phone: Settings > General > VPN & Device Management. With a free Apple ID the app stops working after
7 days and has to be installed again from Xcode.

The app opens with a message asking for the game folder. That is expected: do the next step.

## 8. Copy the game to the phone
In Finder, select the iPhone and open the **Files** tab. Drag your whole **DOOMEternal** game folder (the one with
`DOOMEternalx64vk.exe`, `base` and `virtualtextures`) onto the **DOOMEternal** app's entry. It must end up as a folder named
`DOOMEternal`; on the phone it shows in the Files app under On My iPhone > DOOMEternal > DOOMEternal. It is about 90 GB, so it takes
a while. Keep the phone unlocked and plugged in.

Launch DOOM Eternal from the home screen. The first load takes a minute or two.

## Good to know
- **Memory.** iOS lets an app use about 6 GB. The port keeps the game well under that by itself (smaller texture pool, smaller
  shadow maps and buffers), and typically runs with 700-800 MB to spare. Leave **Texture Pool Size** where it is: on iPhone it is
  capped at 512 MB whatever the menu says.
- **On-screen readout.** FPS, memory used and memory free are shown at the top. Turn them off in the iPhone's Settings app >
  DOOMEternal.
- **Saves** stay on the phone (Documents/DOOMEternal-saves). Steam is not used: no achievements, cloud saves or online modes.
- **Controls.** On-screen touch controls, or a Bluetooth keyboard and mouse, or a game controller. Left side moves, right side
  aims. **MENU** switches to tap-to-click for the game's menus (it then reads PLAY; tap it to go back). The gear at the top right
  lets you drag the buttons to new places and set their opacity (the layout is saved). Main buttons:

  | Button | Does |
  |---|---|
  | FIRE / ALT FIRE | fire / weapon mod. Double-tap ALT FIRE to lock it on (for shotgun Full Auto, precision bolt...); tap again to release |
  | SWITCH MOD | switches the weapon mod |
  | JUMP, DASH | jump, dash |
  | CHAINSAW, MELEE/USE, FLAME BELCH, CRUCIBLE | chainsaw, punch / interact, flame belch, Crucible |
  | SWAP EQUIP, USE EQUIP | switch / throw shoulder equipment (grenades) |
  | WPN ▲ / WPN ▼, SWAP WHEEL | next / previous weapon, weapon wheel |
  | OBJ | objectives |
  | SENS, GYRO | aim sensitivity, gyro aiming on or off |
- **Logs** are in the app's Documents folder (`DOOMEternal-recomp.log`), visible in the Files app. Attach it when reporting a
  problem.

More detail on how the port works: [README.md](README.md) and [PORTING_NOTES.md](PORTING_NOTES.md).
