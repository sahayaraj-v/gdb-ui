public class MultiThreadApp {

    static volatile boolean spinActive = true;
    static volatile int sharedAccumulator = 0;

    static int innerCalc(int x) {
        int doubled = x * 2; // BP_INNER_CALC
        return doubled + 7;
    }

    static int outerCalc(int seed) {
        int part = innerCalc(seed); // BP_OUTER_CALL
        int combined = part + 10; // BP_OUTER_AFTER_CALL
        sharedAccumulator += combined; // BP_OUTER_STORE
        return combined;
    }

    static void workerStep(int iter) {
        int square = iter * iter; // BP_COND_LOOP
        sharedAccumulator += square;
    }

    public static void main(String[] args) throws Exception {
        // 1. Nested call for stepOut & runToAddress tests
        int firstResult = outerCalc(5); // BP_MAIN_START

        // 2. Worker thread for multi-thread enumeration, selection & conditional breakpoints
        Thread worker = new Thread(() -> {
            for (int iter = 0; iter < 6; iter++) {
                workerStep(iter);
            }
            // Brief controlled spin window so interrupt() tests can pause an active thread
            long deadlineNs = System.nanoTime() + 1_500_000_000L;
            while (spinActive && System.nanoTime() < deadlineNs) {
                try {
                    Thread.sleep(25); // BP_SPIN_WAIT
                } catch (InterruptedException ignored) {
                    break;
                }
            }
        }, "worker-alpha");

        worker.start();
        worker.join();
        System.out.println("Finished first=" + firstResult + " acc=" + sharedAccumulator); // BP_DONE
    }
}
