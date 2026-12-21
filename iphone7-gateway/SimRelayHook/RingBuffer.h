// Lock-free single-producer / single-consumer ring buffer of signed
// 16-bit PCM samples (16 kHz mono). No locks and no allocations in the
// audio callback path.
#ifndef SIMRELAY_RINGBUFFER_H
#define SIMRELAY_RINGBUFFER_H

#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int16_t *data;
    uint32_t capacity;   // power of two, in samples
    _Atomic uint32_t head; // write index (producer)
    _Atomic uint32_t tail; // read index (consumer)
} SRLockFreeRing;

static inline int sr_ring_init(SRLockFreeRing *r, uint32_t capacity) {
    // Round up to a power of two.
    uint32_t c = 1;
    while (c < capacity) c <<= 1;
    r->data = (int16_t *)calloc(c, sizeof(int16_t));
    if (!r->data) return 0;
    r->capacity = c;
    atomic_store(&r->head, 0);
    atomic_store(&r->tail, 0);
    return 1;
}

static inline void sr_ring_free(SRLockFreeRing *r) {
    free(r->data);
    r->data = NULL;
    r->capacity = 0;
}

static inline uint32_t sr_ring_avail(const SRLockFreeRing *r) {
    uint32_t h = atomic_load_explicit((_Atomic uint32_t *)&r->head, memory_order_acquire);
    uint32_t t = atomic_load_explicit((_Atomic uint32_t *)&r->tail, memory_order_acquire);
    return h - t;
}

static inline uint32_t sr_ring_space(const SRLockFreeRing *r) {
    return r->capacity - sr_ring_avail(r);
}

// Producer only. Returns the number of samples written.
static inline uint32_t sr_ring_write(SRLockFreeRing *r, const int16_t *src, uint32_t n) {
    uint32_t h = atomic_load_explicit(&r->head, memory_order_relaxed);
    uint32_t t = atomic_load_explicit(&r->tail, memory_order_acquire);
    uint32_t space = r->capacity - (h - t);
    if (n > space) n = space;
    uint32_t mask = r->capacity - 1;
    for (uint32_t i = 0; i < n; i++) r->data[(h + i) & mask] = src[i];
    atomic_store_explicit(&r->head, h + n, memory_order_release);
    return n;
}

// Consumer only. Returns the number of samples read.
static inline uint32_t sr_ring_read(SRLockFreeRing *r, int16_t *dst, uint32_t n) {
    uint32_t t = atomic_load_explicit(&r->tail, memory_order_relaxed);
    uint32_t h = atomic_load_explicit(&r->head, memory_order_acquire);
    uint32_t avail = h - t;
    if (n > avail) n = avail;
    uint32_t mask = r->capacity - 1;
    for (uint32_t i = 0; i < n; i++) dst[i] = r->data[(t + i) & mask];
    atomic_store_explicit(&r->tail, t + n, memory_order_release);
    return n;
}

#endif
