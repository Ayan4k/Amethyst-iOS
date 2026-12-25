SHELL := /bin/bash
.SHELLFLAGS = -ec
# Use `make VERBOSE=1` to print commands.
$(VERBOSE).SILENT:

# Prerequisite variables
SOURCEDIR   := $(shell printf "%q\n" "$(shell pwd)")
OUTPUTDIR   := $(SOURCEDIR)/artifacts
WORKINGDIR  := $(SOURCEDIR)/Natives/build
DETECTPLAT  := $(shell uname -s)
DETECTARCH  := $(shell uname -m)
VERSION     := 7.1
BRANCH      := $(shell git branch --show-current)
COMMIT      := $(shell git log --oneline | sed '2,10000000d' | cut -b 1-7)
PLATFORM    ?= 2

# Bundled LWJGL versions, same list JavaApp/Makefile and JavaLauncher read.
# LWJGL_PAIRS is version:native-subfolder.
LWJGL_MANIFEST := $(SOURCEDIR)/Natives/resources/lwjgl_versions.txt
LWJGL_PAIRS := $(shell awk '/^[ \t]*\#/ {next} NF {print $$1 ":" $$2}' $(LWJGL_MANIFEST))
LWJGL_SUBS  := $(foreach p,$(LWJGL_PAIRS),$(word 2,$(subst :, ,$(p))))

# JNA version the bundled libjnidispatch.dylib comes from. Games that ask for a newer JNA keep their
# own jar; JavaLauncher.m points those at this dispatch library so it is never unpacked outside the
# app bundle, where iOS refuses to dlopen it.
JNA_VERSION ?= 5.19.1-mojang
JNA_JAR_URL ?= https://libraries.minecraft.net/net/java/dev/jna/jna/$(JNA_VERSION)/jna-$(JNA_VERSION).jar

# Native libraries that Distant Horizons shades and unpacks into tmp at runtime (zstd, sqlite, lz4).
# iOS refuses to dlopen anything from there, so the app ships iOS builds of all three and
# JavaLauncher.m points each loader at the bundled copy. Keep DH_VERSION in step with the DH jar the
# players use: the zstd file name carries its version.
DH_VERSION ?= 3.4.1-26.4
DH_JAR_URL ?= https://cdn.modrinth.com/data/uCdwusMi/versions/6z84fgxm/DistantHorizons-$(DH_VERSION)-fabric-neoforge.jar
ZSTD_JNI_LIB ?= libzstd-jni_dh-1.6.0-1.dylib
DH_SQLITE_LIB ?= libsqlitejdbc.dylib
DH_LZ4_LIB ?= liblz4-java.dylib

# Simple Voice Chat native libraries (opus4j/rnnoise4j/speex4j/lame4j). The mod
# extracts mac-aarch64 copies into tmp and System.loads them; the mac Opus copy
# crashes in the encoder on mic audio and the others can fail signature checks.
# dep_voicechat builds iOS arm64 copies from the pinned upstream commits (the
# versions Simple Voice Chat 2.6.x bundles) into Frameworks, and the patchjna
# agent redirects each LibraryLoader's System.load to them. Binaries are built
# at build time, never committed, like the DH/JNA deps above.
OPUS4J_COMMIT ?= 362db14553d39c4dc080e4edd50630b17dbf9682
RNNOISE4J_COMMIT ?= 5f2097d504fc67f31d0d8900e9df0a5bdf4ec9ae
SPEEX4J_COMMIT ?= 9428cb14b8ec373fcd36f5b5792899611042ece9
LAME4J_COMMIT ?= b09599989878cbc7349075eca0b3aa4f105e5957
VOICECHAT_LIBS := libopus4j.dylib librnnoise4j.dylib libspeex4j.dylib liblame4j.dylib

# LWJGL jars the fork ships for 3.4.3. Mojang publishes the same version the game asks for; the iOS
# natives stay the ones under Frameworks/lwjgl34, so only the Java side is swapped.
LWJGL343_VERSION ?= 3.4.3-mojang
LWJGL343_FREETYPE_VERSION ?= 3.4.3-mojang-2.15.0
LWJGL343_MODULES := lwjgl lwjgl-freetype lwjgl-jemalloc lwjgl-openal lwjgl-opengl lwjgl-sdl lwjgl-shaderc lwjgl-spvc lwjgl-stb lwjgl-vma lwjgl-vulkan

# metallum (Metal backend for Minecraft 26.x, from herbrine8403/Amethyst-iOS-MyRemastered,
# GPL-3.0 like this repo). Pinned to an exact upstream commit; fetched at build time like
# the JNA/DH jars above, so the binaries are never committed here. One deliberate
# exception: MetalUniversal-1.0.2+mc26.4.1.jar (the Fabric 26.4.1 Iris bridge mod) is
# built locally and has no upstream to fetch from, so it is committed under
# Natives/resources/mods_preload/ and copied into the app in payload below.
METALLUM_COMMIT ?= 76baae8bb3bd2bef1cd8a92428bfadd0ecfd0fca
METALLUM_BASE ?= https://raw.githubusercontent.com/herbrine8403/Amethyst-iOS-MyRemastered/$(METALLUM_COMMIT)

# Release vs Debug
RELEASE ?= 0

# Check if running on github runner
RUNNER ?= 0

# Check if slimmed should be built
SLIMMED ?= 0

# Check if slimmed should be built, and additionally skip normal build
SLIMMED_ONLY ?= 0

# If not in a GitHub repository, default to these
# so that compiling doesn't fail
ifeq (,$(BRANCH))
BRANCH := unknown
endif
ifeq (,$(COMMIT))
COMMIT := unknown
endif


# Team IDs and provisioning profile for the codesign function
# Default to -1 for check
# Currently requires a paid Apple Developer account, will fix later
SIGNING_TEAMID ?= -1
TEAMID ?= -1
PROVISIONING ?= -1

ifeq (1,$(RELEASE))
CMAKE_BUILD_TYPE := Release
else
CMAKE_BUILD_TYPE := Debug
endif


# Distinguish iOS from macOS, and *OS from others
ifeq ($(DETECTPLAT),Darwin)
OSVER       := $(shell sw_vers -productVersion | cut -b 1-2)
ifeq ($(shell sw_vers -productName),macOS)
IOS         := 0
SDKPATH     ?= $(shell xcrun --sdk iphoneos --show-sdk-path)
BOOTJDK     ?= $(shell /usr/libexec/java_home -v 1.8)/bin
$(warning Building on macOS.)
else
IOS         := 1
SDKPATH     ?= /usr/share/SDKs/iPhoneOS.sdk
BOOTJDK     ?= /usr/lib/jvm/java-8-openjdk/bin
ifeq ($(shell test "$(OSVER)" -gt 14; echo $$?),0)
PREFIX      ?= /var/jb/
else
PREFIX      ?= /
endif
$(warning Building on iOS. Note that all targets may not compile or require external components.)
endif
else ifeq ($(DETECTPLAT),Linux)
IOS         := 0
# SDKPATH presence is checked later
BOOTJDK     ?= /usr/bin
$(warning Building on Linux. Note that all targets may not compile or require external components.)
else
$(error This platform is not currently supported for building Angel Aura Amethyst.)
endif

