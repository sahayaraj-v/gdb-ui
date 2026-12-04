#include <stdio.h>

typedef struct {
    int swaps;
    int partitions;
    const char *label;
} SortStats;

static void swap_ints(int *arr, int i, int j, SortStats *stats) {
    int tmp = arr[i]; // BP_SWAP_ENTRY
    arr[i] = arr[j];
    arr[j] = tmp;
    stats->swaps += 1; // BP_SWAP_DONE
}

static int partition(int *arr, int low, int high, SortStats *stats) {
    int pivot = arr[high]; // BP_PARTITION
    int i = low - 1;
    stats->partitions += 1;
    for (int j = low; j < high; j++) {
        int should_swap = (arr[j] <= pivot); // BP_LOOP
        if (should_swap) {
            i++;
            swap_ints(arr, i, j, stats);
        }
    }
    swap_ints(arr, i + 1, high, stats);
    return i + 1;
}

static void quicksort(int *arr, int low, int high, SortStats *stats) {
    if (low < high) {
        int p = partition(arr, low, high, stats); // BP_QUICKSORT_CALL
        quicksort(arr, low, p - 1, stats);
        quicksort(arr, p + 1, high, stats);
    }
}

int main(void) {
    int data[6] = { 7, 2, 9, 1, 5, 3 };
    SortStats stats = { 0, 0, "c-qsort-run" }; // BP_MAIN_INIT
    printf("Sorting %d elements\n", 6); // BP_BEFORE_PRINT
    quicksort(data, 0, 5, &stats); // BP_CALL_QUICKSORT
    printf("Done swaps=%d partitions=%d\n", stats.swaps, stats.partitions); // BP_AFTER_SORT
    return 0;
}
