# iOS build of the translated game and the Metal renderer: static libraries and patched framework copies for the Xcode
# target in ios/app. Run from the repository root:
#   make -f ios/Makefile libs -j8
#
# The translated code is the same as the Mac build's (gen/, gen_oodle/, gen_bink/, gen_party/: `make gen gen-dll gen-bink
# gen-party` first, or scripts/build.sh). The Mac already rebases the three DLLs into 0x160000000-0x164000000, away from the
# dyld shared cache, so the iOS app reserves two address ranges (patches/framework/0001) and nothing is translated twice.
#
# The framework submodule stays pristine: patched files are copies in ios/build/.
FW     = framework
OUT    = ios/build
SDK   := $(shell xcrun --sdk iphoneos --show-sdk-path)
IOS_MIN = 26.0
CC     = xcrun clang -target arm64-apple-ios$(IOS_MIN) -isysroot $(SDK)
WARN   = -Wno-unused-variable -Wno-unused-but-set-variable -Wno-unused-label -Wno-parentheses-equality
GEN_CFLAGS = -O2 -g0 $(WARN) -DRT_RELAX_FP -I$(FW)/runtime

# the edition (Steam or GOG) decides the native replacements the renderer names (-DDOOM_EDITION_GOG)
EDITION ?= $(shell sha=$$(shasum -a 256 orig.exe 2>/dev/null | cut -d' ' -f1); [ "$$sha" = 998c2d64f51259a1b30cfcd1e24f8c809808b562428d25a0f03b1dd1a16ff43c ] && echo gog || echo steam)
ED_CFLAGS = $(if $(filter gog,$(EDITION)),-DDOOM_EDITION_GOG)

define LIB
$(1)_SRC = $$(sort $$(wildcard $(2)/code_*.c)) $(2)/tables.c
$(1)_OBJ = $$(patsubst %.c,$$(OUT)/%.o,$$($(1)_SRC))
$$(OUT)/$(2)/%.o: $(2)/%.c $(FW)/runtime/cpu.h $(FW)/runtime/tables.h
	@mkdir -p $$(dir $$@)
	$$(CC) $$(GEN_CFLAGS) $(3) -c $$< -o $$@
$$(OUT)/lib$(1).a: $$($(1)_OBJ)
	rm -f $$@; ar rcs $$@ $$^
endef
$(eval $(call LIB,game,gen,))
$(eval $(call LIB,oo2core,gen_oodle,-DRT_TSO=0))
$(eval $(call LIB,bink2w64,gen_bink,-DRT_TSO=0))
$(eval $(call LIB,partywin,gen_party,))