# Define PLATFORM_NAME from PLATFORM
ifeq ($(PLATFORM),2)
PLATFORM_NAME := ios
$(warning Set PLATFORM to 2, which is equal to iOS.)
else ifeq ($(PLATFORM),3)
PLATFORM_NAME := tvos
$(warning Set PLATFORM to 3, which is equal to tvOS.)
else ifeq ($(PLATFORM),6)
PLATFORM_NAME := maccatalyst
$(warning Set PLATFORM to 6, which is equal to Mac Catalyst.)
else ifeq ($(PLATFORM),7)
PLATFORM_NAME := iossimulator
$(warning Set PLATFORM to 7, which is equal to iOS Simulator.)
else ifeq ($(PLATFORM),8)
PLATFORM_NAME := tvossimulator
$(warning Set PLATFORM to 8, which is equal to tvOS Simulator.)
else ifeq ($(PLATFORM),11)
PLATFORM_NAME := xros
$(warning Set PLATFORM to 11, which is equal to visionOS.)
else ifeq ($(PLATFORM),12)
PLATFORM_NAME := xrsimulator
$(warning Set PLATFORM to 12, which is equal to visionOS Simulator.)
else
$(error PLATFORM is not valid.)
endif

AME_BUNDLE_DIR      ?= $(OUTPUTDIR)/AngelAuraAmethyst.app
AME_JRE8_DIR        ?= $(SOURCEDIR)/depends/java-8-openjdk
AME_JRE17_DIR       ?= $(SOURCEDIR)/depends/java-17-openjdk
AME_JRE21_DIR       ?= $(SOURCEDIR)/depends/java-21-openjdk
AME_JRE25_DIR       ?= $(SOURCEDIR)/depends/java-25-openjdk
MOBILEGL_SOURCE_DIR	?= $(SOURCEDIR)/Natives/external/MobileGL
MOLTENVK_LIBRARY    ?= $(SOURCEDIR)/Natives/resources/Frameworks/libMoltenVK.dylib
MOBILEGL_LOG_LEVEL   ?= MOBILEGL_LOG_LEVEL_INFO

# The optional helper keeps the host compatible with iOS 14. It requires the
# macOS Swift toolchain; StikJIT's release framework recommends Xcode 27.1+.
BUILTIN_STIKJIT ?= $(if $(and $(filter Darwin,$(DETECTPLAT)),$(filter 0,$(IOS)),$(filter 2,$(PLATFORM))),1,0)
ifeq ($(BUILTIN_STIKJIT),1)
ifneq ($(DETECTPLAT)-$(IOS)-$(PLATFORM),Darwin-0-2)
$(error BUILTIN_STIKJIT=1 requires building the iOS device target on macOS)
endif
endif

# Function to use later for checking dependencies
METHOD_DEPCHECK   = $(shell $(1) >/dev/null 2>&1 && echo 1)

# Function to modify Info.plist files
METHOD_INFOPLIST  =  \
	if [ '$(4)' = '0' ]; then \
		plutil -replace $(1) -string $(2) $(3); \
	else \
		plutil -value $(2) -key $(1) $(3); \
	fi

