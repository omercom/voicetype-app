#ifndef TINYASR_GCD_H
#define TINYASR_GCD_H

#include <stdint.h>
#include "tinyasr.h"
#include "tinylid.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Returns Apple Silicon performance core count (hw.perflevel0.physicalcpu),
/// falling back to active CPU count (clamped to 1...8).
uint32_t tinyasr_apple_perf_core_count(void);

/// Configures tinyasr_models to run parallel matrix/attention steps on Apple GCD
/// (dispatch_apply_f) without spawning extra Rust worker threads.
void tinyasr_enable_gcd_parallel(tinyasr_models *m, uint32_t threads);

/// Configures TinylidModel to run parallel steps on Apple GCD.
void tinylid_enable_gcd_parallel(TinylidModel *m, uint32_t threads);

#ifdef __cplusplus
}
#endif

#endif
