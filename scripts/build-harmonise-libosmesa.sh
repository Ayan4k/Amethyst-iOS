#!/bin/bash
# Build the harmonise4 Mesa 25.0.7 zink libOSMesa and install it into
# Natives/resources/Frameworks/ before packaging, so a full IPA build
# from branch source contains both the launcher changes and the zink
# fix. Extracted verbatim from zink-mesa25-synthlog-test.yml (the
# GitHub App cannot edit workflow files without workflows permission).
# CI-only: requires a macOS 26+ host (arm64 or Intel; the Mesa build
# cross-compiles to iOS arm64 either way) and fails loudly otherwise,
# so a build can never silently package the stale in-repo libOSMesa.
# Cached per runner.
set -euo pipefail
cache="${RUNNER_TEMP:-/tmp}/harmonise-libOSMesa.8.dylib"
dest="$GITHUB_WORKSPACE/Natives/resources/Frameworks/libOSMesa.8.dylib"
if [[ -f "$cache" ]]; then
  echo "[harmonise] reusing cached libOSMesa from this runner"
  cp "$cache" "$dest"
  exit 0
fi
macos_version="$(sw_vers -productVersion 2>/dev/null || true)"
macos_major="${macos_version%%.*}"
case "$(uname -m)" in arm64|x86_64) ;; *) host_arch_ok=0 ;; esac
if [[ ! "$macos_major" =~ ^[0-9]+$ ]] || (( macos_major < 26 )) || [[ "${host_arch_ok:-1}" != 1 ]]; then
  echo "[harmonise] ERROR: Mesa build needs a macOS 26+ arm64 or Intel runner (got macOS ${macos_version:-unknown} $(uname -m)); refusing to package the stale in-repo libOSMesa" >&2
  exit 1
fi
echo "[harmonise] building Mesa on macOS $macos_version $(uname -m)"
xcodebuild -version
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
work="$RUNNER_TEMP/mesa-ios"
mkdir -p "$work"
cd "$work"
curl -fsSL --retry 3 https://archive.mesa3d.org/mesa-25.0.7.tar.xz -o mesa.tar.xz
printf '%s\n' '592272df3cf01e85e7db300c449df5061092574d099da275d19e97ef0510f8a6  mesa.tar.xz' | shasum -a 256 -c
mvk_commit=5189f8de86ec365860f63bf1da736815cfaea5cd
curl -fsSL --retry 3 "https://codeload.github.com/KhronosGroup/MoltenVK/tar.gz/$mvk_commit" -o mvk.tgz
printf '%s\n' '430ebdd3df90aa398b78576b85a76a18d59da21c6b2d367be62d41f88c98da38  mvk.tgz' | shasum -a 256 -c
tar -xf mesa.tar.xz
tar -xzf mvk.tgz
# Use only the upstream API headers. The app's original MoltenVK binary stays in place.
mkdir -p mvk/include
ln -s "$work/MoltenVK-$mvk_commit/MoltenVK/MoltenVK/API" mvk/include/MoltenVK
cd mesa-25.0.7
patch -p1 -F0 <<'MESA_PATCH'
iOS OSMesa build integration (Mesa MIT license)

OSMesa Zink target and declaration based on the MIT Mesa patches in Madeira
(willfaust/Madeira at fbad430410b4075192166172447c859714726de9).
Use the existing iOS bundle layout for the adjacent MoltenVK dylib.

diff --git a/src/gallium/auxiliary/target-helpers/inline_sw_helper.h b/src/gallium/auxiliary/target-helpers/inline_sw_helper.h
index ddb67b3..1937459 100644
--- a/src/gallium/auxiliary/target-helpers/inline_sw_helper.h
+++ b/src/gallium/auxiliary/target-helpers/inline_sw_helper.h
@@ -29,6 +29,10 @@
 #include "d3d12/d3d12_public.h"
 #endif
 
+#ifdef GALLIUM_ZINK
+#include "zink/zink_public.h"
+#endif
+
 static inline struct pipe_screen *
 sw_screen_create_named(struct sw_winsys *winsys, const char *driver)
 {
diff --git a/src/gallium/drivers/zink/zink_screen.c b/src/gallium/drivers/zink/zink_screen.c
index bc0cc58..3ae1eec 100644
--- a/src/gallium/drivers/zink/zink_screen.c
+++ b/src/gallium/drivers/zink/zink_screen.c
@@ -72,7 +72,7 @@ bool zink_tracing = false;
 #else
 #include <unistd.h>
 #if DETECT_OS_APPLE
-#define VK_LIBNAME "libvulkan.1.dylib"
+#define VK_LIBNAME "@loader_path/libMoltenVK.dylib"
 #elif DETECT_OS_ANDROID
 #define VK_LIBNAME "libvulkan.so"
 #else
diff --git a/src/gallium/targets/osmesa/meson.build b/src/gallium/targets/osmesa/meson.build
index 3c37161..a86b452 100644
--- a/src/gallium/targets/osmesa/meson.build
+++ b/src/gallium/targets/osmesa/meson.build
@@ -22,6 +22,11 @@ osmesa_def = custom_target(
   command : gen_vs_module_defs_normal_command,
 )
 
+osmesa_drivers = [driver_swrast]
+if with_gallium_zink
+  osmesa_drivers += [driver_zink, idep_xmlconfig]
+endif
+
 libosmesa = shared_library(
   osmesa_lib_name,
   'osmesa_target.c',
@@ -38,7 +43,7 @@ libosmesa = shared_library(
     libmesa, libgallium, libws_null, osmesa_link_with,
   ],
   dependencies : [
-    dep_ws2_32, dep_thread, dep_clock, dep_unwind, driver_swrast, idep_mesautil,
+    dep_ws2_32, dep_thread, dep_clock, dep_unwind, osmesa_drivers, idep_mesautil,
   ],
   name_prefix : host_machine.system() == 'windows' ? '' : [],  # otherwise mingw will create libosmesa.dll
   soversion : host_machine.system() == 'windows' ? '' : '8',
MESA_PATCH
patch -p1 -F0 <<'MESA_PATCH'
--- a/src/gallium/drivers/zink/zink_draw.cpp
+++ b/src/gallium/drivers/zink/zink_draw.cpp
@@ -257,8 +257,10 @@
    }
 }
 
+/* returns -1 if pipeline creation failed and the draw must be skipped,
+ * otherwise whether the bound pipeline changed */
 template <zink_dynamic_state DYNAMIC_STATE, bool BATCH_CHANGED>