# Function to check directories
METHOD_DIRCHECK   = \
	if [ ! -d '$(1)' ]; then \
		mkdir -p $(1); \
	else \
		rm -rf $(1)/*; \
	fi
	
# Function to change the platform on Mach-O files.
# iOS = 2, tvOS = 3, iOS Simulator = 7, tvOS Simulator = 8, visionOS = 11, visionOS Simulator = 12
# https://github.com/apple-oss-distributions/xnu/blob/main/EXTERNAL_HEADERS/mach-o/loader.h
# TODO: Change Info.plist for visionOS 1.0
METHOD_CHANGE_PLAT = \
	if [ '$(1)' != '11' ] && [ '$(1)' != '12' ]; then \
		vtool -arch arm64 -set-build-version $(1) 14.0 16.0 -replace -output $(2) $(2); \
		ldid -S -M $(2); \
	else \
		vtool -arch arm64 -set-build-version $(1) 1.0 1.0 -replace -output $(2) $(2); \
	fi \
	
# Function to package the application
METHOD_PACKAGE = \
	if [ '$(TROLLSTORE_JIT_ENT)' == '1' ]; then \
		IPA_SUFFIX="-trollstore.tipa"; \
	else \
		IPA_SUFFIX=".ipa"; \
	fi; \
	if [ '$(SLIMMED_ONLY)' = '0' ]; then \
		zip --symlinks -r $(OUTPUTDIR)/org.angelauramc.amethyst-$(VERSION)-$(PLATFORM_NAME)$$IPA_SUFFIX Payload; \
	fi; \
	if [ '$(SLIMMED)' = '1' ] || [ '$(SLIMMED_ONLY)' = '1' ]; then \
		zip --symlinks -r $(OUTPUTDIR)/org.angelauramc.amethyst.slimmed-$(VERSION)-$(PLATFORM_NAME)$$IPA_SUFFIX Payload --exclude='Payload/AngelAuraAmethyst.app/java_runtimes/*'; \
	fi

# Copies JavaApp/build jars into $(2)/libs, LWJGL ones into their native subfolder.
METHOD_LWJGL_JARS = \
	for f in $(SOURCEDIR)/JavaApp/build/*.jar; do \
		b=$$(basename "$$f"); dest=$(2)/libs; \
		for p in $(LWJGL_PAIRS); do \
			if [ "$$b" = "lwjgl-$${p%%:*}.jar" ]; then dest=$(2)/libs/$${p\#*:}; fi; \
		done; \
		$(1) "$$f" "$$dest/" || exit 1; \
	done

# Function to download and unpack Java runtimes.
METHOD_JAVA_UNPACK = \
	cd $(SOURCEDIR)/depends; \
	if [ ! -f "java-$(1)-openjdk/release" ] && [ ! -f "$(ls jre$(1)-*.tar.xz)" ]; then \
		if [ "$(RUNNER)" != "1" ]; then \
			curl -OJfSL '$(2)'; \
			unzip jre*-ios-aarch64.zip && rm jre*-ios-aarch64.zip; \
		fi; \
		mkdir -p java-$(1)-openjdk; \
		tar xvf jre$(1)-*.tar.xz -C java-$(1)-openjdk; \
	fi

# Function to codesign binaries.
METHOD_CODESIGN = \
	codesign --remove-signature $(2); \
	codesign -f -s $(1) --generate-entitlement-der --entitlements entitlements.codesign.xml $(2); \
	printf 'File: '; printf $(2); printf ', Codesigned with team: '; printf $(1); printf '\n'

# Function to run code when finding Mach-O files.
METHOD_MACHO = \
	for file in $$(find $(1)); do \
		if [[ "$$(file $$file)" == *"Mach-O"* ]]; then \
			$(2); \
		fi; \
	done

# Make sure everything is already available for use. Error if they require something
ifneq ($(call METHOD_DEPCHECK,cmake --version),1)
$(error You need to install cmake)
endif

ifneq ($(call METHOD_DEPCHECK,$(BOOTJDK)/javac -version),1)
$(error You need to install JDK 8)
endif

ifeq ($(IOS),0)
ifeq ($(filter 1.8.0,$(shell $(BOOTJDK)/javac -version &> javaver.txt && cat javaver.txt | cut -b 7-11 && rm -rf javaver.txt)),)
$(error You need to install JDK 8)
endif
endif

ifneq ($(call METHOD_DEPCHECK,ldid),1)
$(error You need to install ldid)
endif

ifneq ($(call METHOD_DEPCHECK,curl --version),1)
$(error You need to install curl)
endif

ifeq ($(DETECTPLAT),Linux)
ifneq ($(call METHOD_DEPCHECK,lld),1)
$(error You need to install lld)
endif
endif

ifneq ($(filter sysctl,$(shell sysctl -n hw.logicalcpu)),)
ifneq ($(call METHOD_DEPCHECK,nproc --version),1)
ifneq ($(call METHOD_DEPCHECK,gnproc --version),1)
$(warning Unable to determine number of threads, defaulting to 2.)
JOBS   ?= 2
else
JOBS   ?= $(shell gnproc)
endif
else
JOBS   ?= $(shell nproc)
endif
else
JOBS   ?= $(shell sysctl -n hw.logicalcpu)
endif

ifndef SDKPATH
$(error You need to specify SDKPATH to the path of iPhoneOS.sdk. The SDK version should be 14.0 or newer.)
endif

all: clean native java jre assets payload package dsym

help:
	echo 'Makefile to compile Angel Aura Amethyst'
	echo ''
	echo 'Usage:'
	echo '    make                                Makes everything under all'
	echo '    make help                           Displays this message'
	echo '    make all                            Builds the entire app'
	echo '    make native                         Builds the native app'
	echo '    make java                           Builds the Java app'
	echo '    make stikjit                        Builds the optional built-in JIT helper'
	echo '    make jre                            Downloads/unpacks the iOS JREs'
	echo '    make assets                         Compiles Assets.xcassets'
	echo '    make payload                        Makes Payload/AngelAuraAmethyst.app'
	echo '    make package                        Builds ipa of Angel Aura Amethyst'
	echo '    make deploy                         Copies files to local iDevice'
	echo '    make dsym                           Generate debug symbol files'
	echo '    make clean                          Cleans build directories'
	echo '    make check                          Dump all variables for checking'
	
check:
	$(foreach v, \
		$(shell echo "$(filter-out METHOD_% .% MAKEFILE_LIST MAKEFLAGS CURDIR,$(.VARIABLES))" | tr ' ' '\n' | sort), \
		$(if $(filter file,$(origin $(v))), \
		$(info $(shell printf "%-20s" "$(v)") = $(value $(v)))) \
	)

native: dep_mg dep_sidesign
	echo '[Amethyst v$(VERSION)] native - start'
	mkdir -p $(WORKINGDIR)
	cd $(WORKINGDIR) && cmake \
		-DAME_SWIFTC="$(shell xcrun --sdk iphoneos --find swiftc 2>/dev/null || command -v swiftc)" \
		-DCMAKE_BUILD_TYPE=$(CMAKE_BUILD_TYPE) \
		-DCMAKE_CROSSCOMPILING=true \
		-DCMAKE_SYSTEM_NAME=Darwin \
		-DCMAKE_SYSTEM_PROCESSOR=aarch64 \
		-DCMAKE_OSX_SYSROOT="$(SDKPATH)" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
		-DCMAKE_C_FLAGS="-arch arm64" \
		-DCONFIG_BRANCH="$(BRANCH)" \
		-DCONFIG_COMMIT="$(COMMIT)" \
		-DCONFIG_RELEASE=$(RELEASE) \
		..

	cmake --build $(WORKINGDIR) --config $(CMAKE_BUILD_TYPE) -j$(JOBS)
	rm $(WORKINGDIR)/libawt_headless.dylib
	echo '[Amethyst v$(VERSION)] native - end'

java: dep_lwjgl343
	echo '[Amethyst v$(VERSION)] java - start'
	$(MAKE) -C JavaApp -j$(JOBS) BOOTJDK=$(BOOTJDK) || { \
		echo 'Parallel Java build failed, retrying single threaded'; \
		rm -rf JavaApp/build; \
		$(MAKE) -C JavaApp -j1 BOOTJDK=$(BOOTJDK); \
	}
	echo '[Amethyst v$(VERSION)] java - end'

jre: native
	echo '[Amethyst v$(VERSION)] jre - start'
	mkdir -p $(SOURCEDIR)/depends
	cd $(SOURCEDIR)/depends; \
	$(call METHOD_JAVA_UNPACK,8,'https://assets.angelauramc.dev/openjdk/ios-arm64/jre8-ios-aarch64.zip'); \
	$(call METHOD_JAVA_UNPACK,17,'https://assets.angelauramc.dev/openjdk/ios-arm64/jre17-ios-aarch64.zip'); \
	$(call METHOD_JAVA_UNPACK,21,'https://assets.angelauramc.dev/openjdk/ios-arm64/jre21-ios-aarch64.zip'); \
	$(call METHOD_JAVA_UNPACK,25,'https://assets.angelauramc.dev/openjdk/ios-arm64/jre25-ios-aarch64.zip'); \
	if [ -f "$(ls jre*.tar.xz)" ]; then rm $(SOURCEDIR)/depends/jre*.tar.xz; fi; \
	cd $(SOURCEDIR); \
	rm -rf $(SOURCEDIR)/depends/java-*-openjdk/{ASSEMBLY_EXCEPTION,bin,include,jre,legal,LICENSE,man,THIRD_PARTY_README,lib/{ct.sym,jspawnhelper,libjsig.dylib,src.zip,tools.jar}}; \
	$(call METHOD_DIRCHECK,$(OUTPUTDIR)/java_runtimes); \
	cp -R $(AME_JRE8_DIR) $(OUTPUTDIR)/java_runtimes; \
	cp -R $(AME_JRE17_DIR) $(OUTPUTDIR)/java_runtimes; \
	cp -R $(AME_JRE21_DIR) $(OUTPUTDIR)/java_runtimes; \
	cp -R $(AME_JRE25_DIR) $(OUTPUTDIR)/java_runtimes; \
	cp $(WORKINGDIR)/libawt_xawt.dylib $(OUTPUTDIR)/java_runtimes/java-8-openjdk/lib; \
	cp $(WORKINGDIR)/libawt_xawt.dylib $(OUTPUTDIR)/java_runtimes/java-17-openjdk/lib;
	cp $(WORKINGDIR)/libawt_xawt.dylib $(OUTPUTDIR)/java_runtimes/java-21-openjdk/lib;
	cp $(WORKINGDIR)/libawt_xawt.dylib $(OUTPUTDIR)/java_runtimes/java-25-openjdk/lib
	echo '[Amethyst v$(VERSION)] jre - end'

dep_mg:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/libmobileglues.dylib; then echo '[Amethyst] dep_mg cached, skipping'; else $(MAKE) dep_mg_real || { echo '[Amethyst] dep_mg FAILED'; exit 1; }; fi

dep_mg_real:
	echo '[Amethyst v$(VERSION)] dep_mg - start'
	mkdir -p $(WORKINGDIR)/mobileglues
	cd $(WORKINGDIR)/mobileglues && cmake \
		-DMACOS="1" \
		-DCMAKE_CROSSCOMPILING=true \
		-DCMAKE_SYSTEM_NAME=Darwin \
		-DCMAKE_SYSTEM_PROCESSOR=aarch64 \
		-DCMAKE_OSX_SYSROOT="$(SDKPATH)" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
		-DCMAKE_C_FLAGS="-arch arm64" \
		-DCMAKE_PROJECT_INCLUDE=$(SOURCEDIR)/Natives/ame_overrides.cmake \
		$(SOURCEDIR)/Natives/external/MobileGlues/MobileGlues-cpp/

	cmake --build $(WORKINGDIR)/mobileglues --config RelWithDebInfo -j$(JOBS) --target mobileglues
	cp $(WORKINGDIR)/mobileglues/libmobileglues.dylib $(WORKINGDIR)/libmobileglues.dylib
	echo '[Amethyst v$(VERSION)] dep_mg - end'

dep_mobilegl:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/libMobileGL.dylib; then echo '[Amethyst] dep_mobilegl cached, skipping'; else $(MAKE) dep_mobilegl_real || { echo '[Amethyst] dep_mobilegl FAILED'; exit 1; }; fi

dep_mobilegl_real:
	echo '[Amethyst v$(VERSION)] dep_mobilegl - start'
	if [ ! -d "$(MOBILEGL_SOURCE_DIR)" ]; then \
		echo 'MobileGL source directory not found: $(MOBILEGL_SOURCE_DIR)'; \
		exit 1; \
	fi
	if [ -d "$(MOBILEGL_SOURCE_DIR)/3rdparty/glslang" ]; then \
		cd $(MOBILEGL_SOURCE_DIR)/3rdparty/glslang && python3 update_glslang_sources.py; \
	fi
	python3 $(SOURCEDIR)/Natives/patch_mobilegl.py $(MOBILEGL_SOURCE_DIR)
	mkdir -p $(WORKINGDIR)/mobilegl
	cd $(WORKINGDIR)/mobilegl && cmake \
		-DCMAKE_BUILD_TYPE=$(CMAKE_BUILD_TYPE) \
		-DCMAKE_CROSSCOMPILING=true \
		-DCMAKE_SYSTEM_NAME=Darwin \
		-DCMAKE_SYSTEM_PROCESSOR=aarch64 \
		-DCMAKE_OSX_SYSROOT="$(SDKPATH)" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
		-DCMAKE_C_FLAGS="-arch arm64" \
		-DCMAKE_CXX_FLAGS="-arch arm64 -Wno-nullability-completeness -Wno-ignored-reference-qualifiers" \
		-DMOBILEGL_IOS=ON \
		-DMOBILEGL_BUILD_TEST=OFF \
		-DMOBILEGL_BUILD_BENCHMARK=OFF \
		-DMOBILEGL_BUILD_TRACE_REPLAY=OFF \
		-DMOBILEGL_ENABLE_LTO=ON \
		-DMOBILEGL_LOG_ACTIVE_LEVEL=$(MOBILEGL_LOG_LEVEL) \
		-DMOBILEGL_VULKAN_LIBRARY="$(MOLTENVK_LIBRARY)" \
		$(MOBILEGL_SOURCE_DIR)

	cmake --build $(WORKINGDIR)/mobilegl --config $(CMAKE_BUILD_TYPE) -j$(JOBS) --target MobileGL -- -k
	install_name_tool -change @rpath/MoltenVK.framework/MoltenVK @rpath/libMoltenVK.dylib $(WORKINGDIR)/mobilegl/libMobileGL.dylib
	if otool -l $(WORKINGDIR)/mobilegl/libMobileGL.dylib | grep -q 'path $(SOURCEDIR)/Natives/resources/Frameworks '; then \
		install_name_tool -delete_rpath $(SOURCEDIR)/Natives/resources/Frameworks $(WORKINGDIR)/mobilegl/libMobileGL.dylib; \
	fi
	if otool -l $(WORKINGDIR)/mobilegl/libMobileGL.dylib | grep -q 'path @loader_path '; then \
		install_name_tool -delete_rpath @loader_path $(WORKINGDIR)/mobilegl/libMobileGL.dylib; \
	fi
	install_name_tool -add_rpath @loader_path $(WORKINGDIR)/mobilegl/libMobileGL.dylib
	cp $(WORKINGDIR)/mobilegl/libMobileGL.dylib $(WORKINGDIR)/libMobileGL.dylib
	echo '[Amethyst v$(VERSION)] dep_mobilegl - end'

# mcopt's metal lib for ios, main_hook swaps it in. Swift port of the
# old Objective-C mcmetal; same exported mc_*/mcl_*/mcc_*/mcr_*/mco_*
# C symbols. lodmesh.c/lodnoise.c stay pure C, and McMetalShims.c
# holds the real C globals (mco_a1_sh/mco_hiz_tiled) plus the
# non-variadic fcntl wrapper Swift calls.
#
# iOS 18 target, deliberately NOT the app's 14.0: the Swift sources
# use post-14 Metal APIs unguarded (e.g. MTLCompileOptions.mathMode
# and .version3_1), so lowering the target to 14.0 would not make
# this loadable on iOS 14-17, it would only turn a clean dyld
# refusal into missing-symbol/API failures. The consequence to keep
# in mind: on iOS < 18 the bundled libmcmetal.dylib cannot load, so
# the substitution site must not hand it out there -- that guard
# belongs in amethystMcmetalPath (Natives/main_hook.swift), called
# from hooked_dlopen (Natives/SwiftInterop.c), not here; this
# Makefile only builds and bundles the library. CoreGraphics is
# linked explicitly because McMetal.swift imports it (CGSize /
# CGMainDisplayID) instead of relying on a transitive link.
dep_mcmetal:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/libmcmetal.dylib; then echo '[Amethyst] dep_mcmetal cached, skipping'; else $(MAKE) dep_mcmetal_real || { echo '[Amethyst] dep_mcmetal FAILED'; exit 1; }; fi

