#ifndef TG_ATOMICS_H
#define TG_ATOMICS_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    _Atomic uint64_t value;
} TGAtomicUInt64;

static inline void tg_atomic_u64_init(TGAtomicUInt64 *a, uint64_t v) {
    atomic_init(&a->value, v);
}

static inline uint64_t tg_atomic_u64_load(TGAtomicUInt64 *a) {
    return atomic_load_explicit(&a->value, memory_order_acquire);
}

static inline void tg_atomic_u64_store(TGAtomicUInt64 *a, uint64_t v) {
    atomic_store_explicit(&a->value, v, memory_order_release);
}

static inline bool tg_atomic_u64_cas(TGAtomicUInt64 *a, uint64_t *expected, uint64_t desired) {
    return atomic_compare_exchange_weak_explicit(
        &a->value,
        expected,
        desired,
        memory_order_acq_rel,
        memory_order_acquire
    );
}

#endif
