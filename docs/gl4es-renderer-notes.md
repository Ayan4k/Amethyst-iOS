# gl4es renderer notes

The renderer used for the Java edition is a patched build of
[gl4es-114-extra](https://github.com/PojavLauncherTeam/gl4es-114-extra) at `144d0dc`.
The patch lives in `scripts/gl4es-patches/active.patch` and is applied by the
arm64 workflow before `libgl4es_114.dylib` is built. `variant.txt` carries the
letter that shows up in the app version (`1.2.0-M`).

## Shader link failures (fixed in M, commit b478891)

Two separate defects made a shader problem turn into a wrong picture instead of
a missing one.

### 1. Per-stage promotion with no paired retry

`ConvertShaderConditionally` converts each attached stage on its own: it keeps
the first conversion that compiles, and only forward-ports a stage that fails.
A fragment stage that needs GLSL ES 3.00 (for example anything that writes
`gl_FragDepth` on a driver without `GL_EXT_frag_depth`) is therefore emitted as
ES 3.00 while a vertex stage that compiled unchanged stays at ES 1.00. The
driver cannot link that pair, and the failure has nothing to do with the
original GLSL 120 sources.

M detects the case in `gl4es_glLinkProgram`: when the link fails and the two
attached stages report different `#version` values, it re-emits both stages
forward-ported with the program's accumulated varying needs, re-uploads and
recompiles them, and links once more. It logs:

```
Amethyst link: program N has mismatched stages (A vs B), retrying with both forward-ported
```

### 2. Drawing after a refused bind

`gl4es_glUseProgram` refuses an unlinked program with `GL_INVALID_OPERATION`,
but it left the previous program bound. Every draw submitted afterwards was
painted with whatever program happened to be current, which is how a failed
cape pipeline produced a pastel rectangle instead of nothing.

M records the refusal (`program_rejected`) and skips the draw in both the
immediate path (`draw_inputs_ready`) and the recorded path (`draw_renderlist`)
until a linked program or program 0 is bound. It logs once:

```
Amethyst program: refused bind of unlinked program N
Amethyst: skipped draw while no usable program is bound
```

Do not remove the skip on the grounds that "the bind already failed". Skipping
the bind without skipping the draw is the bug.

## How this was verified

On a Linux host, building the whole library against Mesa and running it through
a real EGL/ES context:

- A forced ES 1.00 vertex plus ES 3.20 fragment pair is refused by the driver,
  M takes the retry path, and the second link returns `GL_LINK_STATUS = true`.
- A program that cannot link at all stays unlinked, the bind is refused with
  `0x502`, the draw is skipped (the framebuffer pixel keeps the cleared colour),
  and binding program 0 restores normal drawing.

On device (macOS 27, arm64), #53 rendered the landscape Wardrobe cape correctly.

## Known trap

`ConvertShaderVgpu` is declared in `src/gl/vgpu/shaderconv.h`, not
`src/gl/shaderconv.h`. Including only the latter makes the call implicitly
`int`, which truncates the returned pointer on 64-bit. The iOS build passes
`-Wno-error=implicit-function-declaration`, so this compiles and then crashes at
runtime. The paired retry shipped in M hit exactly this during host testing.