dep_mcmetal_real:
	echo '[Amethyst v$(VERSION)] dep_mcmetal - start'
	mkdir -p $(WORKINGDIR)
	cd $(SOURCEDIR)/Natives/external/mcmetal && \
	xcrun --sdk iphoneos clang -O2 -Wall -arch arm64 -isysroot "$(SDKPATH)" -miphoneos-version-min=18.0 -c lodmesh.c -o $(WORKINGDIR)/lodmesh.o && \
	xcrun --sdk iphoneos clang -O2 -Wall -arch arm64 -isysroot "$(SDKPATH)" -miphoneos-version-min=18.0 -c lodnoise.c -o $(WORKINGDIR)/lodnoise.o && \
	xcrun --sdk iphoneos clang -O2 -Wall -arch arm64 -isysroot "$(SDKPATH)" -miphoneos-version-min=18.0 -c McMetalShims.c -o $(WORKINGDIR)/McMetalShims.o && \
	xcrun --sdk iphoneos swiftc \
		-target arm64-apple-ios18.0 -sdk "$(SDKPATH)" -O -swift-version 5 -parse-as-library \
		-module-name McMetal \
		-emit-library -o $(WORKINGDIR)/libmcmetal.dylib \
		-Xlinker -install_name -Xlinker @rpath/libmcmetal.dylib \
		-framework Foundation -framework Metal -framework QuartzCore -framework CoreVideo -framework CoreGraphics \
		McMetalTypes.swift McMetal.swift McOwn.swift McLod.swift LodSeam.swift McCap.swift Rec.swift \
		$(WORKINGDIR)/lodmesh.o $(WORKINGDIR)/lodnoise.o $(WORKINGDIR)/McMetalShims.o || exit 1
	echo '[Amethyst v$(VERSION)] dep_mcmetal - end'

