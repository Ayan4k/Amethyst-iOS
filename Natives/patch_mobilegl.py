#!/usr/bin/env python3
import re
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent

APPLIED = "applied"
SKIPPED = "skipped"
FAILED = "failed"
WARNED = "warned"


def read(path):
    return path.read_text(encoding="utf-8")


def write(path, text):
    path.write_text(text, encoding="utf-8")


def replace_once(path, old, new, marker, label, required=True):
    if not path.is_file():
        print(f"[{label}] {path} not found", file=sys.stderr)
        return FAILED if required else WARNED
    text = read(path)
    if marker in text:
        print(f"[{label}] already applied")
        return SKIPPED
    if text.count(old) != 1:
        print(f"[{label}] expected block found {text.count(old)} times in {path.name}, not touching it", file=sys.stderr)
        return FAILED if required else WARNED
    write(path, text.replace(old, new, 1))
    print(f"[{label}] applied")
    return APPLIED


def ios_visibility(root):
    old = """if (APPLE AND MOBILEGL_IOS)
    target_compile_definitions(${CMAKE_PROJECT_NAME} PUBLIC MOBILEGL_IOS=1 _LIBCPP_DISABLE_AVAILABILITY)"""
    new = """if (APPLE AND MOBILEGL_IOS)
    target_compile_definitions(${CMAKE_PROJECT_NAME} PUBLIC MOBILEGL_IOS=1 _LIBCPP_DISABLE_AVAILABILITY)

    set(MOBILEGL_IOS_EXPORTED_SYMBOLS
        "${CMAKE_CURRENT_SOURCE_DIR}/MobileGL/MG_Impl/DyldInterpose/ExportedSymbols.txt")
    target_link_options(${CMAKE_PROJECT_NAME} PRIVATE
        "LINKER:-exported_symbols_list,${MOBILEGL_IOS_EXPORTED_SYMBOLS}")
    set_property(TARGET ${CMAKE_PROJECT_NAME} APPEND PROPERTY
        LINK_DEPENDS "${MOBILEGL_IOS_EXPORTED_SYMBOLS}")"""
    return replace_once(root / "CMakeLists.txt", old, new, "MOBILEGL_IOS_EXPORTED_SYMBOLS", "ios_visibility")


def ios_resolution(root):
    old = """        VkImageBlit blitRegion{};
        blitRegion.srcSubresource.aspectMask = srcBinding.aspectMask;"""
    new = """        // resolution slider: the source fbo is smaller but the dst rect can end up the same size,
        // so stretch it over the whole swapchain and let the blit scale it
        if (drawIsDefaultFbo) {
            const Int requestedSrcWidth = std::abs(srcX1 - srcX0);
            const Int requestedSrcHeight = std::abs(srcY1 - srcY0);
            const Int requestedDstWidth = std::abs(dstX1 - dstX0);
            const Int requestedDstHeight = std::abs(dstY1 - dstY0);

            const Uint32 framebufferWidth = dstBinding.extent.x();
            const Uint32 framebufferHeight = dstBinding.extent.y();

            const Bool isFullscreenScaledBlit =
                requestedSrcWidth > 0 &&
                requestedSrcHeight > 0 &&
                requestedDstWidth == requestedSrcWidth &&
                requestedDstHeight == requestedSrcHeight &&
                (requestedDstWidth != static_cast<Int>(framebufferWidth) ||
                 requestedDstHeight != static_cast<Int>(framebufferHeight));

            if (isFullscreenScaledBlit) {
                dstX0 = 0;
                dstY0 = 0;
                dstX1 = static_cast<GLint>(framebufferWidth);
                dstY1 = static_cast<GLint>(framebufferHeight);
            }
        }

        VkImageBlit blitRegion{};
        blitRegion.srcSubresource.aspectMask = srcBinding.aspectMask;"""
    target = root / "MobileGL/MG_Backend/DirectVulkan/Renderer/VulkanRenderer.cpp"
    return replace_once(target, old, new, "isFullscreenScaledBlit", "ios_resolution")


def hash_shim(root):
    shim_rel = "MobileGL/MG_Util/Compat/libcxx_hash_shim.cpp"
    anchor = "MobileGL/MG_Util/Debug/Log.cpp"

    src = HERE / "libcxx_hash_shim.cpp"
    dst = root / shim_rel
    if src.is_file():
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        print("[hash_shim] copied libcxx_hash_shim.cpp")
    elif not dst.is_file():
        print(f"[hash_shim] {src} missing and {shim_rel} not in the checkout", file=sys.stderr)
        return FAILED

    target = root / "CMakeLists.txt"
    if not target.is_file():
        print(f"[hash_shim] {target} not found", file=sys.stderr)
        return FAILED
    text = read(target)
    if shim_rel in text:
        print("[hash_shim] cmake entry already there")
        return SKIPPED
    if anchor not in text:
        print(f"[hash_shim] anchor {anchor} not in CMakeLists.txt, upstream moved it", file=sys.stderr)
        return FAILED

    out = []
    done = False
    for line in text.splitlines(keepends=True):
        out.append(line)
        if not done and anchor in line:
            out.append(f"\n    {shim_rel}\n")
            done = True
    write(target, "".join(out))
    print("[hash_shim] applied")
    return APPLIED


