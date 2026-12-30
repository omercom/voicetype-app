#include "tinyasr_gcd.h"
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>
#include <unistd.h>

static void tinyasr_gcd_parallel_for(void *user, size_t n, tinyasr_task task, void *ctx) {
    (void)user;
    if (n == 0 || task == NULL) {
        return;
    }
    if (n == 1) {
        task(ctx, 0);
        return;
    }
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

static void tinylid_gcd_parallel_for(void *user, size_t n, tinylid_task task, void *ctx) {
    (void)user;
    if (n == 0 || task == NULL) {
        return;
    }
    if (n == 1) {
        task(ctx, 0);
        return;
    }
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

uint32_t tinyasr_apple_perf_core_count(void) {
    int32_t perfCores = 0;
    size_t len = sizeof(perfCores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &perfCores, &len, NULL, 0) == 0 && perfCores > 0) {
        return (uint32_t)(perfCores > 8 ? 8 : perfCores);
    }
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) {
        return 1;
    }
    if (ncpu > 4) {
        return 4;
    }
    return (uint32_t)ncpu;
}

void tinyasr_enable_gcd_parallel(tinyasr_models *m, uint32_t threads) {
    if (m == NULL) {
        return;
    }
    uint32_t count = threads > 0 ? threads : tinyasr_apple_perf_core_count();
    if (count <= 1) {
        tinyasr_set_parallel_for(m, NULL, NULL, 1);
    } else {
        tinyasr_set_parallel_for(m, tinyasr_gcd_parallel_for, NULL, count);
    }
}

void tinylid_enable_gcd_parallel(TinylidModel *m, uint32_t threads) {
    if (m == NULL) {
        return;
    }
    uint32_t count = threads > 0 ? threads : tinyasr_apple_perf_core_count();
    if (count <= 1) {
        tinylid_set_parallel_for(m, NULL, NULL, 1);
    } else {
        tinylid_set_parallel_for(m, tinylid_gcd_parallel_for, NULL, count);
    }
}