dep_ame_vulkan:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/libame_vulkan.dylib; then echo '[Amethyst] dep_ame_vulkan cached, skipping'; else $(MAKE) dep_ame_vulkan_real || { echo '[Amethyst] dep_ame_vulkan FAILED'; exit 1; }; fi

dep_ame_vulkan_real:
	echo '[Amethyst v$(VERSION)] dep_ame_vulkan - start'
	mkdir -p $(WORKINGDIR)
	xcrun --sdk iphoneos clang \
		-O2 -Wall -Wextra -Werror -arch arm64 -isysroot "$(SDKPATH)" -miphoneos-version-min=17.0 \
		-fvisibility=default -dynamiclib -install_name @rpath/libame_vulkan.dylib \
		-o $(WORKINGDIR)/libame_vulkan.dylib \
		$(SOURCEDIR)/Natives/ctxbridges/vk_loader_shim.c || exit 1
	echo '[Amethyst v$(VERSION)] dep_ame_vulkan - end'

assets:
	echo '[Amethyst v$(VERSION)] assets - start'
	if [ '$(IOS)' = '0' ] && [ '$(DETECTPLAT)' = 'Darwin' ]; then \
		mkdir -p $(WORKINGDIR)/AngelAuraAmethyst.app/Base.lproj; \
		python3 $(SOURCEDIR)/scripts/generate-alt-icons.py || exit 1; \
		xcrun actool $(SOURCEDIR)/Natives/Assets.xcassets \
			--compile $(SOURCEDIR)/Natives/resources \
			--platform iphoneos \
			--minimum-deployment-target 14.0 \
			--app-icon AppIcon-Light \
			--include-all-app-icons \
			--output-partial-info-plist /dev/null || exit 1; \
	else \
		echo 'Due to the required tools not being available, you cannot compile the extras for Angel Aura Amethyst with an iOS device.'; \
	fi
	echo '[Amethyst v$(VERSION)] assets - end'