def enable_availability(root):
    target = root / "CMakeLists.txt"
    if not target.is_file():
        print(f"[enable_availability] {target} not found", file=sys.stderr)
        return FAILED
    text = read(target)
    if "_LIBCPP_DISABLE_AVAILABILITY" not in text:
        print("[enable_availability] already applied")
        return SKIPPED
    pattern = re.compile(
        r"(target_compile_definitions\(\$\{CMAKE_PROJECT_NAME\}(?:_s)? PUBLIC MOBILEGL_IOS=1) _LIBCPP_DISABLE_AVAILABILITY(\))")
    text, count = pattern.subn(r"\1\2", text)
    if count == 0:
        print("[enable_availability] pattern not found, CMakeLists.txt changed upstream", file=sys.stderr)
        return FAILED
    write(target, text)
    print(f"[enable_availability] applied to {count} target(s)")
    return APPLIED


def build_marker(root):
    old = 'inline const Version CoreVersion = {26, 8, 0, "-dev", VersionType::Development};'
    new = 'inline const Version CoreVersion = {26, 8, 0, "-dev-ame2", VersionType::Development};'
    target = root / "MobileGL/Config.h"
    return replace_once(target, old, new, "-dev-ame2", "build_marker")


def max_texture_size_entry(root):
    old = """    void GetIntegerv(GLenum pname, GLint* params) {
        MGLOG_D("glGetIntegerv, pname: %s", MG_Util::ConvertGLEnumToString(pname).c_str());"""
    new = """    void GetIntegerv(GLenum pname, GLint* params) {
        // Amethyst: log the queries this driver actually serves (bounded, so a frame loop cannot
        // flood the log), then answer GL_MAX_TEXTURE_SIZE before any early return can leave the
        // caller's buffer untouched.
        {
            static int ameLoggedCalls = 0;
            if (pname == GL_MAX_TEXTURE_SIZE || ameLoggedCalls < 200) {
                if (pname != GL_MAX_TEXTURE_SIZE) {
                    ++ameLoggedCalls;
                }
                MGLOG_W("[Amethyst] glGetIntegerv pname 0x%X", static_cast<unsigned>(pname));
            }
        }
        if (pname == GL_MAX_TEXTURE_SIZE && params != nullptr) {
            const Int backendMaxTextureSize = MG_Backend::pActiveBackendObject
                                                  ? MG_Backend::pActiveBackendObject->GetDynamicParameters().MaxTextureSize
                                                  : -1;
            MGLOG_W("[Amethyst] glGetIntegerv(GL_MAX_TEXTURE_SIZE): backend reported %d, answering %d",
                    backendMaxTextureSize, 16384);
            *params = 16384;
            return;
        }
        MGLOG_D("glGetIntegerv, pname: %s", MG_Util::ConvertGLEnumToString(pname).c_str());"""
    target = root / "MobileGL/MG_Impl/GLImpl/Getter/GL_Getter.cpp"
    return replace_once(target, old, new, "answering %d", "max_texture_size_entry")


def max_texture_size_caps(root):
    old = """        m_dynamicParameters.MaxTextureSize = m_vulkanCaps.MaxTextureSize;"""
    new = """        // Amethyst: a backend that reports nothing or a negative limit here rejects every
        // texture the game creates, so keep the stored limit usable.
        m_dynamicParameters.MaxTextureSize = m_vulkanCaps.MaxTextureSize > 0 ? m_vulkanCaps.MaxTextureSize : 16384;"""
    target = root / "MobileGL/MG_Backend/DirectVulkan/BackendObject_DirectVulkan.cpp"
    return replace_once(target, old, new, "keep the stored limit usable", "max_texture_size_caps")


def max_texture_size(root):
    old = """        case GL_MAX_TEXTURE_SIZE:
            *params = dynamicParameters.MaxTextureSize;
            break;"""
    new = """        case GL_MAX_TEXTURE_SIZE: {
            // Amethyst: Minecraft sizes its texture atlas straight from this number, so a
            // backend that answers nothing or a negative value (a Vulkan "unlimited" limit
            // narrowed to a signed int) kills the game before the first frame with
            // StitcherException "Unable to fit". Answer a workable size instead and say so.
            const Int backendMaxTextureSize = dynamicParameters.MaxTextureSize;
            if (backendMaxTextureSize <= 0) {
                MGLOG_W("[Amethyst] glGetIntegerv(GL_MAX_TEXTURE_SIZE): backend reported %d, answering %d",
                        backendMaxTextureSize, 16384);
                *params = 16384;
            } else {
                MGLOG_I("[Amethyst] glGetIntegerv(GL_MAX_TEXTURE_SIZE): backend reported %d",
                        backendMaxTextureSize);
                *params = backendMaxTextureSize;
            }
            break;
        }"""
    target = root / "MobileGL/MG_Impl/GLImpl/Getter/GL_Getter.cpp"
    return replace_once(target, old, new, "backendMaxTextureSize", "max_texture_size")


