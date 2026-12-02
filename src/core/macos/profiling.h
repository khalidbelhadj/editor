// macOS-only: numbers for the profiler (src/core/profiler.zig). Implemented in profiling.m.
#pragma once

#include <stdbool.h>
#include <stdint.h>

typedef struct SDL_GPUFence SDL_GPUFence;

/// How long the GPU spent on the frame `fence` was handed out for, in nanoseconds, from
/// Metal's own timestamps. -1 while the GPU hasn't finished it yet.
int64_t core_gpu_fence_nanoseconds(SDL_GPUFence *fence);

/// The whole process's CPU time so far (every thread, user and system), and its memory
/// footprint (the number Activity Monitor shows). False if macOS wouldn't say.
bool core_process_usage(uint64_t *cpu_nanoseconds, uint64_t *footprint_bytes);