dep_lwjgl343:
	echo '[Amethyst v$(VERSION)] dep_lwjgl343 - start'
	mkdir -p $(SOURCEDIR)/JavaApp/libs/lwjgl-3.4.3
	@for f in $(SOURCEDIR)/JavaApp/libs/lwjgl-3.4.3/*.jar; do \
		if [ -f "$$f" ] && ! python3 $(SOURCEDIR)/scripts/check-cached-artifact.py "$$f"; then rm -f "$$f"; fi; \
	done
	for m in $(LWJGL343_MODULES); do \
		v=$(LWJGL343_VERSION); \
		if [ "$$m" = 'lwjgl-freetype' ]; then v=$(LWJGL343_FREETYPE_VERSION); fi; \
		if [ ! -s $(SOURCEDIR)/JavaApp/libs/lwjgl-3.4.3/$$m.jar ]; then curl -fsSL -o $(SOURCEDIR)/JavaApp/libs/lwjgl-3.4.3/$$m.jar "https://libraries.minecraft.net/org/lwjgl/$$m/$$v/$$m-$$v.jar" || exit 1; fi; \
	done
	for m in lwjgl-glfw lwjgl-nanovg lwjgl-tinyfd; do \
		cp $(SOURCEDIR)/JavaApp/libs/lwjgl-3.4.1/$$m.jar $(SOURCEDIR)/JavaApp/libs/lwjgl-3.4.3/ || exit 1; \
	done
	echo '[Amethyst v$(VERSION)] dep_lwjgl343 - end'

dep_jna:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/libjnidispatch.dylib $(WORKINGDIR)/libjnidispatch.jnilib; then echo '[Amethyst] dep_jna cached, skipping'; else $(MAKE) dep_jna_real || { echo '[Amethyst] dep_jna FAILED'; exit 1; }; fi

dep_jna_real:
	echo '[Amethyst v$(VERSION)] dep_jna - start'
	mkdir -p $(WORKINGDIR)/jna
	cd $(WORKINGDIR)/jna && curl -fsSL -o jna.jar '$(JNA_JAR_URL)' || exit 1
	cd $(WORKINGDIR)/jna && unzip -o -q jna.jar 'com/sun/jna/darwin-aarch64/libjnidispatch.jnilib' || exit 1
	cp $(WORKINGDIR)/jna/com/sun/jna/darwin-aarch64/libjnidispatch.jnilib $(WORKINGDIR)/libjnidispatch.dylib || exit 1
	install_name_tool -id '@rpath/libjnidispatch.dylib' $(WORKINGDIR)/libjnidispatch.dylib || exit 1
	install_name_tool -change /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation /System/Library/Frameworks/Foundation.framework/Foundation $(WORKINGDIR)/libjnidispatch.dylib || exit 1
	$(call METHOD_CHANGE_PLAT,2,$(WORKINGDIR)/libjnidispatch.dylib)
	cp $(WORKINGDIR)/libjnidispatch.dylib $(WORKINGDIR)/libjnidispatch.jnilib || exit 1
	rm -rf $(WORKINGDIR)/jna
	echo '[Amethyst v$(VERSION)] dep_jna - end'

dep_dh:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/$(ZSTD_JNI_LIB) $(WORKINGDIR)/$(DH_SQLITE_LIB) $(WORKINGDIR)/$(DH_LZ4_LIB); then echo '[Amethyst] dep_dh cached, skipping'; else $(MAKE) dep_dh_real || { echo '[Amethyst] dep_dh FAILED'; exit 1; }; fi

dep_dh_real:
	echo '[Amethyst v$(VERSION)] dep_dh - start'
	mkdir -p $(WORKINGDIR)/dh
	cd $(WORKINGDIR)/dh && curl -fsSL -o dh.jar '$(DH_JAR_URL)' || exit 1
	cd $(WORKINGDIR)/dh && unzip -o -q dh.jar 'darwin/aarch64/$(ZSTD_JNI_LIB)' || exit 1
	cd $(WORKINGDIR)/dh && unzip -o -q dh.jar 'dh_sqlite/native/Mac/aarch64/libsqlitejdbc.dylib' || exit 1
	cd $(WORKINGDIR)/dh && unzip -o -q dh.jar 'DistantHorizons/libraries/jpountz/util/darwin/aarch64/liblz4-java.dylib' || exit 1
	cp $(WORKINGDIR)/dh/darwin/aarch64/$(ZSTD_JNI_LIB) $(WORKINGDIR)/$(ZSTD_JNI_LIB) || exit 1
	cp $(WORKINGDIR)/dh/dh_sqlite/native/Mac/aarch64/libsqlitejdbc.dylib $(WORKINGDIR)/$(DH_SQLITE_LIB) || exit 1
	cp $(WORKINGDIR)/dh/DistantHorizons/libraries/jpountz/util/darwin/aarch64/liblz4-java.dylib $(WORKINGDIR)/$(DH_LZ4_LIB) || exit 1
	for f in $(ZSTD_JNI_LIB) $(DH_SQLITE_LIB) $(DH_LZ4_LIB); do \
		install_name_tool -id "@rpath/$$f" $(WORKINGDIR)/$$f || exit 1; \
		$(call METHOD_CHANGE_PLAT,2,$(WORKINGDIR)/$$f); \
	done
	rm -rf $(WORKINGDIR)/dh
	echo '[Amethyst v$(VERSION)] dep_dh - end'

dep_voicechat:
	@if python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(addprefix $(WORKINGDIR)/,$(VOICECHAT_LIBS)); then echo '[Amethyst] dep_voicechat cached, skipping'; else $(MAKE) dep_voicechat_real || { echo '[Amethyst] dep_voicechat FAILED'; exit 1; }; fi

dep_voicechat_real:
	echo '[Amethyst v$(VERSION)] dep_voicechat - start'
	mkdir -p $(WORKINGDIR)/voicechat
	for spec in "opus4j $(OPUS4J_COMMIT)" "rnnoise4j $(RNNOISE4J_COMMIT)" "speex4j $(SPEEX4J_COMMIT)" "lame4j $(LAME4J_COMMIT)"; do \
		set -- $$spec; name=$$1; commit=$$2; \
		src=$(WORKINGDIR)/voicechat/$$name; \
		if [ ! -d "$$src/.git" ]; then \
			mkdir -p "$$src" && cd "$$src" && git init -q && \
			git remote add origin https://github.com/henkelmax/$$name.git && \
			git fetch -q --depth 1 origin $$commit && git checkout -q FETCH_HEAD || exit 1; \
		fi; \
		if [ "$$name" = "lame4j" ]; then \
			# upstream fetches minimp3 from master; pin it to the commit lame4j records \
			sed -i.bak 's/GIT_TAG master/GIT_TAG afb604c06bc8beb145fecd42c0ceb5bda8795144/' $$src/native/CMakeLists.txt || exit 1; \
		fi; \
		if [ "$$name" = "rnnoise4j" ]; then \
			# upstream copies rnnoise_data_little.h out of the model archive, \
			# which only contains rnnoise_data.h; the build dies on the copy \
			sed -i.bak 's/rnnoise_data_little\.h/rnnoise_data.h/' $$src/native/CMakeLists.txt || exit 1; \
		fi; \
		mkdir -p $$src/build-ios; \
		if [ "$$name" = "rnnoise4j" ]; then \
			# the model archive download truncates easily and cmake's \
			# file(DOWNLOAD) has no retry; fetch it resumably first, cmake \
			# then sees the hash-matching file and skips its own download \
			curl -fL --retry 5 --retry-all-errors -C - -o $$src/build-ios/rnnoise_data.tar.gz \
				https://media.xiph.org/rnnoise/models/rnnoise_data-0b50c45.tar.gz || exit 1; \
		fi; \
		cd $$src/build-ios && cmake \
			-DCMAKE_BUILD_TYPE=Release \
			-DCMAKE_CROSSCOMPILING=true \
			-DCMAKE_SYSTEM_NAME=Darwin \
			-DCMAKE_SYSTEM_PROCESSOR=aarch64 \
			-DCMAKE_OSX_SYSROOT="$(SDKPATH)" \
			-DCMAKE_OSX_ARCHITECTURES=arm64 \
			-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
			-DCMAKE_C_FLAGS="-arch arm64" \
			-DBUILD_SHARED_LIBS=OFF \
			-DCMAKE_POSITION_INDEPENDENT_CODE=ON \
			-DOPUS_BUILD_SHARED_LIBRARY=OFF \
			-DOPUS_BUILD_TESTING=OFF \
			-DOPUS_BUILD_PROGRAMS=OFF \
			../native || exit 1; \
		cmake --build $$src/build-ios --config Release -j$(JOBS) || exit 1; \
		cp $$src/build-ios/lib$$name.dylib $(WORKINGDIR)/lib$$name.dylib || exit 1; \
		install_name_tool -id "@rpath/lib$$name.dylib" $(WORKINGDIR)/lib$$name.dylib || exit 1; \
		ldid -S $(WORKINGDIR)/lib$$name.dylib || exit 1; \
		test -s $(WORKINGDIR)/lib$$name.dylib || exit 1; \
	done
	echo '[Amethyst v$(VERSION)] dep_voicechat - end'

stikjit: native
ifeq ($(BUILTIN_STIKJIT),1)
	bash $(SOURCEDIR)/scripts/build-stikjit-helper.sh build $(SOURCEDIR) $(WORKINGDIR) "$(SDKPATH)" $(CMAKE_BUILD_TYPE)
	bash $(SOURCEDIR)/scripts/build-ondevice-pairing.sh build $(SOURCEDIR) $(WORKINGDIR) "$(SDKPATH)" $(CMAKE_BUILD_TYPE)
endif

dep_sidesign:
	@if [ "$$(uname -s)" = "Darwin" ]; then bash $(SOURCEDIR)/scripts/build-sidesign-bridge.sh $(SOURCEDIR) $(WORKINGDIR) "$(SDKPATH)"; else echo '[Amethyst] skipping SideSign bridge build outside macOS'; fi

dep_metallum:
	echo '[Amethyst v$(VERSION)] dep_metallum - start'
	mkdir -p $(WORKINGDIR)/metallum
	@for f in metallum_agent.jar MetalUniversal-1.0.4.jar libmetallum.dylib libmetallum_iris.dylib libspvc.dylib libglslang.dylib; do \
		if [ -f $(WORKINGDIR)/metallum/$$f ] && ! python3 $(SOURCEDIR)/scripts/check-cached-artifact.py $(WORKINGDIR)/metallum/$$f; then rm -f $(WORKINGDIR)/metallum/$$f; fi; \
	done
	@if [ ! -s $(WORKINGDIR)/metallum/metallum_agent.jar ]; then curl -fsSL --retry 3 -o $(WORKINGDIR)/metallum/metallum_agent.jar '$(METALLUM_BASE)/JavaApp/libs/others/metallum_agent.jar' || exit 1; fi
	@if [ ! -s $(WORKINGDIR)/metallum/MetalUniversal-1.0.4.jar ]; then curl -fsSL --retry 3 -o $(WORKINGDIR)/metallum/MetalUniversal-1.0.4.jar '$(METALLUM_BASE)/Natives/resources/mods_preload/MetalUniversal-1.0.4.jar' || exit 1; fi
	@if [ ! -s $(WORKINGDIR)/metallum/libmetallum.dylib ]; then curl -fsSL --retry 3 -o $(WORKINGDIR)/metallum/libmetallum.dylib '$(METALLUM_BASE)/Natives/resources/Frameworks/libmetallum.dylib' || exit 1; fi
	@if [ ! -s $(WORKINGDIR)/metallum/libmetallum_iris.dylib ]; then curl -fsSL --retry 3 -o $(WORKINGDIR)/metallum/libmetallum_iris.dylib '$(METALLUM_BASE)/Natives/resources/Frameworks/libmetallum_iris.dylib' || exit 1; fi
	@if [ ! -s $(WORKINGDIR)/metallum/libspvc.dylib ]; then curl -fsSL --retry 3 -o $(WORKINGDIR)/metallum/libspvc.dylib '$(METALLUM_BASE)/Natives/resources/Frameworks/libspvc.dylib' || exit 1; fi
	# libglslang: GLSL -> SPIR-V for the Fabric 26.4.1 Iris bridge mod
	# (shaderpacks). The bridge jar bundles no natives and resolves the
	# glslang C API from symbols already loaded in the launcher process,
	# so JavaLauncher pre-dlopens this copy RTLD_GLOBAL. Adding it here
	# is safe against the CI deps cache: every workflow's deps cache key
	# hashes this Makefile, so a cached metallum dir without libglslang
	# is never restored for a Makefile that expects it.
	@if [ ! -s $(WORKINGDIR)/metallum/libglslang.dylib ]; then curl -fsSL --retry 3 -o $(WORKINGDIR)/metallum/libglslang.dylib '$(METALLUM_BASE)/Natives/resources/Frameworks/libglslang.dylib' || exit 1; fi
	for f in metallum_agent.jar MetalUniversal-1.0.4.jar libmetallum.dylib libmetallum_iris.dylib libspvc.dylib libglslang.dylib; do \
		test -s $(WORKINGDIR)/metallum/$$f || exit 1; \
	done
	# The upstream agent rewrites RenderSystem.initRenderer on 26.2 and
	# stores a MetalDevice in the frontend GpuDevice field, which dies
	# with a VerifyError. Patch the jar so every 26.x skips that rewrite
	# and activates Metal through the backend list (see the script).
	python3 $(SOURCEDIR)/scripts/patch-metallum-agent.py $(WORKINGDIR)/metallum/metallum_agent.jar || exit 1
	echo '[Amethyst v$(VERSION)] dep_metallum - end'

dep_zink_harmonise:
	@if [ "$$GITHUB_ACTIONS" = "true" ]; then bash scripts/build-harmonise-libosmesa.sh; else echo '[Amethyst] skipping harmonise zink build outside CI'; fi

# The payload prerequisites share $(WORKINGDIR) (the native cmake build dir
# is Natives/build itself and every dep writes dylibs or subdirs into it) and
# Natives/resources (assets + harmonise). Running them under the workflow's
# make -j raced those writes and the build died with a silent exit 2 right
# after dep_mobilegl (Intel #9, macOS 27 #33). Serialize this target's
# prerequisites; each dep still parallelizes internally with -j$(JOBS).
.NOTPARALLEL: payload
payload: native dep_mg dep_mobilegl dep_mcmetal dep_ame_vulkan dep_jna dep_dh dep_voicechat dep_metallum dep_zink_harmonise java jre assets stikjit
	echo '[Amethyst v$(VERSION)] payload - start'
	$(call METHOD_DIRCHECK,$(WORKINGDIR)/AngelAuraAmethyst.app/libs)
	$(call METHOD_DIRCHECK,$(WORKINGDIR)/AngelAuraAmethyst.app/libs_caciocavallo)
	$(call METHOD_DIRCHECK,$(WORKINGDIR)/AngelAuraAmethyst.app/libs_caciocavallo17)
	cp -R $(SOURCEDIR)/Natives/resources/en.lproj/LaunchScreen.storyboardc $(WORKINGDIR)/AngelAuraAmethyst.app/Base.lproj/ || exit 1
	cp -R $(SOURCEDIR)/Natives/resources/* $(WORKINGDIR)/AngelAuraAmethyst.app/ || exit
	# A "-clean" LWJGL variant shares the same-numbered natives (see
	# lwjgl_versions.txt); materialise its Frameworks subfolder from them so
	# java.library.path and the fat jar stay in their own folder and the
	# shimmed jar can never shadow the clean one on the classpath.
	for sub in $(LWJGL_SUBS); do \
		case "$$sub" in *clean) \
			base=$${sub%clean}; \
			if [ ! -d "$(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/$$sub" ]; then \
				cp -R "$(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/$$base" "$(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/$$sub" || exit 1; \
			fi;; \
		esac; \
	done
	for sub in $(LWJGL_SUBS); do \
		d=$(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/$$sub; \
		[ -d "$$d" ] || continue; \
		if [ -f "$$d/libSDL3.dylib" ]; then cp "$$d/libSDL3.dylib" "$$d/libSDL3_controlify.dylib" || exit 1; fi; \
		for f in "$$d"/*.dylib; do \
			install_name_tool -id "@rpath/$$sub/$$(basename "$$f")" "$$f" || exit 1; \
		done; \
	done
	cp $(WORKINGDIR)/*.dylib $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/ || exit 1
	cp -R $(WORKINGDIR)/sidesign/MemoryLimitBridge.framework $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/ || exit 1
	cp $(WORKINGDIR)/libjnidispatch.jnilib $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/ || exit 1
ifeq ($(BUILTIN_STIKJIT),1)
	bash $(SOURCEDIR)/scripts/build-stikjit-helper.sh embed $(SOURCEDIR) $(WORKINGDIR)
	bash $(SOURCEDIR)/scripts/build-ondevice-pairing.sh embed $(SOURCEDIR) $(WORKINGDIR)
else
	rm -rf $(WORKINGDIR)/AngelAuraAmethyst.app/PlugIns/AmethystJITHelper.appex $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/StikJIT.framework $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/AmethystPairing.framework
endif
	cp -R $(SOURCEDIR)/JavaApp/libs/others/* $(WORKINGDIR)/AngelAuraAmethyst.app/libs/ || exit 1
	cp $(WORKINGDIR)/metallum/metallum_agent.jar $(WORKINGDIR)/AngelAuraAmethyst.app/libs/ || exit 1
	mkdir -p $(WORKINGDIR)/AngelAuraAmethyst.app/mods_preload || exit 1
	cp $(WORKINGDIR)/metallum/MetalUniversal-1.0.4.jar $(WORKINGDIR)/AngelAuraAmethyst.app/mods_preload/ || exit 1
	# Fabric 26.4.1 Iris bridge mod, committed in-repo (see METALLUM_COMMIT
	# note above). The cp -R of Natives/resources already carried it into
	# the app; copy explicitly with a size guard so a missing/empty jar
	# fails the build instead of shipping a launcher that warns at launch.
	test -s $(SOURCEDIR)/Natives/resources/mods_preload/MetalUniversal-1.0.2+mc26.4.1.jar || exit 1
	cp $(SOURCEDIR)/Natives/resources/mods_preload/MetalUniversal-1.0.2+mc26.4.1.jar $(WORKINGDIR)/AngelAuraAmethyst.app/mods_preload/ || exit 1
	cp $(WORKINGDIR)/metallum/libmetallum.dylib $(WORKINGDIR)/metallum/libmetallum_iris.dylib $(WORKINGDIR)/metallum/libspvc.dylib $(WORKINGDIR)/metallum/libglslang.dylib $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/ || exit 1
	python3 $(SOURCEDIR)/scripts/patch-metallum-textures.py $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks || exit 1
	# The metallum dylibs arrive adhoc-signed by upstream, and that signature
	# is rejected on device (dlopen: code signature invalid, MetalNativeBridge
	# falls back to extracting its jar copy into tmp, which iOS also refuses).
	# Give them the same treatment as the LWJGL natives above: @rpath install
	# name, then a fresh ldid adhoc signature, before the bundle is signed.
	for f in libmetallum.dylib libmetallum_iris.dylib libspvc.dylib libglslang.dylib; do \
		install_name_tool -id "@rpath/$$f" $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/$$f || exit 1; \
		ldid -S $(WORKINGDIR)/AngelAuraAmethyst.app/Frameworks/$$f || exit 1; \
	done
	for sub in $(LWJGL_SUBS); do mkdir -p $(WORKINGDIR)/AngelAuraAmethyst.app/libs/$$sub || exit 1; done
	$(call METHOD_LWJGL_JARS,cp,$(WORKINGDIR)/AngelAuraAmethyst.app)
	cp -R $(SOURCEDIR)/JavaApp/libs/caciocavallo/* $(WORKINGDIR)/AngelAuraAmethyst.app/libs_caciocavallo || exit 1
	cp -R $(SOURCEDIR)/JavaApp/libs/caciocavallo17/* $(WORKINGDIR)/AngelAuraAmethyst.app/libs_caciocavallo17 || exit 1
	$(call METHOD_DIRCHECK,$(OUTPUTDIR)/Payload)
	cp -R $(WORKINGDIR)/AngelAuraAmethyst.app $(OUTPUTDIR)/Payload
	if [ '$(SLIMMED_ONLY)' != '1' ]; then \
		cp -R $(OUTPUTDIR)/java_runtimes $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app; \
	fi
	ldid -S $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app; \
	if [ '$(TROLLSTORE_JIT_ENT)' == '1' ]; then \
		ldid -S$(SOURCEDIR)/entitlements.trollstore.xml $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app/AngelAuraAmethyst; \
	elif [ '$(PLATFORM)' == '6' ]; then \
		ldid -S$(SOURCEDIR)/entitlements.codesign.xml $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app/AngelAuraAmethyst; \
	else \
		ldid -S$(SOURCEDIR)/entitlements.sideload.xml $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app/AngelAuraAmethyst; \
	fi
	chmod -R 755 $(OUTPUTDIR)/Payload
	if [ '$(PLATFORM)' != '2' ]; then \
		$(call METHOD_MACHO,$(OUTPUTDIR)/Payload/AngelAuraAmethyst.app,$(call METHOD_CHANGE_PLAT,$(PLATFORM),$$file)); \
		$(call METHOD_MACHO,$(OUTPUTDIR)/java_runtimes,$(call METHOD_CHANGE_PLAT,$(PLATFORM),$$file)); \
	fi
	python3 $(SOURCEDIR)/scripts/check-bundle-deps.py '$(OUTPUTDIR)/Payload/AngelAuraAmethyst.app' || exit 1
	echo '[Amethyst v$(VERSION)] payload - end'

deploy:
	echo '[Amethyst v$(VERSION)] deploy - start'
	cd $(OUTPUTDIR); \
	if [ '$(IOS)' = '1' ]; then \
		ldid -S $(WORKINGDIR)/AngelAuraAmethyst.app || exit 1; \
		ldid -S$(SOURCEDIR)/entitlements.trollstore.xml $(WORKINGDIR)/AngelAuraAmethyst.app/AngelAuraAmethyst || exit 1; \
		sudo mv $(WORKINGDIR)/*.dylib $(PREFIX)Applications/AngelAuraAmethyst.app/Frameworks/ || exit 1; \
		sudo mv $(WORKINGDIR)/AngelAuraAmethyst.app/AngelAuraAmethyst $(PREFIX)Applications/AngelAuraAmethyst.app/AngelAuraAmethyst || exit 1; \
		for sub in $(LWJGL_SUBS); do sudo mkdir -p $(PREFIX)Applications/AngelAuraAmethyst.app/libs/$$sub || exit 1; done; \
		$(call METHOD_LWJGL_JARS,sudo mv,$(PREFIX)Applications/AngelAuraAmethyst.app); \
		cd $(PREFIX)Applications/AngelAuraAmethyst.app/Frameworks || exit 1; \
		sudo chown -R 501:501 $(PREFIX)Applications/AngelAuraAmethyst.app/* || exit 1; \
	elif [ '$(IOS)' = '0' ] && [ '$(DETECTPLAT)' = 'Darwin' ]; then \
		if [ '$(PLATFORM)' != '2' ] || [ '$(TEAMID)' = '-1' ] || [ '$(SIGNING_TEAMID)' = '-1' ] || [ '$(PROVISIONING)' = '-1' ]; then \
			echo 'Configuration not supported for deploy recipe.'; \
		else \
			$(call METHOD_PACKAGE); \
			if [ '$(SLIMMED_ONLY)' = '0' ]; then \
				open $(OUTPUTDIR)/org.angelauramc.amethyst-$(VERSION)-$(PLATFORM_NAME).ipa; \
			else \
				open $(OUTPUTDIR)/org.angelauramc.amethyst.slimmed-$(VERSION)-$(PLATFORM_NAME).ipa; \
			fi; \
		fi \
	else \
		echo 'Device not supported for deploy recipe.'; \
	fi
	echo '[Amethyst v$(VERSION)] deploy - end'

package: payload
	echo '[Amethyst v$(VERSION)] package - start'
	if [ '$(TEAMID)' != '-1' ] && [ '$(SIGNING_TEAMID)' != '-1' ] && [ -f '$(PROVISIONING)' ] && [ '$(DETECTPLAT)' = 'Darwin' ]; then \
		printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n	<key>application-identifier</key>\n	<string>$(TEAMID).org.angelauramc.amethyst</string>\n	<key>com.apple.developer.team-identifier</key>\n	<string>$(TEAMID)</string>\n	<key>get-task-allow</key>\n	<true/>\n	<key>keychain-access-groups</key>\n	<array>\n	<string>$(TEAMID).*</string>\n	<string>com.apple.token</string>\n	</array>\n	<key>com.apple.developer.kernel.extended-virtual-addressing</key>\n	<true/>\n	<key>com.apple.developer.kernel.increased-memory-limit</key>\n	<true/>\n</dict>\n</plist>' > entitlements.codesign.xml; \
		rm -rf entitlements.codesign.xml; \
	else \
		echo 'Skipped codesigning. If not intentional, check your variables.'; \
	fi
	cd $(OUTPUTDIR); \
	$(call METHOD_PACKAGE); \
	zip --symlinks -r $(OUTPUTDIR)/java_runtimes.zip java_runtimes; \
	echo '[Amethyst v$(VERSION)] package - end'
	
dsym: payload
	echo '[Amethyst v$(VERSION)] dsym - start'
	dsymutil --arch arm64 $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app/AngelAuraAmethyst; \
	rm -rf $(OUTPUTDIR)/AngelAuraAmethyst.dSYM; \
	mv $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app/AngelAuraAmethyst.dSYM $(OUTPUTDIR)/AngelAuraAmethyst.dSYM
	echo '[Amethyst v$(VERSION)] dsym - end'
	
codesign:
	echo '[Amethyst v$(VERSION)] codesign - start'
	cp '$(PROVISIONING)' $(OUTPUTDIR)/Payload/AngelAuraAmethyst.app/embedded.mobileprovision
	$(call METHOD_MACHO,$(OUTPUTDIR)/Payload/AngelAuraAmethyst.app,$(call METHOD_CODESIGN,$(SIGNING_TEAMID),$$file))
	$(call METHOD_MACHO,$(OUTPUTDIR)/java_runtimes,$(call METHOD_CODESIGN,$(SIGNING_TEAMID),$$file))
	echo '[Amethyst v$(VERSION)] codesign - end'

clean:
	echo '[Amethyst v$(VERSION)] clean - start'
	rm -rf $(WORKINGDIR)
	rm -rf JavaApp/build
	rm -rf $(OUTPUTDIR)
	echo '[Amethyst v$(VERSION)] clean - end'

.PHONY: all clean check native java jre package dsym deploy help stikjit
