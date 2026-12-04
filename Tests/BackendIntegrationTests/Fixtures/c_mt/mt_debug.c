#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

volatile int32_t g_watched_counter = 10;
volatile int32_t g_memory_target = 0x11223344;
volatile int32_t g_keep_spinning = 1;

typedef struct {
    int worker_id;
    int total;
} WorkerContext;

static int inner_calc(int v) {
    int doubled = v * 2; // BP_INNER_CALC
    return doubled + 7;
}

static int outer_calc(int seed) {
    int part = inner_calc(seed); // BP_OUTER_CALL
    int combined = part + 10; // BP_OUTER_AFTER_CALL
    g_watched_counter = combined; // BP_MUTATE_WATCHED
    return combined;
}

static void worker_step(int iter, WorkerContext *ctx) {
    int sq = iter * iter; // BP_COND_LOOP
    ctx->total += sq;
}

static void *worker_entry(void *arg) {
    WorkerContext *ctx = (WorkerContext *)arg;
    for (int iter = 0; iter < 6; iter++) {
        worker_step(iter, ctx);
    }
    // Bounded wait so interrupt() tests can pause while running without risk of hanging
    for (int tick = 0; tick < 60 && g_keep_spinning; tick++) {
        usleep(25000); // BP_WORKER_SPIN
    }
    return NULL;
}

int main(void) {
    int first = outer_calc(5); // BP_MAIN_START
    int32_t mem_check = g_memory_target; // BP_AFTER_WATCH

    WorkerContext ctx = { 1, first };
    pthread_t tid;
    if (pthread_create(&tid, NULL, worker_entry, &ctx) == 0) {
        pthread_join(tid, NULL);
    }

    printf("Done first=%d mem=0x%x total=%d\n", first, (unsigned)mem_check, ctx.total); // BP_DONE
    return 0;
}
