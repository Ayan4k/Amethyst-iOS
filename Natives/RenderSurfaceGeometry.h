#pragma once

#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    double logicalWidth, logicalHeight;
    double screenScale, screenNativeScale, resolutionScale, layerScale;
    uint32_t pixelWidth, pixelHeight;
    uint64_t surfaceGeneration;
} RenderSurfaceGeometry;

static inline uint32_t AMDrawableDimension(double value) {
    if (!isfinite(value) || value <= 0 || value >= INT_MAX) return 0;
    // MoltenVK converts the natural size with ties to even.
    double integral = floor(value);
    double fraction = value - integral;
    if (fraction > 0.5 || (fraction == 0.5 && fmod(integral, 2.0) != 0)) ++integral;
    return (uint32_t)fmax(1, integral);
}

static inline bool AMCalculateRenderGeometry(double width, double height, double scale,
                                             double nativeScale, double resolution, bool highDensity,
                                             uint64_t generation, RenderSurfaceGeometry *result) {
    if (!isfinite(width) || !isfinite(height) || width < 1 || height < 1 ||
        !isfinite(scale) || scale <= 0 || !isfinite(nativeScale) || nativeScale <= 0 ||
        !isfinite(resolution) || resolution <= 0) return false;
    double layerScale = (highDensity ? nativeScale : 1.0) * resolution;
    uint32_t w = AMDrawableDimension(width * layerScale);
    uint32_t h = AMDrawableDimension(height * layerScale);
    if (!w || !h) return false;
    *result = (RenderSurfaceGeometry){width, height, scale, nativeScale, resolution,
                                      layerScale, w, h, generation};
    return true;
}