def getter_invalid_enum_log(root):
    old = """            MGLOG_D("glGetIntegerv: Invalid enum %s (0x%X)", MG_Util::ConvertGLEnumToString(pname).c_str(), pname);"""
    new = """            // Amethyst: at debug this was invisible, and an unhandled pname is exactly what a
            // game sees as a query that quietly answers nothing.
            MGLOG_I("glGetIntegerv: Invalid enum %s (0x%X)", MG_Util::ConvertGLEnumToString(pname).c_str(), pname);"""
    target = root / "MobileGL/MG_Impl/GLImpl/Getter/GL_Getter.cpp"
    return replace_once(target, old, new, "is exactly what a", "getter_invalid_enum_log", required=False)


def glslang(root):
    target = root / "3rdparty/glslang/SPIRV/GlslangToSpv.cpp"
    old = """// Convert a glslang AST swizzle node to a swizzle vector for building SPIR-V.
void TGlslangToSpvTraverser::convertSwizzle(const glslang::TIntermAggregate& node, std::vector<unsigned>& swizzle)
{
    const glslang::TIntermSequence& swizzleSequence = node.getSequence();
    for (int i = 0; i < (int)swizzleSequence.size(); ++i)
        swizzle.push_back(swizzleSequence[i]->getAsConstantUnion()->getConstArray()[0].getIConst());
}"""
    new = """// Convert a glslang AST swizzle node to a swizzle vector for building SPIR-V.
void TGlslangToSpvTraverser::convertSwizzle(const glslang::TIntermAggregate& node, std::vector<unsigned>& swizzle)
{
    const glslang::TIntermSequence& swizzleSequence = node.getSequence();
    for (int i = 0; i < (int)swizzleSequence.size(); ++i) {
        // non-constant index node used to null deref and kill the whole jvm, fall back to .x instead
        const glslang::TIntermConstantUnion* constUnion = swizzleSequence[i]->getAsConstantUnion();
        if (constUnion == nullptr) {
            fprintf(stderr, "[glslang] convertSwizzle: non-constant swizzle index element %d, using component 0\\n", i);
            swizzle.push_back(0);
            continue;
        }
        swizzle.push_back(constUnion->getConstArray()[0].getIConst());
    }
}"""
    return replace_once(target, old, new, "using component 0", "glslang", required=False)


def log_to_stderr(root):
    old = """            WriteToFile(out.c_str());

            va_end(args);"""
    new = """#if defined(MOBILEGL_IOS)
            // warnings and up also go to stderr so they land in latestlog.txt, MOBILEGL_LOG_CONSOLE=1 sends everything
            static const bool mirrorAll = std::getenv("MOBILEGL_LOG_CONSOLE") != nullptr;
            static int mirrored = 0;
            if (mirrorAll || (mirrored < 2000 && (levelTag[0] == 'W' || levelTag[0] == 'E' || levelTag[0] == 'F'))) {
                mirrored++;
                std::fputs(out.c_str(), stderr);
            }
#endif
            WriteToFile(out.c_str());

            va_end(args);"""
    target = root / "MobileGL/MG_Util/Debug/Log.cpp"
    return replace_once(target, old, new, "MOBILEGL_LOG_CONSOLE", "log_to_stderr", required=False)


STEPS = [
    ("ios_visibility", ios_visibility, True),
    ("ios_resolution", ios_resolution, True),
    ("hash_shim", hash_shim, True),
    ("enable_availability", enable_availability, True),
    ("build_marker", build_marker, True),
    ("max_texture_size_entry", max_texture_size_entry, True),
    ("max_texture_size_caps", max_texture_size_caps, True),
    ("max_texture_size", max_texture_size, True),
    ("getter_invalid_enum_log", getter_invalid_enum_log, False),
    ("glslang", glslang, False),
    ("log_to_stderr", log_to_stderr, False),
]


def main():
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <path-to-mobilegl-checkout>", file=sys.stderr)
        return 1

    root = Path(sys.argv[1]).resolve()
    if not (root / "CMakeLists.txt").is_file():
        print(f"{root} doesn't look like a MobileGL checkout", file=sys.stderr)
        return 1

    failed = []
    for name, step, required in STEPS:
        try:
            result = step(root)
        except Exception as e:
            print(f"[{name}] crashed: {e}", file=sys.stderr)
            result = FAILED if required else WARNED
        if result == FAILED:
            failed.append(name)

    if failed:
        print("patch_mobilegl: failed steps: " + ", ".join(failed), file=sys.stderr)
        return 1
    print("patch_mobilegl: done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
