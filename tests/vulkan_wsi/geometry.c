#include "../../Natives/RenderSurfaceGeometry.h"
#include <assert.h>
#include <stdio.h>

static RenderSurfaceGeometry geometry(double w, double h, double scale, double nativeScale, double resolution) {
    RenderSurfaceGeometry state;
    assert(AMCalculateRenderGeometry(w, h, scale, nativeScale, resolution, true, 5, &state));
    assert(state.surfaceGeneration == 5);
    return state;
}

int main(void) {
    const double resolutions[] = {0.25, 0.50, 0.75, 1.0, 0.648, 1.5};
    const double scales[][2] = {{3, 2.807}, {3, 3}, {2, 2}};
    for (unsigned s = 0; s < 3; ++s) {
        for (unsigned r = 0; r < sizeof(resolutions) / sizeof(resolutions[0]); ++r) {
            double factor = scales[s][1] * resolutions[r];
            RenderSurfaceGeometry landscape = geometry(951, 669, scales[s][0], scales[s][1], resolutions[r]);
            RenderSurfaceGeometry portrait = geometry(669, 951, scales[s][0], scales[s][1], resolutions[r]);
            assert(landscape.layerScale == factor);
            assert(landscape.pixelWidth == lrint(951 * factor));
            assert(landscape.pixelHeight == lrint(669 * factor));
            assert(landscape.pixelWidth == portrait.pixelHeight);
            assert(landscape.pixelHeight == portrait.pixelWidth);
            for (unsigned i = 0; i < 1000; ++i) {
                RenderSurfaceGeometry rotating = geometry(i % 2 ? 951 : 669, i % 2 ? 669 : 951,
                                                          scales[s][0], scales[s][1], resolutions[r]);
                assert(rotating.pixelWidth == (i % 2 ? landscape.pixelWidth : portrait.pixelWidth));
                assert(rotating.pixelHeight == (i % 2 ? landscape.pixelHeight : portrait.pixelHeight));
            }
        }
    }
    RenderSurfaceGeometry state = geometry(951, 669, 3, 2.807, 0.5);
    assert(state.pixelWidth == 1335 && state.pixelHeight == 939);
    assert(!AMCalculateRenderGeometry(0, 669, 3, 2.807, 0.5, true, 6, &state));
    assert(!AMCalculateRenderGeometry(0.2, 669, 3, 2.807, 0.5, true, 6, &state));
    assert(!AMCalculateRenderGeometry(951, NAN, 3, 2.807, 0.5, true, 6, &state));
    assert(!AMCalculateRenderGeometry(951, 669, 3, 2.807, -1, true, 6, &state));
    assert(state.pixelWidth == 1335 && state.surfaceGeneration == 5);
    assert(AMDrawableDimension(100.5) == 100 && AMDrawableDimension(101.5) == 102);
    assert(geometry(401, 201, 2, 2, 0.25).pixelWidth == geometry(400.99, 201, 2, 2, 0.25).pixelWidth);
    assert(geometry(401.01, 201, 2, 2, 0.25).pixelWidth == geometry(401, 201, 2, 2, 0.25).pixelWidth + 1);
    assert(geometry(915, 640, 3, 2.807, 0.5).pixelHeight != state.pixelHeight);
    assert(AMCalculateRenderGeometry(951, 669, 3, 2.807, 0.5, false, 7, &state));
    assert(state.pixelWidth == 476 && state.pixelHeight == 334);
    puts("geometry: scale, rounding, layout, rotation, safe area and transient states passed");
}
