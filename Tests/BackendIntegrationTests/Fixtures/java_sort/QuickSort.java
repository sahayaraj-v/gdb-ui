public class QuickSort {

    static class BaseStats {
        int baseTag;

        BaseStats(int tag) {
            this.baseTag = tag;
        }
    }

    static class SortStats extends BaseStats {
        int swaps;
        String label;

        SortStats(String label) {
            super(42);
            this.swaps = 0;
            this.label = label;
        }
    }

    static void swap(int[] arr, int i, int j, SortStats stats) {
        int tmp = arr[i]; // BP_SWAP_ENTRY
        arr[i] = arr[j];
        arr[j] = tmp;
        stats.swaps += 1; // BP_SWAP_DONE
    }

    static int partition(int[] arr, int low, int high, SortStats stats) {
        int pivot = arr[high]; // BP_PARTITION
        int i = low - 1;
        for (int j = low; j < high; j++) {
            boolean shouldSwap = arr[j] <= pivot; // BP_LOOP
            if (shouldSwap) {
                i++;
                swap(arr, i, j, stats);
            }
        }
        swap(arr, i + 1, high, stats);
        return i + 1;
    }

    static void quicksort(int[] arr, int low, int high, SortStats stats) {
        if (low < high) {
            int p = partition(arr, low, high, stats); // BP_QUICKSORT_CALL
            quicksort(arr, low, p - 1, stats);
            quicksort(arr, p + 1, high, stats);
        }
    }

    public static void main(String[] args) {
        int[] data = new int[] { 7, 2, 9, 1, 5, 3 };
        SortStats stats = new SortStats("qsort-run"); // BP_MAIN_INIT
        System.out.println("Sorting " + data.length + " elements"); // BP_BEFORE_PRINT
        quicksort(data, 0, data.length - 1, stats); // BP_CALL_QUICKSORT
        System.out.println("Done swaps=" + stats.swaps); // BP_AFTER_SORT
    }
}
