// Objective-C, macOS's own language. See profiling.h.

#import <Metal/Metal.h>
#include <mach/mach.h>
#include <sys/resource.h>
#include "profiling.h"

// SDL's Metal fence, as SDL lays it out (src/gpu/metal/SDL_gpu_metal.m, `MetalFence`):
// its first field is the frame's Metal command buffer, which knows when the GPU started
// and finished it. SDL doesn't offer that, so we look inside. Check this if SDL changes.
typedef struct {
    __unsafe_unretained id<MTLCommandBuffer> command_buffer;
} SdlMetalFence;

int64_t core_gpu_fence_nanoseconds(SDL_GPUFence *fence) {
    id<MTLCommandBuffer> command_buffer = ((SdlMetalFence *)fence)->command_buffer;
    MTLCommandBufferStatus status = command_buffer.status;
    if (status != MTLCommandBufferStatusCompleted && status != MTLCommandBufferStatusError) return -1;
    double seconds = command_buffer.GPUEndTime - command_buffer.GPUStartTime;
    return seconds > 0 ? (int64_t)(seconds * 1e9) : 0;
}

bool core_process_usage(uint64_t *cpu_nanoseconds, uint64_t *footprint_bytes) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0) return false;
    *cpu_nanoseconds = ((uint64_t)usage.ru_utime.tv_sec + (uint64_t)usage.ru_stime.tv_sec) * 1000000000ull +
                       ((uint64_t)usage.ru_utime.tv_usec + (uint64_t)usage.ru_stime.tv_usec) * 1000ull;
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return false;
    *footprint_bytes = info.phys_footprint;
    return true;
}
