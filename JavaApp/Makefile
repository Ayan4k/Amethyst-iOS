SHELL := /bin/bash
.SHELLFLAGS = -ec

# Prerequisite variables
SOURCEDIR := src
OUTPUTDIR := build

SOURCES := $(shell find $(SOURCEDIR) -type f -name '*.java')
CLASSES := $(SOURCES:$(SOURCEDIR)/%.java=$(OUTPUTDIR)/%.class)

TARGETS := $(shell find $(SOURCEDIR) -mindepth 1 -maxdepth 1 -type d)
TARGETS := $(filter-out $(OUTPUTDIR)/lwjgl.jar,$(TARGETS:$(SOURCEDIR)/%=$(OUTPUTDIR)/%.jar))

# Bundled LWJGL versions come from the same list JavaLauncher reads at runtime,
# oldest first. Each one needs JavaApp/libs/lwjgl-<version>.
LWJGL_MANIFEST := ../Natives/resources/lwjgl_versions.txt
LWJGL_VERSIONS := $(shell awk '/^[ \t]*\#/ {next} NF {print $$1}' $(LWJGL_MANIFEST))
LWJGL_SDL_VERSIONS := $(shell awk '/^[ \t]*\#/ {next} {for (i = 3; i <= NF; i++) if ($$i == "sdl") print $$1}' $(LWJGL_MANIFEST))
LWJGL2_VERSIONS := $(shell awk '/^[ \t]*\#/ {next} {for (i = 3; i <= NF; i++) if ($$i == "lwjgl2") print $$1}' $(LWJGL_MANIFEST))
ifeq ($(LWJGL_VERSIONS),)
$(error No LWJGL versions found in $(LWJGL_MANIFEST))
endif
LWJGL_JARS := $(LWJGL_VERSIONS:%=$(OUTPUTDIR)/lwjgl-%.jar)

# Add all jars to classpath and allow compiling with private API.
# This remains the normal classpath for the existing launcher and
# LWJGL 3.3.3 sources.
JCFLAGS := -cp "$(subst $() $(),:,$(wildcard $(SOURCEDIR)/*/):$(wildcard libs/*/*.jar))" -XDignore.symbol.file -implicit:none

# SDL3 sources must compile against the core of the newest build that ships SDL.
# Do NOT include the older lwjgl dirs here, otherwise their
# org.lwjgl.system.Configuration/JNI classes can shadow the newer APIs.
SDL_VERSION := $(lastword $(LWJGL_SDL_VERSIONS))
SDL_JCFLAGS := -cp "$(subst $() $(),:,$(wildcard $(SOURCEDIR)/*/):$(wildcard libs/lwjgl-$(SDL_VERSION)/*.jar))" -XDignore.symbol.file -implicit:none

all: $(TARGETS) $(LWJGL_JARS)

# Sometimes the CI produces empty class file resulting in broken jar, so we check and abort here
check_empty_classes:
	@set -e
	@echo "Checking for empty class files"
	$(eval EMPTY_CLASSES := $(shell find $(OUTPUTDIR) -name '*.class' -size 0))
	@if [ -n "$(EMPTY_CLASSES)" ]; then \
		echo "Error: found empty class files in $@: $(EMPTY_CLASSES)"; \
		exit 1; \
	fi