# the native Metal renderer (src/render), compiled for iOS
RENDER_SRC = $(wildcard src/render/*.m) $(wildcard src/render/*.c)
RENDER_OBJ = $(patsubst %,$(OUT)/render/%.o,$(notdir $(RENDER_SRC)))
RENDER_CFLAGS = -O2 -g0 -Isrc/render -I$(FW)/runtime -I$(FW)/third_party/vulkan/include -include ios/runtime/ios_compat.h \
                $(ED_CFLAGS) -Wno-everything -Werror=implicit-function-declaration
$(OUT)/render/%.m.o: src/render/%.m $(wildcard src/render/*.h) $(wildcard $(FW)/runtime/*.h)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -fobjc-arc -c $< -o $@
$(OUT)/render/%.c.o: src/render/%.c $(wildcard src/render/*.h) $(wildcard $(FW)/runtime/*.h)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -c $< -o $@
$(OUT)/librender.a: $(RENDER_OBJ)
	rm -f $@; ar rcs $@ $^

# gen/code_0083.c with the cvar constructor and idCVar::SetInteger renamed (*__ios): ios/runtime/cvar_ios.c wraps them
$(OUT)/code_0083_ios.c: gen/code_0083.c ios/Makefile
	@mkdir -p $(OUT)
	sed -e 's/^void F_140375660(CPU \*c) {/void F_140375660__ios(CPU *c) {/' -e 's/^void F_140376250(CPU \*c) {/void F_140376250__ios(CPU *c) {/' $< > $@
$(OUT)/gen/code_0083.o: $(OUT)/code_0083_ios.c $(FW)/runtime/cpu.h $(FW)/runtime/tables.h
	@mkdir -p $(dir $@)
	$(CC) $(GEN_CFLAGS) -Igen -c $< -o $@
# gen/code_0317.c with the game's core allocator renamed (F_141dbf0a0__ios): ios/runtime/memtag_ios.c wraps it
$(OUT)/code_0317_ios.c: gen/code_0317.c ios/Makefile
	@mkdir -p $(OUT)
	sed -e 's/^void F_141dbf0a0(CPU \*c) {/void F_141dbf0a0__ios(CPU *c) {/' $< > $@
$(OUT)/gen/code_0317.o: $(OUT)/code_0317_ios.c $(FW)/runtime/cpu.h $(FW)/runtime/tables.h
	@mkdir -p $(dir $@)
	$(CC) $(GEN_CFLAGS) -Igen -c $< -o $@

PATCHED = $(OUT)/rt.c $(OUT)/steam.c $(OUT)/kernel32.c $(OUT)/files.c $(OUT)/xaudio2.c
libs: $(OUT)/libgame.a $(OUT)/liboo2core.a $(OUT)/libbink2w64.a $(OUT)/libpartywin.a $(OUT)/librender.a $(PATCHED) ios/runtime/display_ios.c
.PHONY: libs

# framework/runtime/rt.c with the iOS guest-range patch (0001)
$(OUT)/rt.c: $(FW)/runtime/rt.c ios/patches/framework/0001-ios-claim-guest-strip.patch
	@mkdir -p $(OUT)
	cp $(FW)/runtime/rt.c $@
	patch -F3 $@ < ios/patches/framework/0001-ios-claim-guest-strip.patch
# steam.c with a short offline-failure delay: the stubbed Steam ticket request otherwise takes 10 s per attempt.
# DOOM_ONLINE_LOGIN=1 restores the original delay.
# ios/runtime/steam_local_storage.inc appended: the game's Steam Cloud saves kept on the device (Steam is offline on iOS)
$(OUT)/steam.c: $(FW)/runtime/steam.c ios/runtime/steam_local_storage.inc
	@mkdir -p $(OUT)
	sed 's|^\#define OFFLINE_DELAY_MS 10000.*|static int offline_delay_ms(void) { const char *e = getenv("DOOM_ONLINE_LOGIN"); return e \&\& *e == 0x31 ? 10000 : 300; }\n\#define OFFLINE_DELAY_MS offline_delay_ms()|' $< > $@
	cat ios/runtime/steam_local_storage.inc >> $@
# kernel32.c: decommit on 16 KB host pages (0002), and the machine the game sees: the framework claims 16 GB, the game
# sizes its caches for it, and an iPhone app may use about 6 GB. (The region table is already 65536 entries upstream.)
$(OUT)/kernel32.c: $(FW)/runtime/kernel32.c ios/patches/framework/0002-ios-decommit-host-pages.patch ios/Makefile
	@mkdir -p $(OUT)
	sed -e 's|total = 16ull << 30, avail = 12ull << 30|total = 6ull << 30, avail = 3ull << 30|' -e 's|wr64(b + 8, 16ull << 30); wr64(b + 16, 12ull << 30); wr64(b + 24, 32ull << 30); wr64(b + 32, 24ull << 30)|wr64(b + 8, 6ull << 30); wr64(b + 16, 3ull << 30); wr64(b + 24, 12ull << 30); wr64(b + 32, 7ull << 30)|' $< > $@
	patch -F3 $@ < ios/patches/framework/0002-ios-decommit-host-pages.patch
	@printf '%s\n' 'void rt_ios_vm_stats(int *n, unsigned long long *bytes) { unsigned long long t = 0; pthread_mutex_lock(&vmu); *n = nregions; for (int i = 0; i < nregions; i++) t += regions[i].size; pthread_mutex_unlock(&vmu); *bytes = t; }' >> $@
# files.c with logging of failed, short and slow reads of the audio files the game streams (0003)
$(OUT)/files.c: $(FW)/runtime/files.c ios/patches/framework/0003-ios-audio-io-log.patch
	@mkdir -p $(OUT)
	cp $(FW)/runtime/files.c $@
	patch -F3 $@ < ios/patches/framework/0003-ios-audio-io-log.patch
# xaudio2.c: a new mastering voice restarts the stopped engine (0004; silent in-game video audio otherwise)
$(OUT)/xaudio2.c: $(FW)/runtime/xaudio2.c ios/patches/framework/0004-xaudio2-restart-on-mastering-voice.patch
	@mkdir -p $(OUT)
	cp $(FW)/runtime/xaudio2.c $@
	patch -F3 $@ < ios/patches/framework/0004-xaudio2-restart-on-mastering-voice.patch
ios/runtime/display_ios.c: $(FW)/runtime/display.c ios/scripts/gen_display_ios.py
	python3 ios/scripts/gen_display_ios.py .