-static bool
+static int
 update_gfx_pipeline(struct zink_context *ctx, struct zink_batch_state *bs, enum mesa_prim mode)
 {
    VkPipeline prev_pipeline = ctx->gfx_pipeline_state.pipeline;
@@ -281,7 +283,18 @@
       if (BATCH_CHANGED || pipeline_changed || ctx->shobj_draw)
          VKCTX(CmdBindPipeline)(bs->cmdbuf, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
       ctx->shobj_draw = false;
+   } else if (!ctx->curr_program->base.uses_shobj) {
+      /* vkCreateGraphicsPipelines failed (already logged, with the shader
+       * pair, at creation time) and the failure is negative-cached in the
+       * program's pipeline hash.  This is not the shader-object path:
+       * falling through would call vkCmdBindShadersEXT through a dispatch
+       * entry that is NULL on drivers without EXT_shader_object (e.g.
+       * MoltenVK), i.e. a call to pc=0.  Skip the draw instead; a Gallium
+       * driver has no way to raise a GL error from here. */
+      return -1;
    } else {
+      if (!VKCTX(CmdBindShadersEXT))
+         return -1;
       if (BATCH_CHANGED || shaders_changed || !ctx->shobj_draw) {
          VkShaderStageFlagBits stages[] = {
             VK_SHADER_STAGE_VERTEX_BIT,
@@ -525,7 +538,10 @@
    if (have_streamout && ctx->dirty_so_targets)
       zink_emit_stream_output_targets(pctx);
 
-   bool pipeline_changed = update_gfx_pipeline<DYNAMIC_STATE, BATCH_CHANGED>(ctx, bs, mode);
+   int pipeline_result = update_gfx_pipeline<DYNAMIC_STATE, BATCH_CHANGED>(ctx, bs, mode);
+   if (pipeline_result < 0)
+      return;
+   bool pipeline_changed = pipeline_result;
 
    if (BATCH_CHANGED || ctx->vp_state_changed || (DYNAMIC_STATE == ZINK_NO_DYNAMIC_STATE && pipeline_changed)) {
       VkViewport viewports[PIPE_MAX_VIEWPORTS];
@@ -1084,6 +1100,10 @@
 
    VkPipeline pipeline = zink_get_compute_pipeline(screen, ctx->curr_compute,
                                                &ctx->compute_pipeline_state);
+   if (!pipeline)
+      /* creation failed and is negative-cached; skip the dispatch
+       * instead of binding VK_NULL_HANDLE and dispatching anyway */
+      return;
 
    if (prev_pipeline != pipeline || BATCH_CHANGED)
       VKCTX(CmdBindPipeline)(bs->cmdbuf, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
--- a/src/gallium/drivers/zink/zink_pipeline.c
+++ b/src/gallium/drivers/zink/zink_pipeline.c
@@ -36,6 +36,28 @@
 #include "util/u_debug.h"
 #include "util/u_prim.h"
 
+/* Pipeline creation failure is negative-cached by the callers, so this
+ * logs once per shader pair/state; include the identifiers zink has
+ * (shader name + hash) so the failing pair can be found in a dump. */
+static void
+log_gfx_pipeline_failure(struct zink_gfx_program *prog, VkResult result)
+{
+   struct zink_shader *vs = prog->shaders[MESA_SHADER_VERTEX];
+   struct zink_shader *fs = prog->shaders[MESA_SHADER_FRAGMENT];
+   struct zink_shader *lvs = prog->last_vertex_stage;
+   mesa_loge("ZINK: vkCreateGraphicsPipelines failed (%s): "
+             "stages=0x%x vs='%s'/%08x last-vertex-stage=%d/'%s'/%08x "
+             "fs='%s'/%08x; draw will be skipped",
+             vk_Result_to_str(result), prog->stages_present,
+             vs && vs->info.name ? vs->info.name : "(null)",
+             vs ? vs->hash : 0,
+             lvs ? (int)lvs->info.stage : -1,
+             lvs && lvs->info.name ? lvs->info.name : "(null)",
+             lvs ? lvs->hash : 0,
+             fs && fs->info.name ? fs->info.name : "(null)",
+             fs ? fs->hash : 0);
+}
+
 VkPipeline
 zink_create_gfx_pipeline(struct zink_screen *screen,
                          struct zink_gfx_program *prog,
@@ -408,14 +430,14 @@
    pci.pStages = shader_stages;
    pci.stageCount = num_stages;
 
-   VkPipeline pipeline;
+   VkPipeline pipeline = VK_NULL_HANDLE;
    u_rwlock_wrlock(&prog->base.pipeline_cache_lock);
    VkResult result;
    VRAM_ALLOC_LOOP(result,
       VKSCR(CreateGraphicsPipelines)(screen->dev, prog->base.pipeline_cache, 1, &pci, NULL, &pipeline),
       u_rwlock_wrunlock(&prog->base.pipeline_cache_lock);
       if (result != VK_SUCCESS) {
-         mesa_loge("ZINK: vkCreateGraphicsPipelines failed (%s)", vk_Result_to_str(result));
+         log_gfx_pipeline_failure(prog, result);
          return VK_NULL_HANDLE;
       }
    );
@@ -479,14 +501,18 @@
 
    pci.stage = stage;
 
-   VkPipeline pipeline;
+   VkPipeline pipeline = VK_NULL_HANDLE;
    VkResult result;
    u_rwlock_wrlock(&comp->base.pipeline_cache_lock);
    VRAM_ALLOC_LOOP(result,
       VKSCR(CreateComputePipelines)(screen->dev, comp->base.pipeline_cache, 1, &pci, NULL, &pipeline),
       u_rwlock_wrunlock(&comp->base.pipeline_cache_lock);
       if (result != VK_SUCCESS) {
-         mesa_loge("ZINK: vkCreateComputePipelines failed (%s)", vk_Result_to_str(result));
+         mesa_loge("ZINK: vkCreateComputePipelines failed (%s): cs='%s'/%08x; "
+                   "dispatch will be skipped", vk_Result_to_str(result),
+                   comp->shader && comp->shader->info.name ?
+                      comp->shader->info.name : "(null)",
+                   comp->shader ? comp->shader->hash : 0);
          return VK_NULL_HANDLE;
       }
    );
@@ -602,7 +628,7 @@
    pci.pMultisampleState = &ms_state;
    pci.pDynamicState = &pipelineDynamicStateCreateInfo;
 
-   VkPipeline pipeline;
+   VkPipeline pipeline = VK_NULL_HANDLE;
    VkResult result;
    VRAM_ALLOC_LOOP(result,
       VKSCR(CreateGraphicsPipelines)(screen->dev, VK_NULL_HANDLE, 1, &pci, NULL, &pipeline),
@@ -683,7 +709,7 @@
    pci.pInputAssemblyState = &primitive_state;
    pci.pDynamicState = &pipelineDynamicStateCreateInfo;
 
-   VkPipeline pipeline;
+   VkPipeline pipeline = VK_NULL_HANDLE;
    VkResult result;
    VRAM_ALLOC_LOOP(result,
       VKSCR(CreateGraphicsPipelines)(screen->dev, VK_NULL_HANDLE, 1, &pci, NULL, &pipeline),
@@ -821,12 +847,12 @@
    if (num_stages > 1)
       pci.flags |= VK_PIPELINE_CREATE_RETAIN_LINK_TIME_OPTIMIZATION_INFO_BIT_EXT;
 
-   VkPipeline pipeline;
+   VkPipeline pipeline = VK_NULL_HANDLE;
    VkResult result;
    VRAM_ALLOC_LOOP(result,
       VKSCR(CreateGraphicsPipelines)(screen->dev, pipeline_cache, 1, &pci, NULL, &pipeline),
       if (result != VK_SUCCESS) {
-         mesa_loge("ZINK: vkCreateGraphicsPipelines failed");
+         mesa_loge("ZINK: vkCreateGraphicsPipelines failed (%s) creating pipeline library stages=0x%x", vk_Result_to_str(result), stage_mask);
          return VK_NULL_HANDLE;
       }
    );
@@ -857,8 +883,13 @@
    libstate.sType = VK_STRUCTURE_TYPE_PIPELINE_LIBRARY_CREATE_INFO_KHR;
    if (input)
       libraries[libstate.libraryCount++] = input;
-   for (unsigned i = 0; i < libcount; i++)
+   for (unsigned i = 0; i < libcount; i++) {
+      if (!library[i])
+         /* a partial pipeline failed to create (already logged); do not
+          * hand VK_NULL_HANDLE to vkCreateGraphicsPipelines as a library */
+         return VK_NULL_HANDLE;
       libraries[libstate.libraryCount++] = library[i];
+   }
    if (output)
       libraries[libstate.libraryCount++] = output;
    libstate.pLibraries = libraries;
@@ -879,14 +910,14 @@
    if (!input && !output)
       pci.flags |= VK_PIPELINE_CREATE_LIBRARY_BIT_KHR;
 
-   VkPipeline pipeline;
+   VkPipeline pipeline = VK_NULL_HANDLE;
    u_rwlock_wrlock(&prog->base.pipeline_cache_lock);
    VkResult result;
    VRAM_ALLOC_LOOP(result,
       VKSCR(CreateGraphicsPipelines)(screen->dev, prog->base.pipeline_cache, 1, &pci, NULL, &pipeline),
       u_rwlock_wrunlock(&prog->base.pipeline_cache_lock);
       if (result != VK_SUCCESS && result != VK_PIPELINE_COMPILE_REQUIRED) {
-         mesa_loge("ZINK: vkCreateGraphicsPipelines failed");
+         log_gfx_pipeline_failure(prog, result);
          return VK_NULL_HANDLE;
       }
    );
diff --git a/src/gallium/drivers/zink/zink_program.c b/src/gallium/drivers/zink/zink_program.c
index 50fa5fc..4c99943 100644
--- a/src/gallium/drivers/zink/zink_program.c
+++ b/src/gallium/drivers/zink/zink_program.c
@@ -824,7 +824,9 @@ optimized_shobj_compile_job(void *data, void *gdata, int thread_index)
       objs[i].mod = VK_NULL_HANDLE;
       objs[i].spirv = pc_entry->shobjs[i].spirv;
    }
-   pc_entry->pipeline = zink_create_gfx_pipeline(screen, pc_entry->prog, objs, &pc_entry->state, NULL, zink_primitive_topology(pc_entry->state.gfx_prim_mode), true);
+   VkPipeline pipeline = zink_create_gfx_pipeline(screen, pc_entry->prog, objs, &pc_entry->state, NULL, zink_primitive_topology(pc_entry->state.gfx_prim_mode), true);
+   if (pipeline)
+      pc_entry->pipeline = pipeline;
    /* no unoptimized_pipeline dance */
 }
 
@@ -1733,7 +1735,7 @@ zink_get_compute_pipeline(struct zink_screen *screen,
    if (!state->dirty && !state->module_changed)
       return state->pipeline;
    if (state->dirty) {
-      if (state->pipeline) //avoid on first hash
+      if (state->hash) // valid even after a pipeline creation failure
          state->final_hash ^= state->hash;
       if (comp->use_local_size)
          state->hash = hash_compute_pipeline_state_local_size(state);
@@ -1759,13 +1761,12 @@ zink_get_compute_pipeline(struct zink_screen *screen,
       }
       VkPipeline pipeline = zink_create_compute_pipeline(screen, comp, state);
 
-      if (pipeline == VK_NULL_HANDLE) {
-         simple_mtx_unlock(&comp->cache_lock);
-         return VK_NULL_HANDLE;
-      }
-
-      zink_screen_update_pipeline_cache(screen, &comp->base, false);
-      if (compute_can_shortcut(comp)) {
+      /* on failure, fall through and negative-cache a NULL pipeline
+       * under this state hash instead of recompiling (and re-logging)
+       * on every dispatch */
+      if (pipeline)
+         zink_screen_update_pipeline_cache(screen, &comp->base, false);
+      if (pipeline && compute_can_shortcut(comp)) {
          simple_mtx_unlock(&comp->cache_lock);
          /* don't add base pipeline to cache */
          state->pipeline = comp->base_pipeline = pipeline;
@@ -1774,6 +1775,7 @@ zink_get_compute_pipeline(struct zink_screen *screen,
 
       struct compute_pipeline_cache_entry *pc_entry = CALLOC_STRUCT(compute_pipeline_cache_entry);
       if (!pc_entry) {
+         state->pipeline = VK_NULL_HANDLE;
          simple_mtx_unlock(&comp->cache_lock);
          return VK_NULL_HANDLE;
       }
@@ -2253,8 +2255,10 @@ zink_link_gfx_shader(struct pipe_context *pctx, void **shaders)
       VkPipeline pipeline = zink_create_gfx_pipeline(screen, prog, prog->objs, &ctx->gfx_pipeline_state,
                                                      ctx->gfx_pipeline_state.element_state->binding_map,
                                                      shaders[MESA_SHADER_TESS_EVAL] ? VK_PRIMITIVE_TOPOLOGY_PATCH_LIST : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, true);
-      print_pipeline_stats(screen, pipeline, &ctx->dbg);
-      VKSCR(DestroyPipeline)(screen->dev, pipeline, NULL);
+      if (pipeline) {
+         print_pipeline_stats(screen, pipeline, &ctx->dbg);
+         VKSCR(DestroyPipeline)(screen->dev, pipeline, NULL);
+      }
    } else {
       if (zink_screen(pctx->screen)->info.have_EXT_shader_object)
          prog->base.uses_shobj = !zshaders[MESA_SHADER_VERTEX]->info.view_mask && !BITSET_TEST(zshaders[MESA_SHADER_FRAGMENT]->info.system_values_read, SYSTEM_VALUE_SAMPLE_MASK_IN);
diff --git a/src/gallium/drivers/zink/zink_program_state.hpp b/src/gallium/drivers/zink/zink_program_state.hpp
index 55d6691..1fd086d 100644
--- a/src/gallium/drivers/zink/zink_program_state.hpp
+++ b/src/gallium/drivers/zink/zink_program_state.hpp
@@ -119,7 +119,7 @@ zink_get_gfx_pipeline(struct zink_context *ctx,
 
    /* recalc the base pipeline state hash */
    if (state->dirty) {
-      if (state->pipeline) //avoid on first hash
+      if (state->hash) // valid even after a pipeline creation failure
          state->final_hash ^= state->hash;
       state->hash = hash_gfx_pipeline_state<DYNAMIC_STATE>(state, screen);
       state->final_hash ^= state->hash;
@@ -135,7 +135,7 @@ zink_get_gfx_pipeline(struct zink_context *ctx,
    }
    /* recalc vertex state if missing optimal extensions */
    if (DYNAMIC_STATE != ZINK_DYNAMIC_VERTEX_INPUT2 && DYNAMIC_STATE != ZINK_DYNAMIC_VERTEX_INPUT && ctx->vertex_state_changed) {
-      if (state->pipeline)
+      if (state->vertex_hash)
          state->final_hash ^= state->vertex_hash;
       /* even if dynamic stride is available, it may not be usable with the current pipeline */
       if (DYNAMIC_STATE != ZINK_NO_DYNAMIC_STATE)
@@ -182,8 +182,10 @@ zink_get_gfx_pipeline(struct zink_context *ctx,
       /* always wait on async precompile/cache fence */
       util_queue_fence_wait(&prog->base.cache_fence);
       struct zink_gfx_pipeline_cache_entry *pc_entry = CALLOC_STRUCT(zink_gfx_pipeline_cache_entry);
-      if (!pc_entry)
+      if (!pc_entry) {
+         state->pipeline = VK_NULL_HANDLE;
          return VK_NULL_HANDLE;
+      }
       /* cache entries must have all state needed to construct pipelines
        * TODO: maybe optimize this since all these values aren't actually needed
        */
@@ -218,13 +220,16 @@ zink_get_gfx_pipeline(struct zink_context *ctx,
          pc_entry->gpl.ikey = ikey;
          pc_entry->gpl.gkey = gkey;
          pc_entry->gpl.okey = okey;
-         /* try to hit optimized compile cache first if possible */
-         if (!prog->is_separable)
+         const bool complete = ikey && ikey->pipeline && gkey && gkey->pipeline && okey && okey->pipeline;
+         /* try to hit optimized compile cache first if possible; if any
+          * partial pipeline failed to create, leave pc_entry->pipeline
+          * NULL so the failure is negative-cached below */
+         if (!prog->is_separable && complete)
             pc_entry->pipeline = zink_create_gfx_pipeline_combined(screen, prog, ikey->pipeline, &gkey->pipeline, 1, okey->pipeline, true, true);
-         if (!pc_entry->pipeline) {
+         if (!pc_entry->pipeline && complete) {
             /* create the non-optimized pipeline first using fast-linking to avoid stuttering */
             pc_entry->pipeline = zink_create_gfx_pipeline_combined(screen, prog, ikey->pipeline, &gkey->pipeline, 1, okey->pipeline, false, false);
-            if (!prog->is_separable)
+            if (!prog->is_separable && pc_entry->pipeline)
                /* trigger async optimized pipeline compile if this was the fast-linked unoptimized pipeline */
                zink_gfx_program_compile_queue(ctx, pc_entry);
          }
@@ -234,12 +239,19 @@ zink_get_gfx_pipeline(struct zink_context *ctx,
             pc_entry->pipeline = zink_create_gfx_pipeline(screen, prog, prog->objs, state, state->element_state->binding_map, vkmode, !HAVE_LIB);
          else
             pc_entry->pipeline = zink_create_gfx_pipeline(screen, prog, prog->objs, state, NULL, vkmode, !HAVE_LIB);
-         if (HAVE_LIB && !prog->is_separable)
+         if (HAVE_LIB && !prog->is_separable && pc_entry->pipeline)
             /* trigger async optimized pipeline compile if this was an unoptimized pipeline */
             zink_gfx_program_compile_queue(ctx, pc_entry);
       }
-      if (pc_entry->pipeline == VK_NULL_HANDLE)
+      if (pc_entry->pipeline == VK_NULL_HANDLE) {
+         /* negative-cache the failure: pc_entry is already in the hash
+          * with pipeline=VK_NULL_HANDLE, so later draws with this state
+          * return NULL here without recompiling or re-logging.  Clear
+          * state->pipeline so the fast path above cannot hand back the
+          * previously bound pipeline for this state. */
+         state->pipeline = VK_NULL_HANDLE;
          return VK_NULL_HANDLE;
+      }
 
       zink_screen_update_pipeline_cache(screen, &prog->base, false);
    }
MESA_PATCH
patch -p1 -F0 <<'MESA_PATCH'
--- a/src/gallium/drivers/zink/zink_compiler.c
+++ b/src/gallium/drivers/zink/zink_compiler.c
@@ -2871,8 +2871,306 @@
    return false;
 }
 
-void
-zink_compiler_assign_io(struct zink_screen *screen, nir_shader *producer, nir_shader *consumer)
+struct synth_varying_state {
+   nir_variable *var;
+   unsigned num_components;
+   unsigned bit_size;
+   /* component index within var that must be 1.0 (color alpha), or -1 */
+   int alpha_index;
+   /* components of var to store; 0 means all of them */
+   uint32_t write_mask;
+};
+
+static void
+synth_varying_emit(nir_builder *b, struct synth_varying_state *state)
+{
+   nir_def *zero = nir_imm_zero(b, state->num_components, state->bit_size);
+   if (state->alpha_index >= 0)
+      zero = nir_vector_insert_imm(b, zero, nir_imm_float(b, 1.0),
+                                   state->alpha_index);
+   nir_store_deref(b, nir_build_deref_var(b, state->var), zero,
+                   state->write_mask ? state->write_mask :
+                                       BITFIELD_MASK(state->num_components));
+}
+
+static bool
+synth_varying_instr(nir_builder *b, nir_instr *instr, void *data)
+{
+   if (instr->type != nir_instr_type_intrinsic)
+      return false;
+   nir_intrinsic_instr *intr = nir_instr_as_intrinsic(instr);
+   if (intr->intrinsic != nir_intrinsic_emit_vertex_with_counter &&
+       intr->intrinsic != nir_intrinsic_emit_vertex)
+      return false;
+   b->cursor = nir_before_instr(instr);
+   synth_varying_emit(b, data);
+   return true;
+}
+
+static void
+synth_varying_store(nir_shader *producer, nir_variable *var,
+                    unsigned num_components, unsigned bit_size,
+                    int alpha_index, uint32_t write_mask)
+{
+   struct synth_varying_state state = {
+      .var = var,
+      .num_components = num_components,
+      .bit_size = bit_size,
+      .alpha_index = alpha_index,
+      .write_mask = write_mask,
+   };
+   if (producer->info.stage == MESA_SHADER_GEOMETRY) {
+      nir_shader_instructions_pass(producer, synth_varying_instr,
+                                   nir_metadata_dominance, &state);
+   } else {
+      nir_function_impl *impl = nir_shader_get_entrypoint(producer);
+      nir_builder b = nir_builder_at(nir_after_impl(impl));
+      synth_varying_emit(&b, &state);
+      nir_metadata_preserve(impl, nir_metadata_dominance);
+   }
+}
+
+struct synth_deref_write {
+   unsigned slot;
+   uint32_t component_mask;
+};
+
+/* written components from deref stores, honouring the store write mask:
+ * a declared vec4 that is only stored .xyz must not count .w as written */
+static bool
+synth_deref_write_instr(nir_builder *b, nir_intrinsic_instr *intr, void *data)
+{
+   struct synth_deref_write *dw = data;
+   if (intr->intrinsic != nir_intrinsic_store_deref)
+      return false;
+   nir_variable *var = nir_intrinsic_get_var(intr, 0);
+   if (!var || var->data.mode != nir_var_shader_out ||
+       var->data.location != dw->slot || var->data.patch ||
+       !glsl_type_is_vector_or_scalar(var->type))
+      return false;
+   if (nir_src_as_deref(intr->src[0])->deref_type != nir_deref_type_var)
+      return false;
+   dw->component_mask |= nir_intrinsic_write_mask(intr) <<
+                         var->data.location_frac;
+   return false;
+}
+
+/* Metal/MoltenVK requires every fragment input component to have a
+ * matching output component written by the last vertex stage, e.g.
+ * "Fragment input(s) user(locn1_3) mismatching vertex shader output
+ * type(s) or not written by vertex shader" for a vec4 FS input whose
+ * .w the VS never writes (routine with GLSL 1.20 varyings).  Desktop
+ * drivers tolerate this, and the dead-input rewrite below only removes
+ * whole unmatched inputs, not partially written ones (and not
+ * texcoord/color/fog slots at all).
+ *
+ * Synthesise a producer output for exactly the missing components,
+ * shaped to match the FS input variable: if the FS input is a single
+ * unsplit vecN at location_frac 0 (the usual gl_Color/gl_TexCoord vec4)
+ * and the producer var is a narrower vecM at the same slot, widen the
+ * producer var to vecN and store only the missing components into it,
+ * so SPIRV-Cross emits one floatN [[user(locnK)]] member on both sides.
+ * A separate scalar at Component 3 (float [[user(locnK_3)]]) does not
+ * satisfy an unsplit float4 [[user(locnK)]] fragment input in Metal.
+ * If the FS input is itself split (location_frac > 0, or a range the
+ * producer does not span), synthesise a matching range var instead:
+ * same location/driver_location, location_frac = first missing
+ * component (SPIR-V Component decoration).  Either way the store is a
+ * constant (0, or alpha=1 for colors) at the end of VS/TES main or
+ * before every GS emit_vertex; that store is also what keeps the var
+ * alive through prune_io()/DCE to SPIR-V (always_active_io is not read
+ * anywhere in this path).  This runs on the program-specific
+ * NIR blobs in assign_io, where both stages are known together, so no
+ * shader-key change is needed: the blob is already keyed by the
+ * program's shader hashes.
+ */
+static bool
+synthesize_missing_fs_inputs(nir_shader *producer, nir_shader *consumer,
+                             struct io_slot_map *io, uint8_t *synthesized,
+                             uint32_t producer_hash, uint32_t fragment_hash)
+{
+   bool progress = false;
+   nir_foreach_variable_with_modes(var_in, consumer, nir_var_shader_in) {
+      unsigned slot = var_in->data.location;
+      if (var_in->data.patch || slot >= VARYING_SLOT_PATCH0)
+         continue;
+      switch (slot) {
+      case VARYING_SLOT_COL0:
+      case VARYING_SLOT_COL1:
+      case VARYING_SLOT_BFC0:
+      case VARYING_SLOT_BFC1:
+      case VARYING_SLOT_FOGC:
+         break;
+      default:
+         if (!is_texcoord(MESA_SHADER_FRAGMENT, var_in) &&
+             slot < VARYING_SLOT_VAR0)
+            /* builtins (pos, face, clip/cull, layer, ...) are handled
+             * by the SPIR-V BuiltIn decorations, not user locations */
+            continue;
+         break;
+      }
+      if (!glsl_type_is_vector_or_scalar(var_in->type))
+         continue;
+      enum glsl_base_type base_type = glsl_get_base_type(var_in->type);
+      switch (base_type) {
+      case GLSL_TYPE_FLOAT:
+      case GLSL_TYPE_FLOAT16:
+      case GLSL_TYPE_INT:
+      case GLSL_TYPE_INT16:
+      case GLSL_TYPE_UINT:
+      case GLSL_TYPE_UINT16:
+         break;
+      default:
+         continue;
+      }
+      unsigned num_components = glsl_get_vector_elements(var_in->type);
+      uint32_t wanted = BITFIELD_MASK(num_components) <<
+                        var_in->data.location_frac;
+      uint32_t written = 0;
+      bool xfb = false;
+      nir_variable *match_out = NULL;
+      if (producer->info.io_lowered) {
+         struct write_components wc = {slot, 0};
+         nir_shader_intrinsics_pass(producer, find_max_write_components,
+                                    nir_metadata_all, &wc);
+         written |= wc.component_mask;
+      }
+      /* deref-based outputs (generated GS, clamp_layer, non-io_lowered
+       * producers) have no store_output intrinsics for the scan above;
+       * count only components actually stored, not the declared type */
+      struct synth_deref_write dw = {slot, 0};
+      nir_shader_intrinsics_pass(producer, synth_deref_write_instr,
+                                 nir_metadata_all, &dw);
+      written |= dw.component_mask;
+      nir_foreach_variable_with_modes(var_out, producer, nir_var_shader_out) {
+         if (var_out->data.location != slot || var_out->data.patch)
+            continue;
+         xfb |= var_out->data.explicit_xfb_buffer;
+         /* producer var that could be widened to the FS var's shape */
+         if (!match_out && glsl_type_is_vector_or_scalar(var_out->type) &&
+             glsl_get_base_type(var_out->type) == base_type &&
+             var_out->data.location_frac == var_in->data.location_frac)
+            match_out = var_out;
+      }
+      if (xfb)
+         continue;
+      uint32_t missing = wanted & ~(written | synthesized[slot]);
+      if (!missing)
+         continue;
+      if (io->slot_map[slot] == (unsigned char)-1) {
+         if (io->reserved >= MAX_VARYING)
+            continue;
+         /* allocate the driver location the FS input will use, so
+          * assign_consumer_var_io() below matches it instead of
+          * treating the input as dead (or a texcoord placeholder) */
+         assign_slot_io(consumer->info.stage, io, var_in, slot);
+      }
+      bool is_color = slot == VARYING_SLOT_COL0 ||
+                      slot == VARYING_SLOT_COL1 ||
+                      slot == VARYING_SLOT_BFC0 ||
+                      slot == VARYING_SLOT_BFC1;
+      unsigned bit_size = glsl_get_bit_size(var_in->type);
+      /* Unsplit FS input (single vecN at this slot): the producer must
+       * present one var of exactly that shape.  Widen the existing
+       * narrower producer var, or create a full-shape var if there is
+       * none, and store only the missing components into it.  A
+       * separate scalar at Component 3 does not satisfy a float4
+       * [[user(locnK)]] fragment input in Metal. */
+      if (!var_in->data.location_frac) {
+         /* Do not create overlapping SPIR-V interface declarations when a
+          * separate producer variable already owns any part of the FS shape. */
+         bool overlaps = false;
+         nir_foreach_variable_with_modes(other, producer, nir_var_shader_out) {
+            if (other == match_out || other->data.location != slot || other->data.patch)
+               continue;
+            if (!glsl_type_is_vector_or_scalar(other->type) ||
+                (wanted & BITFIELD_RANGE(other->data.location_frac,
+                                         glsl_get_vector_elements(other->type)))) {
+               overlaps = true;
+               break;
+            }
+         }
+         if (overlaps) {
+            mesa_logi("ZINK: varying synthesis skipped overlapping producer last-vs=%08x fs=%08x slot=%u driver_location=%u fs_vec%u missing=0x%x",
+                      producer_hash, fragment_hash, slot, io->slot_map[slot], num_components, missing);
+            continue;
+         }
+         nir_variable *var = match_out;
+         bool widened = false;
+         if (!var) {
+            char name[64];
+            snprintf(name, sizeof(name), "zink_synth_loc%u_c0", slot);
+            var = nir_variable_create(producer, nir_var_shader_out,
+                                      glsl_vector_type(base_type,
+                                                       num_components),
+                                      name);
+            var->data.location = slot;
+            var->data.location_frac = 0;
+            var->data.driver_location = io->slot_map[slot];
+            var->data.precision = var_in->data.precision;
+            var->data.interpolation = INTERP_MODE_NONE;
+            var->data.always_active_io = true;
+         } else if (glsl_get_vector_elements(var->type) < num_components) {
+            var->type = glsl_vector_type(base_type, num_components);
+            var->data.always_active_io = true;
+            nir_fixup_deref_types(producer);
+            widened = true;
+         }
+         unsigned store_components =
+            MAX2(num_components, glsl_get_vector_elements(var->type));
+         int alpha_index = is_color && store_components == 4 &&
+                           base_type == GLSL_TYPE_FLOAT ? 3 : -1;
+         synth_varying_store(producer, var, store_components, bit_size,
+                             alpha_index, missing);
+         mesa_logi("ZINK: synthesised varying last-vs=%08x fs=%08x slot=%u driver_location=%u "
+                   "fs_vec%u missing=0x%x vs_vec%u base=%u %s", producer_hash, fragment_hash, slot,
+                   io->slot_map[slot], num_components, missing, store_components, (unsigned)base_type,
+                   widened ? "widened producer var" :
+                   match_out ? "stored into producer var" :
+                               "created producer var");
+         synthesized[slot] |= missing;
+         progress = true;
+         continue;
+      }
+      /* Split FS input: synthesise a var for each missing range, with
+       * location_frac = first missing component (Component decoration) */
+      while (missing) {
+         unsigned frac = ffs(missing) - 1;
+         unsigned count = 0;
+         while (frac + count < 4 && (missing & BITFIELD_BIT(frac + count)))
+            count++;
+         missing &= ~BITFIELD_RANGE(frac, count);
+         char name[64];
+         snprintf(name, sizeof(name), "zink_synth_loc%u_c%u", slot, frac);
+         nir_variable *var = nir_variable_create(producer, nir_var_shader_out,
+                                                 glsl_vector_type(base_type, count),
+                                                 name);
+         var->data.location = slot;
+         var->data.location_frac = frac;
+         var->data.driver_location = io->slot_map[slot];
+         var->data.precision = var_in->data.precision;
+         var->data.interpolation = INTERP_MODE_NONE;
+         var->data.always_active_io = true;
+         int alpha_index = -1;
+         if (is_color && frac <= 3 && 3 < frac + count &&
+             base_type == GLSL_TYPE_FLOAT)
+            alpha_index = 3 - frac;
+         synth_varying_store(producer, var, count, bit_size,
+                             alpha_index, 0);
+         mesa_logi("ZINK: synthesised varying last-vs=%08x fs=%08x slot=%u driver_location=%u "
+                   "fs_component=%u fs_vec%u vs_component=%u vs_vec%u base=%u",
+                   producer_hash, fragment_hash, slot, io->slot_map[slot],
+                   var_in->data.location_frac, num_components, frac, count, (unsigned)base_type);
+         synthesized[slot] |= BITFIELD_RANGE(frac, count);
+         progress = true;
+      }
+   }
+   return progress;
+}
+
+bool
+zink_compiler_assign_io(struct zink_screen *screen, nir_shader *producer, nir_shader *consumer,
+                        uint32_t producer_hash, uint32_t fragment_hash)
 {
    uint64_t slot_track[4] = {0};
    uint64_t patch_slot_track[4] = {0};
@@ -2888,6 +3186,8 @@
       .reserved = 0,
       .patch_reserved = 0,
    };
+   uint8_t synthesized[VARYING_SLOT_MAX] = {0};
+   bool did_synthesize = false;
    bool do_fixup = false;
    nir_shader *nir = producer->info.stage == MESA_SHADER_TESS_CTRL ? producer : consumer;
    nir_variable *var = nir_find_variable_with_location(producer, nir_var_shader_out, VARYING_SLOT_PSIZ);
@@ -2926,6 +3226,12 @@
    } else {
       nir_foreach_variable_with_modes(var_out, producer, nir_var_shader_out)
          assign_producer_var_io(producer->info.stage, var_out, &io);
+      if (consumer->info.stage == MESA_SHADER_FRAGMENT &&
+          zink_needs_varying_synthesis(screen)) {
+         did_synthesize = synthesize_missing_fs_inputs(producer, consumer, &io, synthesized,
+                                                      producer_hash, fragment_hash);
+         do_fixup |= did_synthesize;
+      }
       nir_foreach_variable_with_modes_safe(var_in, consumer, nir_var_shader_in) {
          if (!assign_consumer_var_io(consumer->info.stage, var_in, &io)) {
             do_fixup = true;
@@ -2941,16 +3247,17 @@
       u_foreach_bit64(slot, producer->info.outputs_written & BITFIELD64_RANGE(VARYING_SLOT_VAR0, 31)) {
          struct write_components wc = {slot, 0};
          nir_shader_intrinsics_pass(producer, find_max_write_components, nir_metadata_all, &wc);
-         assert(wc.component_mask);
-         if (wc.component_mask != BITFIELD_MASK(4))
+         wc.component_mask |= synthesized[slot];
+         if (wc.component_mask && wc.component_mask != BITFIELD_MASK(4))
             do_fixup |= nir_shader_intrinsics_pass(consumer, fill_zero_reads, nir_metadata_dominance, &wc);
       }
    }
    if (!do_fixup)
-      return;
+      return did_synthesize;
    nir_fixup_deref_modes(nir);
    NIR_PASS_V(nir, nir_remove_dead_variables, nir_var_shader_temp, NULL);
    optimize_nir(nir, NULL, true);
+   return did_synthesize;
 }
 
 /* all types that hit this function contain something that is 64bit */
--- a/src/gallium/drivers/zink/zink_compiler.h
+++ b/src/gallium/drivers/zink/zink_compiler.h
@@ -66,8 +66,9 @@
 
 void
 zink_screen_init_compiler(struct zink_screen *screen);
-void
-zink_compiler_assign_io(struct zink_screen *screen, nir_shader *producer, nir_shader *consumer);
+bool
+zink_compiler_assign_io(struct zink_screen *screen, nir_shader *producer, nir_shader *consumer,
+                        uint32_t producer_hash, uint32_t fragment_hash);
 /* pass very large shader key data with extra_data */
 struct zink_shader_object
 zink_shader_compile(struct zink_screen *screen, bool can_shobj, struct zink_shader *zs, nir_shader *nir, const struct zink_shader_key *key, const void *extra_data, struct zink_program *pg);
--- a/src/gallium/drivers/zink/zink_program.c
+++ b/src/gallium/drivers/zink/zink_program.c
@@ -1009,7 +1009,7 @@
 
 static void
 assign_io(struct zink_screen *screen,
-          nir_shader *shaders[ZINK_GFX_SHADER_COUNT])
+          nir_shader *shaders[ZINK_GFX_SHADER_COUNT], struct zink_gfx_program *prog)
 {
    for (unsigned i = 0; i < MESA_SHADER_FRAGMENT;) {
       nir_shader *producer = shaders[i];
@@ -1017,7 +1017,10 @@
          nir_shader *consumer = shaders[j];
          if (!consumer)
             continue;
-         zink_compiler_assign_io(screen, producer, consumer);
+         bool synthesized = zink_compiler_assign_io(screen, producer, consumer,
+                                                    prog->shaders[i]->hash, prog->shaders[j]->hash);
+         if (j == MESA_SHADER_FRAGMENT && screen->driver_compiler_workarounds.needs_varying_synthesis)
+            prog->varying_synthesis = synthesized ? 2 : 1;
          i = j;
          break;
       }
@@ -1183,7 +1186,7 @@
          nir[i] = NULL;
       }
    }
-   assign_io(screen, nir);
+   assign_io(screen, nir, prog);
    for (unsigned i = 0; i < ZINK_GFX_SHADER_COUNT; i++) {
       if (nir[i])
          zink_shader_serialize_blob(nir[i], &prog->blobs[i]);
--- a/src/gallium/drivers/zink/zink_pipeline.c
+++ b/src/gallium/drivers/zink/zink_pipeline.c
@@ -47,7 +47,7 @@
    struct zink_shader *lvs = prog->last_vertex_stage;
    mesa_loge("ZINK: vkCreateGraphicsPipelines failed (%s): "
              "stages=0x%x vs='%s'/%08x last-vertex-stage=%d/'%s'/%08x "
-             "fs='%s'/%08x; draw will be skipped",
+             "fs='%s'/%08x synthesis=%s separable=%u; draw will be skipped",
              vk_Result_to_str(result), prog->stages_present,
              vs && vs->info.name ? vs->info.name : "(null)",
              vs ? vs->hash : 0,
@@ -55,7 +55,10 @@
              lvs && lvs->info.name ? lvs->info.name : "(null)",
              lvs ? lvs->hash : 0,
              fs && fs->info.name ? fs->info.name : "(null)",
-             fs ? fs->hash : 0);
+             fs ? fs->hash : 0,
+             prog->varying_synthesis == 2 ? "applied" :
+             prog->varying_synthesis == 1 ? "ran-no-change" : "not-run",
+             (unsigned)prog->is_separable);
 }
 
 VkPipeline
--- a/src/gallium/drivers/zink/zink_screen.c
+++ b/src/gallium/drivers/zink/zink_screen.c
@@ -295,8 +295,10 @@
 static bool
 disk_cache_init(struct zink_screen *screen)
 {
-   if (zink_debug & ZINK_DEBUG_SHADERDB)
-      return true;
+   /* The isolated shape test always starts without Mesa disk-cache reads. */
+   mesa_logi("ZINK: shape test Mesa disk cache bypassed for this run");
+   return true;
+
 
 #ifdef ENABLE_SHADER_CACHE
    struct mesa_blake3 ctx;
@@ -2991,6 +2993,16 @@
       break;
    }
 
+   /* MoltenVK/portability: synthesise vertex outputs for unmatched
+    * fragment input components (see zink_compiler_assign_io).  In
+    * driver_compiler_workarounds so it is hashed into the disk-cache
+    * id, which otherwise has no build identity on Mach-O. */
+   screen->driver_compiler_workarounds.needs_varying_synthesis =
+      zink_needs_varying_synthesis(screen);
+   mesa_logi("ZINK: varying synthesis %s (driverID=%d)",
+             screen->driver_compiler_workarounds.needs_varying_synthesis ?
+             "enabled" : "disabled", (int)zink_driverid(screen));
+
    /* When robust contexts are advertised but robustImageAccess2 is not available */
    screen->driver_compiler_workarounds.lower_robustImageAccess2 =
       !screen->info.rb2_feats.robustImageAccess2 &&
--- a/src/gallium/drivers/zink/zink_screen.h
+++ b/src/gallium/drivers/zink/zink_screen.h
@@ -139,6 +139,26 @@
    return screen->info.vk_layered_driver_props.driverID;
 }
 
+/* MoltenVK (Metal) rejects a graphics pipeline when a fragment input
+ * component has no matching vertex-stage output component, where desktop
+ * GL/Vulkan tolerate unwritten varyings.  Detect the portability drivers
+ * that need zink to synthesise those outputs; runtime detection only, so
+ * this also works when the same binary runs on a non-MoltenVK ICD.
+ */
+static inline bool
+zink_needs_varying_synthesis(const struct zink_screen *screen)
+{
+   if (zink_driverid(screen) == VK_DRIVER_ID_MOLTENVK)
+      return true;
+   if (screen->instance_info && screen->instance_info->have_MVK_moltenvk)
+      return true;
+#if defined(VK_KHR_PORTABILITY_SUBSET_EXTENSION_NAME)
+   return screen->info.have_KHR_portability_subset;
+#else
+   return false;
+#endif
+}
+
 void
 zink_screen_lock_context(struct zink_screen *screen);
 void
--- a/src/gallium/drivers/zink/zink_types.h
+++ b/src/gallium/drivers/zink/zink_types.h
@@ -1090,6 +1090,7 @@
    struct zink_program base;
 
    bool is_separable; //not a full program
+   uint8_t varying_synthesis; // 0: not visited, 1: no change, 2: applied
 
    uint32_t stages_present; //mask of stages present in this program
    uint32_t stages_remaining; //mask of zink_shader remaining in this program
@@ -1537,6 +1538,7 @@
       bool needs_sanitised_layer;
       bool io_opt;
       bool broken_const;
+      bool needs_varying_synthesis;
    } driver_compiler_workarounds;
    struct {
       bool broken_l4a4;
MESA_PATCH
patch -p1 -F0 <<'MESA_PATCH'
--- a/src/gallium/drivers/zink/zink_compiler.c
+++ b/src/gallium/drivers/zink/zink_compiler.c
@@ -2935,6 +2935,39 @@
    uint32_t component_mask;
 };
 
+struct synth_var_mask {
+   nir_variable *var;
+   uint32_t mask;
+};
+
+/* Components actually stored into one producer variable, unioned across every
+ * store to it: store_deref on the variable itself and store_output intrinsics
+ * whose io location is the variable's. Control flow is deliberately ignored -
+ * a store inside a branch still declares the output in the SPIR-V module, and
+ * the question here is whether the module has an output at that component at
+ * all, not whether every invocation executes the store. */
+static bool
+synth_var_store_mask_instr(nir_builder *b, nir_intrinsic_instr *intr, void *data)
+{
+   struct synth_var_mask *vm = data;
+   if (intr->intrinsic == nir_intrinsic_store_deref) {
+      if (nir_intrinsic_get_var(intr, 0) != vm->var)
+         return false;
+      nir_deref_instr *deref = nir_src_as_deref(intr->src[0]);
+      if (!deref || deref->deref_type != nir_deref_type_var)
+         return false;
+      vm->mask |= nir_intrinsic_write_mask(intr);
+      return false;
+   }
+   if (intr->intrinsic == nir_intrinsic_store_output) {
+      nir_io_semantics s = nir_intrinsic_io_semantics(intr);
+      if (s.location != vm->var->data.location)
+         return false;
+      vm->mask |= nir_intrinsic_write_mask(intr) << nir_intrinsic_component(intr);
+   }
+   return false;
+}
+
 /* written components from deref stores, honouring the store write mask:
  * a declared vec4 that is only stored .xyz must not count .w as written */
 static bool
@@ -2992,6 +3025,19 @@
    bool progress = false;
    nir_foreach_variable_with_modes(var_in, consumer, nir_var_shader_in) {
       unsigned slot = var_in->data.location;
+      if (!var_in->data.patch && slot < VARYING_SLOT_PATCH0 &&
+          (slot >= VARYING_SLOT_VAR0 || is_texcoord(MESA_SHADER_FRAGMENT, var_in) ||
+           slot == VARYING_SLOT_COL0 || slot == VARYING_SLOT_COL1 ||
+           slot == VARYING_SLOT_BFC0 || slot == VARYING_SLOT_BFC1 ||
+           slot == VARYING_SLOT_FOGC))
+         mesa_logi("ZINK: varying synthesis fs input seen last-vs=%08x fs=%08x loc=%u frac=%u "
+                   "vec%u base=%u type=%s",
+                   producer_hash, fragment_hash, slot, var_in->data.location_frac,
+                   glsl_type_is_vector_or_scalar(var_in->type) ?
+                      glsl_get_vector_elements(var_in->type) : 0,
+                   glsl_type_is_vector_or_scalar(var_in->type) ?
+                      (unsigned)glsl_get_base_type(var_in->type) : 0,
+                   glsl_get_type_name(var_in->type));
       if (var_in->data.patch || slot >= VARYING_SLOT_PATCH0)
          continue;
       switch (slot) {
@@ -3009,8 +3055,13 @@
             continue;
          break;
       }
-      if (!glsl_type_is_vector_or_scalar(var_in->type))
+      if (!glsl_type_is_vector_or_scalar(var_in->type)) {
+         if (slot >= VARYING_SLOT_VAR0)
+            mesa_logi("ZINK: varying synthesis skipped fs input last-vs=%08x fs=%08x loc=%u "
+                      "type=%s (not vector or scalar)",
+                      producer_hash, fragment_hash, slot, glsl_get_type_name(var_in->type));
          continue;
+      }
       enum glsl_base_type base_type = glsl_get_base_type(var_in->type);
       switch (base_type) {
       case GLSL_TYPE_FLOAT:
@@ -3045,6 +3096,16 @@
       nir_foreach_variable_with_modes(var_out, producer, nir_var_shader_out) {
          if (var_out->data.location != slot || var_out->data.patch)
             continue;
+         struct synth_var_mask vm = {var_out, 0};
+         nir_shader_intrinsics_pass(producer, synth_var_store_mask_instr,
+                                    nir_metadata_all, &vm);
+         mesa_logi("ZINK: varying synthesis producer var last-vs=%08x loc=%u frac=%u vec%u "
+                   "type=%s mask=0x%x xfb=%u",
+                   producer_hash, slot, var_out->data.location_frac,
+                   glsl_type_is_vector_or_scalar(var_out->type) ?
+                      glsl_get_vector_elements(var_out->type) : 0,
+                   glsl_get_type_name(var_out->type), vm.mask,
+                   var_out->data.explicit_xfb_buffer);
          xfb |= var_out->data.explicit_xfb_buffer;
          /* producer var that could be widened to the FS var's shape */
          if (!match_out && glsl_type_is_vector_or_scalar(var_out->type) &&
@@ -3055,6 +3116,10 @@
       if (xfb)
          continue;
       uint32_t missing = wanted & ~(written | synthesized[slot]);
+      mesa_logi("ZINK: varying synthesis fs input last-vs=%08x fs=%08x loc=%u frac=%u vec%u "
+                "base=%u written=0x%x missing=0x%x",
+                producer_hash, fragment_hash, slot, var_in->data.location_frac,
+                num_components, (unsigned)base_type, written, missing);
       if (!missing)
          continue;
       if (io->slot_map[slot] == (unsigned char)-1) {
@@ -3168,10 +3233,273 @@
    return progress;
 }
 
+/* ---- split varying harmonisation ---------------------------------------
+ * Metal matches a fragment input member to a vertex output member by its MSL
+ * attribute name and type, and SPIRV-Cross names those members
+ * user(locn<Location>) or user(locn<Location>_<Component>) from the Location
+ * and Component decorations. A varying that was split into several NIR
+ * variables on one side only (a vec2 at component 0 plus a scalar at
+ * component 3, say) is therefore declared under a different name and type
+ * than the single variable the other stage declares for the same slot, and
+ * pipeline creation is refused. Splitting happens before this point, per
+ * shader, in nir_lower_io_to_scalar + revectorize + rework_io_vars, so the
+ * two stages can disagree. Merge each side's parts for a slot back into one
+ * variable covering the union of both sides' component ranges. Component
+ * accesses keep working because add_derefs() maps load/store intrinsics onto
+ * a variable by location and component range, channel-filtering loads and
+ * padding stores with their write mask.
+ */
+#define ZINK_HARMONIZE_MAX 16
+#define ZINK_HARMONIZE_SKIP_MAX 16
+
+struct harmonized_slot {
+   unsigned slot;
+   unsigned parts;
+   unsigned frac;
+   unsigned vec;
+   bool producer_side;
+   bool consumer_side;
+};
+
+static bool
+harmonize_var_has_deref(nir_shader *shader, nir_variable *var)
+{
+   nir_foreach_function_impl(impl, shader) {
+      nir_foreach_block(block, impl) {
+         nir_foreach_instr(instr, block) {
+            if (instr->type != nir_instr_type_deref)
+               continue;
+            nir_deref_instr *deref = nir_instr_as_deref(instr);
+            if (deref->deref_type == nir_deref_type_var && deref->var == var)
+               return true;
+         }
+      }
+   }
+   return false;
+}
+
+static bool
+harmonize_slot_is_builtin(unsigned slot)
+{
+   if (slot >= VARYING_SLOT_PATCH0)
+      return true;
+   switch (slot) {
+   case VARYING_SLOT_POS:
+   case VARYING_SLOT_PSIZ:
+   case VARYING_SLOT_EDGE:
+   case VARYING_SLOT_CLIP_VERTEX:
+   case VARYING_SLOT_CLIP_DIST0:
+   case VARYING_SLOT_CLIP_DIST1:
+   case VARYING_SLOT_CULL_DIST0:
+   case VARYING_SLOT_CULL_DIST1:
+   case VARYING_SLOT_PRIMITIVE_ID:
+   case VARYING_SLOT_LAYER:
+   case VARYING_SLOT_VIEWPORT:
+   case VARYING_SLOT_FACE:
+   case VARYING_SLOT_PNTC:
+   case VARYING_SLOT_TESS_LEVEL_OUTER:
+   case VARYING_SLOT_TESS_LEVEL_INNER:
+   case VARYING_SLOT_BOUNDING_BOX0:
+   case VARYING_SLOT_BOUNDING_BOX1:
+   case VARYING_SLOT_VIEW_INDEX:
+   case VARYING_SLOT_VIEWPORT_MASK:
+      return true;
+   default:
+      return false;
+   }
+}
+
+/* Merge one stage's variables for a slot into a single variable at
+ * target_frac covering target_vec components. The io intrinsics carry the
+ * location and component, so the extra variables are demoted and dropped. */
+static bool
+harmonize_slot_side(nir_variable **vars, unsigned n,
+                    unsigned target_frac, unsigned target_vec,
+                    enum glsl_base_type base_type)
+{
+   bool changed = false;
+   nir_variable *anchor = NULL;
+
+   /* one side can have no variable for this slot at all: the fragment may
+    * read a varying the vertex stage never writes. Nothing to merge here. */
+   if (!n)
+      return false;
+
+   for (unsigned i = 0; i < n; i++) {
+      if (vars[i]->data.location_frac == target_frac)
+         anchor = vars[i];
+   }
+   if (!anchor)
+      anchor = vars[0];
+
+   for (unsigned i = 0; i < n; i++) {
+      if (vars[i] == anchor)
+         continue;
+      vars[i]->data.mode = nir_var_shader_temp;
+      changed = true;
+   }
+
+   if (glsl_get_vector_elements(anchor->type) != target_vec ||
+       anchor->data.location_frac != target_frac) {
+      anchor->type = target_vec == 1 ? glsl_scalar_type(base_type) :
+                                       glsl_vector_type(base_type, target_vec);
+      anchor->data.location_frac = target_frac;
+      changed = true;
+   }
+
+   return changed;
+}
+
+static bool
+harmonize_split_io(nir_shader *producer, nir_shader *consumer,
+                   struct harmonized_slot *hs, unsigned *n_hs,
+                   uint32_t producer_hash, uint32_t fragment_hash)
+{
+   bool progress = false;
+   unsigned n_skipped = 0;
+
+   for (unsigned slot = 0; slot < VARYING_SLOT_MAX; slot++) {
+      nir_variable *p[8] = {0}, *c[8] = {0};
+      unsigned np = 0, nc = 0;
+
+      if (harmonize_slot_is_builtin(slot))
+         continue;
+      nir_foreach_variable_with_modes(var, producer, nir_var_shader_out) {
+         if (var->data.location != (int)slot || var->data.patch)
+            continue;
+         if (np < ARRAY_SIZE(p))
+            p[np++] = var;
+      }
+      nir_foreach_variable_with_modes(var, consumer, nir_var_shader_in) {
+         if (var->data.location != (int)slot || var->data.patch)
+            continue;
+         if (nc < ARRAY_SIZE(c))
+            c[nc++] = var;
+      }
+
+      unsigned parts = np + nc;
+      /* only a genuine split is worth touching: both sides single means the
+       * existing synthesis path owns the mismatch */
+      if (parts < 2 || (np < 2 && nc < 2))
+         continue;
+
+      const char *skip = NULL;
+      enum glsl_base_type base_type = GLSL_TYPE_FLOAT;
+      bool have_base = false;
+      unsigned min_frac = 4, max_end = 0;
+
+      for (unsigned side = 0; side < 2 && !skip; side++) {
+         nir_variable **vars = side ? c : p;
+         unsigned n = side ? nc : np;
+         nir_shader *shader = side ? consumer : producer;
+         for (unsigned i = 0; i < n; i++) {
+            nir_variable *var = vars[i];
+            if (var->data.compact) {
+               skip = "compact";
+               break;
+            }
+            if (!glsl_type_is_vector_or_scalar(var->type)) {
+               skip = "type";
+               break;
+            }
+            if (var->data.explicit_xfb_buffer || var->data.is_xfb) {
+               skip = "xfb";
+               break;
+            }
+            if (glsl_get_bit_size(var->type) != 32) {
+               skip = "bits";
+               break;
+            }
+            if (harmonize_var_has_deref(shader, var)) {
+               skip = "deref";
+               break;
+            }
+            if (i && (var->data.interpolation != vars[0]->data.interpolation ||
+                      var->data.centroid != vars[0]->data.centroid ||
+                      var->data.sample != vars[0]->data.sample ||
+                      var->data.stream != vars[0]->data.stream ||
+                      var->data.index != vars[0]->data.index)) {
+               skip = "interp";
+               break;
+            }
+            if (!have_base) {
+               base_type = glsl_get_base_type(var->type);
+               have_base = true;
+            } else if (glsl_get_base_type(var->type) != base_type) {
+               skip = "base";
+               break;
+            }
+            unsigned frac = var->data.location_frac;
+            unsigned comps = glsl_get_vector_elements(var->type);
+            if (frac >= 4 || frac + comps > 4) {
+               skip = "range";
+               break;
+            }
+            min_frac = MIN2(min_frac, frac);
+            max_end = MAX2(max_end, frac + comps);
+         }
+      }
+
+      unsigned target_frac = min_frac;
+      unsigned target_vec = max_end - min_frac;
+      if (!skip && (target_vec < 1 || target_vec > 4 || max_end > 4))
+         skip = "span";
+
+      if (skip) {
+         if (n_skipped < ZINK_HARMONIZE_SKIP_MAX) {
+            mesa_logi("ZINK: harmonise skipped slot=%u parts=%u reason=%s last-vs=%08x fs=%08x",
+                      slot, parts, skip, producer_hash, fragment_hash);
+            n_skipped++;
+         }
+         continue;
+      }
+
+      mesa_loge("ZINK: harmonise slot=%u producer_parts=%u consumer_parts=%u frac=%u vec=%u base=%u last-vs=%08x fs=%08x",
+                slot, np, nc, target_frac, target_vec, (unsigned)base_type,
+                producer_hash, fragment_hash);
+      bool producer_side = harmonize_slot_side(p, np, target_frac, target_vec, base_type);
+      bool consumer_side = harmonize_slot_side(c, nc, target_frac, target_vec, base_type);
+      if (!producer_side && !consumer_side)
+         continue;
+
+      progress = true;
+      if (*n_hs < ZINK_HARMONIZE_MAX) {
+         hs[*n_hs].slot = slot;
+         hs[*n_hs].parts = parts;
+         hs[*n_hs].frac = target_frac;
+         hs[*n_hs].vec = target_vec;
+         hs[*n_hs].producer_side = producer_side;
+         hs[*n_hs].consumer_side = consumer_side;
+         (*n_hs)++;
+      }
+   }
+
+   if (progress) {
+      nir_fixup_deref_modes(producer);
+      nir_fixup_deref_types(producer);
+      NIR_PASS_V(producer, nir_remove_dead_variables, nir_var_shader_temp, NULL);
+      nir_fixup_deref_modes(consumer);
+      nir_fixup_deref_types(consumer);
+      NIR_PASS_V(consumer, nir_remove_dead_variables, nir_var_shader_temp, NULL);
+   }
+
+   return progress;
+}
+
 bool
 zink_compiler_assign_io(struct zink_screen *screen, nir_shader *producer, nir_shader *consumer,
                         uint32_t producer_hash, uint32_t fragment_hash)
 {
+   /* proof that this pass ran at all, even if the process dies inside it */
+   static unsigned assign_io_logged;
+   if (assign_io_logged < 24) {
+      mesa_loge("ZINK: assign_io enter pair=%08x/%08x producer=%s consumer=%s synthesis_gate=%u",
+                producer_hash, fragment_hash,
+                _mesa_shader_stage_to_string(producer->info.stage),
+                _mesa_shader_stage_to_string(consumer->info.stage),
+                zink_needs_varying_synthesis(screen));
+      assign_io_logged++;
+   }
    uint64_t slot_track[4] = {0};
    uint64_t patch_slot_track[4] = {0};
    unsigned char slot_map[VARYING_SLOT_MAX];
@@ -3189,6 +3517,9 @@
    uint8_t synthesized[VARYING_SLOT_MAX] = {0};
    bool did_synthesize = false;
    bool do_fixup = false;
+   struct harmonized_slot harmonized[ZINK_HARMONIZE_MAX];
+   unsigned n_harmonized = 0;
+   bool did_harmonize = false;
    nir_shader *nir = producer->info.stage == MESA_SHADER_TESS_CTRL ? producer : consumer;
    nir_variable *var = nir_find_variable_with_location(producer, nir_var_shader_out, VARYING_SLOT_PSIZ);
    if (var) {
@@ -3226,12 +3557,33 @@
    } else {
       nir_foreach_variable_with_modes(var_out, producer, nir_var_shader_out)
          assign_producer_var_io(producer->info.stage, var_out, &io);
+      if (assign_io_logged <= 24)
+         mesa_loge("ZINK: assign_io producer assigned pair=%08x/%08x", producer_hash, fragment_hash);
+      if (producer->info.stage == MESA_SHADER_VERTEX &&
+          consumer->info.stage == MESA_SHADER_FRAGMENT &&
+          zink_needs_varying_synthesis(screen)) {
+         did_harmonize = harmonize_split_io(producer, consumer, harmonized, &n_harmonized,
+                                            producer_hash, fragment_hash);
+         if (did_harmonize)
+            do_fixup = true;
+         if (assign_io_logged <= 24)
+            mesa_loge("ZINK: assign_io harmonise done applied=%u slots=%u pair=%08x/%08x",
+                      (unsigned)did_harmonize, n_harmonized, producer_hash, fragment_hash);
+      }
       if (consumer->info.stage == MESA_SHADER_FRAGMENT &&
           zink_needs_varying_synthesis(screen)) {
+         unsigned fs_inputs = 0;
+         nir_foreach_variable_with_modes(vin_count, consumer, nir_var_shader_in)
+            fs_inputs++;
          did_synthesize = synthesize_missing_fs_inputs(producer, consumer, &io, synthesized,
                                                       producer_hash, fragment_hash);
+         mesa_logi("ZINK: varying synthesis last-vs=%08x fs=%08x fs_inputs=%u result=%s",
+                   producer_hash, fragment_hash, fs_inputs,
+                   did_synthesize ? "applied" : "no-change");
          do_fixup |= did_synthesize;
       }
+      if (assign_io_logged <= 24)
+         mesa_loge("ZINK: assign_io consumer assigning pair=%08x/%08x", producer_hash, fragment_hash);
       nir_foreach_variable_with_modes_safe(var_in, consumer, nir_var_shader_in) {
          if (!assign_consumer_var_io(consumer->info.stage, var_in, &io)) {
             do_fixup = true;
@@ -3239,6 +3591,24 @@
             nir_shader_instructions_pass(consumer, rewrite_read_as_0, nir_metadata_dominance, var_in);
          }
       }
+      if (assign_io_logged <= 24)
+         mesa_loge("ZINK: assign_io consumer assigned pair=%08x/%08x", producer_hash, fragment_hash);
+      for (unsigned i = 0; i < n_harmonized; i++) {
+         unsigned driver_location = UINT_MAX;
+         nir_foreach_variable_with_modes(var_log, producer, nir_var_shader_out)
+            if (var_log->data.location == (int)harmonized[i].slot)
+               driver_location = var_log->data.driver_location;
+         if (driver_location == UINT_MAX)
+            nir_foreach_variable_with_modes(var_log, consumer, nir_var_shader_in)
+               if (var_log->data.location == (int)harmonized[i].slot)
+                  driver_location = var_log->data.driver_location;
+         mesa_logi("ZINK: harmonised split varying slot=%u driver_location=%u parts=%u frac=%u vec=%u "
+                   "producer=%u consumer=%u last-vs=%08x fs=%08x",
+                   harmonized[i].slot, driver_location, harmonized[i].parts,
+                   harmonized[i].frac, harmonized[i].vec,
+                   (unsigned)harmonized[i].producer_side, (unsigned)harmonized[i].consumer_side,
+                   producer_hash, fragment_hash);
+      }
       if (consumer->info.stage == MESA_SHADER_FRAGMENT && screen->driver_compiler_workarounds.needs_sanitised_layer)
          do_fixup |= clamp_layer_output(producer, consumer, &io.reserved);
    }
@@ -3252,12 +3622,16 @@
             do_fixup |= nir_shader_intrinsics_pass(consumer, fill_zero_reads, nir_metadata_dominance, &wc);
       }
    }
+   if (assign_io_logged <= 24)
+      mesa_loge("ZINK: assign_io fixup start fixup=%u synth=%u harm=%u pair=%08x/%08x",
+                (unsigned)do_fixup, (unsigned)did_synthesize, (unsigned)did_harmonize,
+                producer_hash, fragment_hash);
    if (!do_fixup)
-      return did_synthesize;
+      return did_synthesize || did_harmonize;
    nir_fixup_deref_modes(nir);
    NIR_PASS_V(nir, nir_remove_dead_variables, nir_var_shader_temp, NULL);
    optimize_nir(nir, NULL, true);
-   return did_synthesize;
+   return did_synthesize || did_harmonize;
 }
 
 /* all types that hit this function contain something that is 64bit */
@@ -3635,6 +4009,111 @@
    }
 }
 
+/* ---- captured SPIR-V for the interface dump ----------------------------
+ * compile_module() hands the SPIR-V to the returned zink_shader_object and
+ * frees it as soon as the VkShaderModule exists, so there is nothing to read
+ * back when a pipeline is refused. Keep the last vertex and fragment modules
+ * here, keyed by shader hash, so the failure path can print the declarations
+ * the refused pipeline was actually built from.
+ */
+#define ZINK_IFACE_RING 32
+
+struct iface_spv_entry {
+   uint64_t key;
+   uint32_t *words;
+   size_t num_words;
+};
+
+static struct iface_spv_entry iface_ring[ZINK_IFACE_RING];
+static unsigned iface_ring_count;
+static unsigned iface_ring_next;
+static bool iface_capture_reported;
+static simple_mtx_t iface_ring_lock = SIMPLE_MTX_INITIALIZER;
+
+static const char *
+iface_stage_tag(gl_shader_stage stage)
+{
+   switch (stage) {
+   case MESA_SHADER_VERTEX: return "vs";
+   case MESA_SHADER_TESS_CTRL: return "tcs";
+   case MESA_SHADER_TESS_EVAL: return "tes";
+   case MESA_SHADER_GEOMETRY: return "gs";
+   case MESA_SHADER_FRAGMENT: return "fs";
+   case MESA_SHADER_COMPUTE: return "cs";
+   default: return "??";
+   }
+}
+
+static uint64_t
+iface_ring_key(struct zink_shader *zs)
+{
+   return ((uint64_t)zs->hash << 8) | (unsigned)zs->info.stage;
+}
+
+static void
+zink_iface_capture(struct zink_shader *zs, struct spirv_shader *spirv)
+{
+   if (!zs || !spirv || !spirv->words || !spirv->num_words)
+      return;
+   if (zs->info.stage != MESA_SHADER_VERTEX && zs->info.stage != MESA_SHADER_FRAGMENT)
+      return;
+
+   uint32_t *copy = malloc(spirv->num_words * sizeof(uint32_t));
+   if (!copy)
+      return;
+   memcpy(copy, spirv->words, spirv->num_words * sizeof(uint32_t));
+
+   const uint64_t key = iface_ring_key(zs);
+   bool first = false;
+
+   simple_mtx_lock(&iface_ring_lock);
+   unsigned slot = ZINK_IFACE_RING;
+   for (unsigned i = 0; i < iface_ring_count; i++) {
+      if (iface_ring[i].key == key) {
+         slot = i;
+         break;
+      }
+   }
+   if (slot == ZINK_IFACE_RING) {
+      if (iface_ring_count < ZINK_IFACE_RING) {
+         slot = iface_ring_count++;
+      } else {
+         slot = iface_ring_next;
+         iface_ring_next = (iface_ring_next + 1) % ZINK_IFACE_RING;
+      }
+   }
+   free(iface_ring[slot].words);
+   iface_ring[slot].key = key;
+   iface_ring[slot].words = copy;
+   iface_ring[slot].num_words = spirv->num_words;
+   first = !iface_capture_reported;
+   iface_capture_reported = true;
+   simple_mtx_unlock(&iface_ring_lock);
+
+   if (first)
+      mesa_logi("ZINK: iface capture active first=%s/%08x words=%zu",
+                iface_stage_tag(zs->info.stage), zs->hash, spirv->num_words);
+}
+
+const uint32_t *
+zink_iface_lookup(struct zink_shader *zs, size_t *num_words)
+{
+   const uint32_t *ret = NULL;
+   if (!zs || !num_words)
+      return NULL;
+   const uint64_t key = iface_ring_key(zs);
+   simple_mtx_lock(&iface_ring_lock);
+   for (unsigned i = 0; i < iface_ring_count; i++) {
+      if (iface_ring[i].key == key) {
+         ret = iface_ring[i].words;
+         *num_words = iface_ring[i].num_words;
+         break;
+      }
+   }
+   simple_mtx_unlock(&iface_ring_lock);
+   return ret;
+}
+
 struct zink_shader_object
 zink_shader_spirv_compile(struct zink_screen *screen, struct zink_shader *zs, struct spirv_shader *spirv, bool can_shobj, struct zink_program *pg)
 {
@@ -3644,6 +4123,8 @@
    if (!spirv)
       spirv = zs->spirv;
 
+   zink_iface_capture(zs, spirv);
+
    if (zink_debug & ZINK_DEBUG_SPIRV) {
       char buf[256];
       static int i;
@@ -6681,7 +7162,11 @@
    if (nir->xfb_info && nir->xfb_info->output_count && nir->info.outputs_written)
       update_so_info(zs, nir, nir->info.outputs_written, have_psiz);
    zink_shader_serialize_blob(nir, &zs->blob);
+   /* info.name was copied onto the shader at creation; nir->info.name points
+    * into the NIR, which is freed once compilation finishes, so keep the copy */
+   const char *shader_name = zs->info.name;
    memcpy(&zs->info, &nir->info, sizeof(nir->info));
+   zs->info.name = shader_name;
 }
 
 char *
@@ -6999,3 +7484,149 @@
    nir_print_shader(nir, fp);
    ralloc_free(nir);
 }
+#ifdef ZINK_SYNTH_LOCAL_TEST
+#include "compiler/spirv/spirv.h"
+
+static void
+check_component_3(unsigned target, bool split, bool deref)
+{
+   struct zink_screen screen = {0};
+   screen.info.driver_props.driverID = VK_DRIVER_ID_MOLTENVK;
+   screen.spirv_version = SPIRV_VERSION(1, 5);
+   struct zink_shader_info sinfo = {0};
+   const nir_shader_compiler_options options = {0};
+   nir_builder vs = nir_builder_init_simple_shader(MESA_SHADER_VERTEX, &options, "partial slot VS");
+   nir_builder fs = nir_builder_init_simple_shader(MESA_SHADER_FRAGMENT, &options, "partial slot FS");
+   vs.shader->info.io_lowered = !deref;
+   fs.shader->info.io_lowered = true;
+   if (target) {
+      nir_variable *p = nir_variable_create(vs.shader, nir_var_shader_out, glsl_float_type(), "preceding_slot");
+      p->data.location = VARYING_SLOT_VAR0;
+      nir_store_output(&vs, nir_imm_float(&vs, 1), nir_imm_int(&vs, 0), .base = 0,
+                       .write_mask = 1, .src_type = nir_type_float32,
+                       .io_semantics = (nir_io_semantics){.location = VARYING_SLOT_VAR0, .num_slots = 1});
+   }
+   unsigned slot = VARYING_SLOT_VAR0 + target;
+   nir_variable *p = nir_variable_create(vs.shader, nir_var_shader_out, glsl_vec_type(deref ? 4 : 3), "vertex_xyz");
+   p->data.location = slot;
+   if (deref)
+      nir_store_deref(&vs, nir_build_deref_var(&vs, p), nir_imm_vec4(&vs, 1, 2, 3, 9), 7);
+   else
+      nir_store_output(&vs, nir_imm_vec3(&vs, 1, 2, 3), nir_imm_int(&vs, 0), .base = target,
+                    .write_mask = 7, .src_type = nir_type_float32,
+                    .io_semantics = (nir_io_semantics){.location = slot, .num_slots = 1});
+   nir_variable *q = nir_variable_create(fs.shader, nir_var_shader_in, glsl_vec_type(split ? 1 : 4), "fragment_w");
+   q->data.location = slot;
+   q->data.location_frac = split ? 3 : 0;
+   q->data.interpolation = INTERP_MODE_FLAT;
+   nir_def *frag = nir_load_input(&fs, split ? 1 : 4, 32, nir_imm_int(&fs, 0), .base = target, .component = split ? 3 : 0,
+                                 .dest_type = nir_type_float32,
+                                 .io_semantics = (nir_io_semantics){.location = slot, .num_slots = 1});
+   nir_variable *color = nir_variable_create(fs.shader, nir_var_shader_out, glsl_vec4_type(), "color");
+   color->data.location = FRAG_RESULT_DATA0;
+   nir_store_deref(&fs, nir_build_deref_var(&fs, color), split ? nir_vec4(&fs, frag, frag, frag, frag) : frag, 15);
+   zink_compiler_assign_io(&screen, vs.shader, fs.shader, 0x100+target, 0x200+target);
+   if (q->data.driver_location != target)
+      abort();
+   add_derefs(fs.shader);
+   optimize_nir(fs.shader, NULL, true);
+   prune_io(fs.shader);
+   NIR_PASS_V(fs.shader, nir_convert_from_ssa, true, false);
+   struct spirv_shader *fspv = nir_to_spirv(fs.shader, &sinfo, &screen);
+   if (!fspv) abort();
+   if (!split) {
+      FILE *out = fopen("/tmp/zink-v2-fs.spv", "wb");
+      fwrite(fspv->words, 4, fspv->num_words, out);
+      fclose(out);
+   }
+   if (split) {
+   uint32_t input_comp = 0, input_location = 0;
+   for (size_t i = 5; i < fspv->num_words; i += fspv->words[i] >> 16) {
+      const uint32_t *w = fspv->words + i;
+      if ((w[0] & 0xffff) == SpvOpDecorate && w[2] == SpvDecorationComponent && w[3] == 3) input_comp = w[1];
+   }
+   for (size_t i = 5; i < fspv->num_words; i += fspv->words[i] >> 16) {
+      const uint32_t *w = fspv->words + i;
+      if (w[1] == input_comp && (w[0] & 0xffff) == SpvOpDecorate && w[2] == SpvDecorationLocation && w[3] == target) input_location = w[1];
+   }
+   if (!input_comp || input_location != input_comp) abort();
+   }
+   spirv_shader_delete(fspv);
+   add_derefs(vs.shader);
+   optimize_nir(vs.shader, NULL, true);
+   prune_io(vs.shader);
+   NIR_PASS_V(vs.shader, nir_convert_from_ssa, true, false);
+   struct spirv_shader *spv = nir_to_spirv(vs.shader, &sinfo, &screen);
+   if (!spv) abort();
+   if (!split) {
+      uint32_t ft = 0, vec4 = 0, outptr = 0, output = 0, loc = UINT32_MAX;
+      uint32_t idx3 = 0, wptr = 0, float_zero = 0, zero_comp = 0, w_zero = 0;
+      bool have_store = false;
+      for (size_t i=5; i<spv->num_words; i += spv->words[i] >> 16) {
+         const uint32_t *w = spv->words+i;
+         switch (w[0] & 0xffff) {
+         case SpvOpTypeFloat: if (w[2]==32) ft=w[1]; break;
+         case SpvOpTypeVector: if(w[2]==ft && w[3]==4) vec4=w[1]; break;
+         case SpvOpTypePointer: if(w[2]==SpvStorageClassOutput && w[3]==vec4) outptr=w[1]; break;
+         case SpvOpVariable: if(w[1]==outptr && w[3]==SpvStorageClassOutput) output=w[2]; break;
+         case SpvOpConstant:
+            if(w[3]==3) idx3=w[2];
+            if(w[1]==ft && w[3]==0) float_zero=w[2];
+            break;
+         case SpvOpConstantComposite: if(w[1]==vec4 && w[6]==float_zero && float_zero) zero_comp=w[2]; break;
+         case SpvOpCompositeExtract: if(w[3]==zero_comp && w[4]==3 && zero_comp) w_zero=w[2]; break;
+         case SpvOpAccessChain: if(w[3]==output && w[4]==idx3 && idx3) wptr=w[2]; break;
+         case SpvOpStore: if(w[1]==wptr && wptr && (w[2]==float_zero || w[2]==w_zero) && float_zero) have_store=true; break;
+         default: break;
+         }
+      }
+      for (size_t i=5; i<spv->num_words; i += spv->words[i] >> 16) {
+         const uint32_t *w = spv->words+i;
+         if (w[1]==output && (w[0] & 0xffff)==SpvOpDecorate && w[2]==SpvDecorationLocation) loc=w[3];
+      }
+      FILE *out = fopen("/tmp/zink-v2-vs.spv", "wb");
+      fwrite(spv->words, 4, spv->num_words, out);
+      fclose(out);
+      if (!output || loc != target || !have_store) abort();
+      printf("PASS: unsplit location %u has a float32 vec4 output and a zero store to w (deref=%d)\n", target, deref);
+      return;
+   }
+   uint32_t loc = 0, component = 0, type = 0, pointer = 0, id = 0;
+   bool store = false;
+   for (size_t i = 5; i < spv->num_words; i += spv->words[i] >> 16) {
+      const uint32_t *w = spv->words + i;
+      switch (w[0] & 0xffff) {
+      case SpvOpDecorate:
+         if (w[2] == SpvDecorationLocation && w[3] == target && w[1] == component) loc = w[1];
+         if (w[2] == SpvDecorationComponent && w[3] == 3) component = w[1];
+         break;
+      case SpvOpTypeFloat: if (w[2] == 32) type = w[1]; break;
+      case SpvOpTypePointer: if (w[2] == SpvStorageClassOutput && w[3] == type) pointer = w[1]; break;
+      case SpvOpVariable: if (w[1] == pointer && w[2] == component && w[3] == SpvStorageClassOutput) id = w[2]; break;
+      case SpvOpStore: if (w[1] == id && id) store = true; break;
+      default: break;
+      }
+   }
+   for (size_t i = 5; i < spv->num_words; i += spv->words[i] >> 16) {
+      const uint32_t *w = spv->words + i;
+      if ((w[0] & 0xffff) == SpvOpDecorate && w[1] == id && w[2] == SpvDecorationLocation && w[3] == target) loc = id;
+   }
+   if (!loc || loc != component || component != id || !store) abort();
+   printf("PASS: output Location %u Component 3 is float32 and has OpStore\n", target);
+   spirv_shader_delete(spv);
+   ralloc_free(vs.shader);
+   ralloc_free(fs.shader);
+}
+
+int main(void)
+{
+   glsl_type_singleton_init_or_ref();
+   check_component_3(0, true, false);
+   check_component_3(1, true, false);
+   check_component_3(0, false, false);
+   check_component_3(1, false, false);
+   check_component_3(0, false, true);
+   glsl_type_singleton_decref();
+   return 0;
+}
+#endif
--- a/src/gallium/drivers/zink/zink_compiler.h
+++ b/src/gallium/drivers/zink/zink_compiler.h
@@ -69,6 +69,11 @@
 bool
 zink_compiler_assign_io(struct zink_screen *screen, nir_shader *producer, nir_shader *consumer,
                         uint32_t producer_hash, uint32_t fragment_hash);
+
+/* SPIR-V captured at compile time for the interface dump; NULL when this
+ * shader's module was not retained (only vertex and fragment are). */
+const uint32_t *
+zink_iface_lookup(struct zink_shader *zs, size_t *num_words);
 /* pass very large shader key data with extra_data */
 struct zink_shader_object
 zink_shader_compile(struct zink_screen *screen, bool can_shobj, struct zink_shader *zs, nir_shader *nir, const struct zink_shader_key *key, const void *extra_data, struct zink_program *pg);
--- a/src/gallium/drivers/zink/zink_pipeline.c
+++ b/src/gallium/drivers/zink/zink_pipeline.c
@@ -33,12 +33,222 @@
 #include "zink_screen.h"
 #include "zink_state.h"
 
+#include <inttypes.h>
+
+#include "util/simple_mtx.h"
 #include "util/u_debug.h"
 #include "util/u_prim.h"
 
 /* Pipeline creation failure is negative-cached by the callers, so this
  * logs once per shader pair/state; include the identifiers zink has
  * (shader name + hash) so the failing pair can be found in a dump. */
+/* ---- interface dump for refused pipelines -------------------------------
+ * Decodes the SPIR-V we hand to the driver and prints every Input/Output
+ * variable with the decorations that SPIRV-Cross turns into MSL member names
+ * and types: Location, Component, RelaxedPrecision and interpolation. Also
+ * writes the raw modules beside the instance so the same SPIRV-Cross MoltenVK
+ * pins can translate them offline. Bounded: one dump per distinct pair, a
+ * handful of pairs, a handful of variables each.
+ */
+#define ZINK_IFACE_MAX_DECOR 96
+#define ZINK_IFACE_MAX_VARS 40
+#define ZINK_IFACE_MAX_PAIRS 8
+
+#define SPV_OP_TYPE_FLOAT 22
+#define SPV_OP_TYPE_VECTOR 23
+#define SPV_OP_TYPE_POINTER 32
+#define SPV_OP_VARIABLE 59
+#define SPV_OP_DECORATE 71
+#define SPV_DECOR_RELAXED 0
+#define SPV_DECOR_NOPERSP 13
+#define SPV_DECOR_FLAT 14
+#define SPV_DECOR_PATCH 15
+#define SPV_DECOR_CENTROID 16
+#define SPV_DECOR_SAMPLE 17
+#define SPV_DECOR_LOCATION 30
+#define SPV_DECOR_COMPONENT 31
+
+struct iface_decor {
+   uint32_t id;
+   uint32_t location, component;
+   bool has_location, has_component, relaxed, flat, nopersp, centroid, sample, patch;
+};
+
+static const char *
+iface_type_name(const uint32_t *words, size_t n, uint32_t id,
+                unsigned *bits, unsigned *comps, char *buf, size_t buflen)
+{
+   *bits = 0;
+   *comps = 0;
+   for (size_t i = 5; i < n;) {
+      uint32_t wc = words[i] >> 16, op = words[i] & 0xffff;
+      if (!wc)
+         break;
+      if (op == SPV_OP_TYPE_FLOAT && words[i + 1] == id) {
+         *bits = words[i + 2];
+         *comps = 1;
+         snprintf(buf, buflen, "float%u", *bits);
+         return buf;
+      }
+      if (op == SPV_OP_TYPE_VECTOR && words[i + 1] == id) {
+         unsigned cb = 0, cc = 0;
+         char inner[32];
+         iface_type_name(words, n, words[i + 2], &cb, &cc, inner, sizeof(inner));
+         *bits = cb;
+         *comps = words[i + 3];
+         snprintf(buf, buflen, "%sx%u", inner, *comps);
+         return buf;
+      }
+      if (op == SPV_OP_TYPE_POINTER && words[i + 1] == id)
+         return iface_type_name(words, n, words[i + 3], bits, comps, buf, buflen);
+      i += wc;
+   }
+   snprintf(buf, buflen, "id%u", id);
+   return buf;
+}
+
+static void
+dump_stage_iface(const char *stage, struct zink_shader *zs, uint64_t pair)
+{
+   size_t n = 0;
+   const uint32_t *words = zink_iface_lookup(zs, &n);
+   if (!words || !n) {
+      mesa_logi("ZINK: iface pair=%016" PRIx64 " %s hash=%08x no captured spirv",
+                pair, stage, zs ? zs->hash : 0);
+      return;
+   }
+   struct iface_decor dec[ZINK_IFACE_MAX_DECOR] = {0};
+   unsigned ndec = 0;
+
+   for (size_t i = 5; i < n;) {
+      uint32_t wc = words[i] >> 16, op = words[i] & 0xffff;
+      if (!wc)
+         break;
+      if (op == SPV_OP_DECORATE && wc >= 3) {
+         uint32_t target = words[i + 1], d = words[i + 2];
+         struct iface_decor *e = NULL;
+         for (unsigned k = 0; k < ndec; k++) {
+            if (dec[k].id == target) {
+               e = &dec[k];
+               break;
+            }
+         }
+         if (!e && ndec < ZINK_IFACE_MAX_DECOR) {
+            e = &dec[ndec++];
+            e->id = target;
+         }
+         if (e) {
+            switch (d) {
+            case SPV_DECOR_LOCATION:
+               e->has_location = true;
+               e->location = words[i + 3];
+               break;
+            case SPV_DECOR_COMPONENT:
+               e->has_component = true;
+               e->component = words[i + 3];
+               break;
+            case SPV_DECOR_RELAXED: e->relaxed = true; break;
+            case SPV_DECOR_FLAT: e->flat = true; break;
+            case SPV_DECOR_NOPERSP: e->nopersp = true; break;
+            case SPV_DECOR_CENTROID: e->centroid = true; break;
+            case SPV_DECOR_SAMPLE: e->sample = true; break;
+            case SPV_DECOR_PATCH: e->patch = true; break;
+            default: break;
+            }
+         }
+      }
+      i += wc;
+   }
+
+   unsigned nvar = 0;
+   for (size_t i = 5; i < n && nvar < ZINK_IFACE_MAX_VARS;) {
+      uint32_t wc = words[i] >> 16, op = words[i] & 0xffff;
+      if (!wc)
+         break;
+      if (op == SPV_OP_VARIABLE && wc >= 4) {
+         uint32_t type_id = words[i + 1], id = words[i + 2], storage = words[i + 3];
+         if (storage == 1 || storage == 3) {
+            struct iface_decor *e = NULL;
+            for (unsigned k = 0; k < ndec; k++) {
+               if (dec[k].id == id) {
+                  e = &dec[k];
+                  break;
+               }
+            }
+            unsigned bits = 0, comps = 0;
+            char buf[40];
+            iface_type_name(words, n, type_id, &bits, &comps, buf, sizeof(buf));
+            mesa_logi("ZINK: iface pair=%016" PRIx64 " %s %s id=%u loc=%d comp=%u type=%s "
+                      "bits=%u comps=%u relaxed=%u flat=%u nopersp=%u centroid=%u sample=%u patch=%u",
+                      pair, stage, storage == 1 ? "IN" : "OUT", id,
+                      e && e->has_location ? (int)e->location : -1,
+                      e && e->has_component ? e->component : 0,
+                      buf, bits, comps,
+                      e ? (unsigned)e->relaxed : 0, e ? (unsigned)e->flat : 0,
+                      e ? (unsigned)e->nopersp : 0, e ? (unsigned)e->centroid : 0,
+                      e ? (unsigned)e->sample : 0, e ? (unsigned)e->patch : 0);
+            nvar++;
+         }
+      }
+      i += wc;
+   }
+}
+
+static void
+zink_dump_gfx_interface(struct zink_gfx_program *prog)
+{
+   struct zink_shader *vs = prog->shaders[MESA_SHADER_VERTEX];
+   struct zink_shader *fs = prog->shaders[MESA_SHADER_FRAGMENT];
+   uint64_t pair = ((uint64_t)(vs ? vs->hash : 0) << 32) | (fs ? fs->hash : 0);
+   static uint64_t seen[ZINK_IFACE_MAX_PAIRS];
+   static unsigned nseen;
+   static simple_mtx_t lock = SIMPLE_MTX_INITIALIZER;
+   bool already = false;
+
+   simple_mtx_lock(&lock);
+   for (unsigned i = 0; i < nseen; i++) {
+      if (seen[i] == pair)
+         already = true;
+   }
+   if (!already && nseen < ZINK_IFACE_MAX_PAIRS)
+      seen[nseen++] = pair;
+   simple_mtx_unlock(&lock);
+   if (already)
+      return;
+
+   dump_stage_iface("VS", vs, pair);
+   dump_stage_iface("FS", fs, pair);
+
+   struct zink_shader *stages[2] = {vs, fs};
+   const char *tags[2] = {"vs", "fs"};
+   for (unsigned s = 0; s < 2; s++) {
+      size_t nwords = 0;
+      const uint32_t *words = zink_iface_lookup(stages[s], &nwords);
+      if (!words || !nwords)
+         continue;
+      char name[512];
+      snprintf(name, sizeof(name), "zink-iface-%016" PRIx64 "-%s.spv", pair, tags[s]);
+      FILE *f = fopen(name, "wb");
+      if (!f) {
+         const char *tmp = getenv("TMPDIR");
+         if (tmp && tmp[0]) {
+            snprintf(name, sizeof(name), "%s/zink-iface-%016" PRIx64 "-%s.spv",
+                     tmp, pair, tags[s]);
+            f = fopen(name, "wb");
+         }
+      }
+      if (!f) {
+         mesa_logi("ZINK: iface %s spv file open failed", tags[s]);
+         continue;
+      }
+      if (fwrite(words, 4, nwords, f) != nwords)
+         mesa_logi("ZINK: iface %s spv short write", tags[s]);
+      fclose(f);
+      mesa_logi("ZINK: iface wrote %s (%zu words)", name, nwords);
+   }
+}
+/* ----------------------------------------------------------------------- */
+
 static void
 log_gfx_pipeline_failure(struct zink_gfx_program *prog, VkResult result)
 {
@@ -59,6 +269,7 @@
              prog->varying_synthesis == 2 ? "applied" :
              prog->varying_synthesis == 1 ? "ran-no-change" : "not-run",
              (unsigned)prog->is_separable);
+   zink_dump_gfx_interface(prog);
 }
 
 VkPipeline
--- a/src/gallium/drivers/zink/zink_program.c
+++ b/src/gallium/drivers/zink/zink_program.c
@@ -34,6 +34,8 @@
 #include "zink_state.h"
 #include "zink_inlines.h"
 
+#include <pthread.h>
+
 #include "util/memstream.h"
 #include "util/u_debug.h"
 #include "util/u_memory.h"
@@ -1012,13 +1014,22 @@
           nir_shader *shaders[ZINK_GFX_SHADER_COUNT], struct zink_gfx_program *prog)
 {
    for (unsigned i = 0; i < MESA_SHADER_FRAGMENT;) {
+      /* the pairing producer is the stage this search starts from; the loop
+       * below advances `i` across empty stages, so `i` at the call is the
+       * stage before the consumer, not the producer */
+      const unsigned producer_idx = i;
       nir_shader *producer = shaders[i];
+      if (!producer) {
+         i++;
+         continue;
+      }
       for (unsigned j = i + 1; j < ZINK_GFX_SHADER_COUNT; i++, j++) {
          nir_shader *consumer = shaders[j];
          if (!consumer)
             continue;
          bool synthesized = zink_compiler_assign_io(screen, producer, consumer,
-                                                    prog->shaders[i]->hash, prog->shaders[j]->hash);
+                                                    prog->shaders[producer_idx]->hash,
+                                                    prog->shaders[j]->hash);
          if (j == MESA_SHADER_FRAGMENT && screen->driver_compiler_workarounds.needs_varying_synthesis)
             prog->varying_synthesis = synthesized ? 2 : 1;
          i = j;
@@ -1172,18 +1183,38 @@
 {
    struct zink_screen *screen = zink_screen(ctx->base.screen);
    nir_shader *nir[ZINK_GFX_SHADER_COUNT];
+   static unsigned gfx_program_init_logged;
+   const bool log_init = gfx_program_init_logged < 12;
+
+   if (log_init) {
+      mesa_loge("ZINK: gfx_program_init enter prog=%p ctx=%p stages=0x%x thread=%lu",
+                (void *)prog, (void *)ctx, prog->stages_present,
+                (unsigned long)pthread_self());
+      gfx_program_init_logged++;
+   }
 
    /* iterate in reverse order to create TES before generated TCS */
    for (int i = MESA_SHADER_FRAGMENT; i >= MESA_SHADER_VERTEX; i--) {
       if (prog->shaders[i]) {
+         if (log_init)
+            mesa_loge("ZINK: gfx_program_init stage=%d zs=%p zs_stage=%d blob=%p blob_size=%zu signalled=%d",
+                      i, (void *)prog->shaders[i], (int)prog->shaders[i]->info.stage,
+                      (void *)prog->shaders[i]->blob.data, prog->shaders[i]->blob.size,
+                      (int)util_queue_fence_is_signalled(&prog->shaders[i]->precompile.fence));
          util_queue_fence_wait(&prog->shaders[i]->precompile.fence);
+         if (log_init)
+            mesa_loge("ZINK: gfx_program_init stage=%d waited", i);
          /* this may have already been precompiled for separate shader */
          if (i == MESA_SHADER_TESS_CTRL && prog->shaders[i]->non_fs.is_generated && prog->shaders[MESA_SHADER_TESS_CTRL]->nir)
             zink_shader_tcs_init(screen, prog->shaders[MESA_SHADER_TESS_CTRL], nir[MESA_SHADER_TESS_EVAL], &nir[i]);
          else
             nir[i] = zink_shader_deserialize(screen, prog->shaders[i]);
+         if (log_init)
+            mesa_loge("ZINK: gfx_program_init stage=%d nir=%p", i, (void *)nir[i]);
       } else {
          nir[i] = NULL;
+         if (log_init)
+            mesa_loge("ZINK: gfx_program_init stage=%d empty", i);
       }
    }
    assign_io(screen, nir, prog);
--- a/src/gallium/drivers/zink/zink_screen.c
+++ b/src/gallium/drivers/zink/zink_screen.c
@@ -3177,6 +3177,11 @@
       screen->info.have_EXT_shader_object = false;
    if (screen->info.have_EXT_shader_object)
       screen->have_full_ds3 = true;
+   mesa_loge("ZINK: screen paths optimal_keys=%u gpl=%u shader_object=%u maintenance5=%u",
+             (unsigned)screen->optimal_keys,
+             (unsigned)screen->info.have_EXT_graphics_pipeline_library,
+             (unsigned)screen->info.have_EXT_shader_object,
+             (unsigned)screen->info.have_KHR_maintenance5);
 }
 
 static struct disk_cache *
@@ -3316,6 +3321,9 @@
    else
       screen->threaded_submit = screen->threaded;
    screen->abort_on_hang = debug_get_bool_option("ZINK_HANG_ABORT", false);
+   mesa_loge("ZINK: threaded context %s (GALLIUM_THREAD=%s)",
+             screen->threaded ? "enabled" : "disabled",
+             getenv("GALLIUM_THREAD") ? getenv("GALLIUM_THREAD") : "unset");
 
 
    u_trace_state_init();
MESA_PATCH
# the call site must use the producer stage index, not the loop index
grep -q 'prog->shaders\[producer_idx\]->hash' src/gallium/drivers/zink/zink_program.c
# and the interface pass must be present in the same file
grep -q 'zink_compiler_assign_io(screen, producer, consumer,' src/gallium/drivers/zink/zink_program.c
python3 -m venv "$work/venv"
export PATH="$work/venv/bin:$PATH"
python -m pip install --disable-pip-version-check meson==1.10.2 Mako==1.3.10 packaging==25.0 PyYAML==6.0.3 ninja==1.13.0
cat > "$work/ios-arm64.ini" <<CROSS
[binaries]
c = ['xcrun', '-sdk', 'iphoneos', 'clang']
cpp = ['xcrun', '-sdk', 'iphoneos', 'clang++']
objc = ['xcrun', '-sdk', 'iphoneos', 'clang']
ar = ['xcrun', '-sdk', 'iphoneos', 'ar']
strip = ['xcrun', '-sdk', 'iphoneos', 'strip']
pkg-config = 'false'

[built-in options]
c_args = ['-arch', 'arm64', '-isysroot', '$sdk', '-miphoneos-version-min=17.0', '-DVK_USE_PLATFORM_METAL_EXT=1', '-DVK_USE_PLATFORM_IOS_MVK=1']
cpp_args = ['-arch', 'arm64', '-isysroot', '$sdk', '-miphoneos-version-min=17.0', '-DVK_USE_PLATFORM_METAL_EXT=1', '-DVK_USE_PLATFORM_IOS_MVK=1']
objc_args = ['-arch', 'arm64', '-isysroot', '$sdk', '-miphoneos-version-min=17.0', '-DVK_USE_PLATFORM_METAL_EXT=1', '-DVK_USE_PLATFORM_IOS_MVK=1']
c_link_args = ['-arch', 'arm64', '-isysroot', '$sdk', '-miphoneos-version-min=17.0']
cpp_link_args = ['-arch', 'arm64', '-isysroot', '$sdk', '-miphoneos-version-min=17.0']
objc_link_args = ['-arch', 'arm64', '-isysroot', '$sdk', '-miphoneos-version-min=17.0']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'darwin'
subsystem = 'ios'
kernel = 'xnu'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
CROSS
meson setup "$work/build" --cross-file "$work/ios-arm64.ini" \
  --buildtype=release -Db_ndebug=true --wrap-mode=nodownload \
  -Dplatforms= -Dgallium-drivers=softpipe,zink -Dvulkan-drivers= \
  -Dosmesa=true -Dopengl=true -Dshared-glapi=disabled \
  -Dgles1=disabled -Dgles2=disabled -Dglx=disabled -Degl=disabled -Dgbm=disabled \
  -Dllvm=disabled -Dxmlconfig=disabled -Dshader-cache=enabled -Dzlib=enabled \
  -Dzstd=disabled -Dlibunwind=disabled -Dvalgrind=disabled -Dlmsensors=disabled \
  -Dexpat=disabled -Dbuild-tests=false -Dvideo-codecs= -Dmoltenvk-dir="$work/mvk"
ninja -C "$work/build" -j 3
out="${RUNNER_TEMP:-/tmp}/harmonise-out"
mkdir -p "$out"
lib="$out/libOSMesa.8.dylib"
cp -L "$work/build/src/gallium/targets/osmesa/libOSMesa.8.dylib" "$lib"
install_name_tool -id '@rpath/libOSMesa.8.dylib' "$lib"
unset CODESIGN_ALLOCATE
codesign --force --sign - "$lib"
codesign --verify --strict "$lib"
[[ "$(lipo -archs "$lib")" == arm64 ]]
xcrun vtool -show-build "$lib" | tee "$out/build-version.txt"
grep -Eq 'platform[[:space:]]+IOS$' "$out/build-version.txt"
grep -Eq 'minos[[:space:]]+17\.0$' "$out/build-version.txt"
xcrun otool -L "$lib" | tee "$out/dependencies.txt"
xcrun otool -D "$lib" | grep -Fx '@rpath/libOSMesa.8.dylib'
xcrun nm -gU -j "$lib" | sort -u > "$out/exports.txt"
base="$GITHUB_WORKSPACE/Natives/resources/Frameworks/libOSMesa.8.dylib"
xcrun nm -gU -j "$base" | grep -E '^_(gl[A-Z]|OSMesa)' | sort -u > "$work/base-exports.txt"
comm -23 "$work/base-exports.txt" "$out/exports.txt" > "$work/missing-exports.txt"
if [[ -s "$work/missing-exports.txt" ]]; then cat "$work/missing-exports.txt"; exit 1; fi
strings "$lib" > "$work/strings.txt"
grep -Fx '@loader_path/libMoltenVK.dylib' "$work/strings.txt"
grep -F 'draw will be skipped' "$work/strings.txt"
grep -F 'Mesa disk cache bypassed' "$work/strings.txt"
grep -F 'varying synthesis %s' "$work/strings.txt"
grep -F 'synthesised varying last-vs=' "$work/strings.txt"
grep -F 'synthesis=%s separable=' "$work/strings.txt"
grep -F 'iface capture active first=' "$work/strings.txt"
grep -F 'iface pair=%016' "$work/strings.txt"
grep -F 'no captured spirv' "$work/strings.txt"
grep -F 'iface wrote %s' "$work/strings.txt"
grep -F 'harmonised split varying slot=' "$work/strings.txt"
grep -F 'harmonise skipped slot=' "$work/strings.txt"
grep -F 'assign_io enter pair=' "$work/strings.txt"
grep -F 'harmonise slot=%u producer_parts=' "$work/strings.txt"
grep -F 'assign_io fixup start fixup=' "$work/strings.txt"
grep -F 'gfx_program_init enter prog=' "$work/strings.txt"
grep -F 'screen paths optimal_keys=' "$work/strings.txt"
grep -F 'threaded context ' "$work/strings.txt"
sym=$(xcrun nm -n "$lib" | awk '$3=="gfx_program_init"{print $1; exit}' || true)
if [[ -n "$sym" ]]; then
  start=$((16#$sym)); end=$((start+0x260))
  echo "gfx_program_init at 0x$sym, window 0x$(printf %x $start)..0x$(printf %x $end)"
  xcrun llvm-objdump --disassemble --no-show-raw-insn --start-address=$start --stop-address=$end "$lib" 2>/dev/null | head -160 || echo 'llvm-objdump unavailable'
else
  echo 'gfx_program_init symbol not found'
fi
xcrun nm -gU -j "$GITHUB_WORKSPACE/Natives/resources/Frameworks/libMoltenVK.dylib" > "$work/mvk-exports.txt"
grep -Fx '_vkGetInstanceProcAddr' "$work/mvk-exports.txt"
grep -Fx '_vkGetDeviceProcAddr' "$work/mvk-exports.txt"
shasum -a 256 "$lib"

cp "$lib" "$cache"
cp "$lib" "$dest"
echo "[harmonise] installed harmonise4 libOSMesa into $dest"