# Rules for building java class
$(CLASSES): $(OUTPUTDIR)/%.class: $(SOURCEDIR)/%.java
	@set -e
	$(eval TARGET=$(word 2, $(subst /, ,$@)))
	@mkdir -p $(OUTPUTDIR)/classes
	@mkdir -p $(dir $@)
	@echo "Compiling $<"
	@if [[ "$<" == $(SOURCEDIR)/lwjgl/org/lwjgl/sdl/* ]]; then \
		echo "Using LWJGL $(SDL_VERSION) classpath for SDL3: $<"; \
		$(BOOTJDK)/javac $(SDL_JCFLAGS) -d $(OUTPUTDIR)/classes $<; \
	else \
		$(BOOTJDK)/javac $(JCFLAGS) -d $(OUTPUTDIR)/classes $<; \
	fi
	@cp $(@:$(OUTPUTDIR)/$(TARGET)/%.class=$(OUTPUTDIR)/classes/%*.class) $(dir $@)/

$(OUTPUTDIR)/launcher.jar: $(CLASSES) check_empty_classes
	@set -e
	@echo "Creating $@"
	@$(BOOTJDK)/jar -cf $@ -C $(basename $@) .
	@echo "Compiling DH connector coremod against Forge stubs"
	@mkdir -p $(OUTPUTDIR)/tweaker-classes
	@$(BOOTJDK)/javac -cp tweaker-stubs -d $(OUTPUTDIR)/tweaker-classes tweaker/net/kdt/pojavlaunch/DhConnectorCorePlugin.java
	@cp $(OUTPUTDIR)/tweaker-classes/net/kdt/pojavlaunch/DhConnectorCorePlugin.class $(OUTPUTDIR)/tweaker-classes/net/kdt/pojavlaunch/DhConnectorCorePlugin.classdata
	@$(BOOTJDK)/jar -uf $@ -C $(OUTPUTDIR)/tweaker-classes net/kdt/pojavlaunch/DhConnectorCorePlugin.classdata
	@$(BOOTJDK)/jar -tf $@ | grep -Fx 'net/kdt/pojavlaunch/DhConnectorCorePlugin.classdata'
	@if $(BOOTJDK)/jar -tf $@ | grep -Fxq 'net/kdt/pojavlaunch/DhConnectorCorePlugin.class'; then echo "Coremod must ship as .classdata, not .class (no launcher classloader may define it)"; exit 1; fi
	@if $(BOOTJDK)/jar -tf $@ | grep -q '^net/minecraft/launchwrapper/'; then echo "LaunchWrapper stubs must not ship in launcher.jar"; exit 1; fi
	@if $(BOOTJDK)/jar -tf $@ | grep -q '^net/minecraftforge/'; then echo "Forge stubs must not ship in launcher.jar"; exit 1; fi

# one fat jar per bundled version: its lwjgl jars plus our classes from src/lwjgl.
# A "-clean" version (see lwjgl_versions.txt) is built from the same-numbered
# jar folder minus the lwjglx layer, and never gets the gl32compat overlay
# below (that overlay is gated on the lwjgl2 feature, which clean lacks).
define LWJGL_JAR_RULE
$$(OUTPUTDIR)/lwjgl-$(1).jar: $$(CLASSES) check_empty_classes
	@set -e
	@echo "Creating $$@"
	@mkdir -p $$(OUTPUTDIR)/lwjgl_lib_$(1)
	@cd $$(OUTPUTDIR)/lwjgl_lib_$(1) && find ../../libs/lwjgl-$(patsubst %-clean,%,$(1)) -name 'lwjgl*.jar' ! -name 'lwjgl-lwjglx.jar' -exec $$(BOOTJDK)/jar -xf {} \; ; \
	if echo " $(LWJGL2_VERSIONS) " | grep -q " $(1) "; then \
		$$(BOOTJDK)/jar -xf ../../libs/lwjgl-$(patsubst %-clean,%,$(1))/lwjgl-lwjglx.jar && \
		python3 ../../scripts/patch-lwjglx-seticon.py org/lwjgl/opengl/Display.class; \
	fi
	@cd $$(OUTPUTDIR)/lwjgl_lib_$(1) && rm -f META-INF/MANIFEST.MF META-INF/*.SF META-INF/*.RSA META-INF/*.DSA
	@cp -R $$(OUTPUTDIR)/lwjgl/. $$(OUTPUTDIR)/lwjgl_lib_$(1)/
	@if echo " $(LWJGL2_VERSIONS) " | grep -q " $(1) "; then \
		rm -rf $$(OUTPUTDIR)/gl32compat && mkdir -p $$(OUTPUTDIR)/gl32compat && \
		$$(BOOTJDK)/javac -nowarn -cp $$(OUTPUTDIR)/lwjgl_lib_$(1) -d $$(OUTPUTDIR)/gl32compat $$(SOURCEDIR)/../gl32compat/org/lwjgl/opengl/GL32.java && \
		cp -R $$(OUTPUTDIR)/gl32compat/. $$(OUTPUTDIR)/lwjgl_lib_$(1)/; \
	fi
	@$$(BOOTJDK)/jar -cf $$@ -C $$(OUTPUTDIR)/lwjgl_lib_$(1) .
endef
$(foreach version,$(LWJGL_VERSIONS),$(eval $(call LWJGL_JAR_RULE,$(version))))

$(OUTPUTDIR)/patchjna_agent.jar: $(CLASSES)
	@set -e
	@mv $(basename $@)/com/sun/jna/Platform.class $(basename $@)/com/sun/jna/Platform.class.patch
	@echo "Creating $@"
	@$(BOOTJDK)/jar -cfm $@ $(SOURCEDIR)/patchjna_agent.txt -C $(basename $@) .

clean:
	rm -rf $(OUTPUTDIR)

.SUFFIXES: .java
.PHONY: all clean
