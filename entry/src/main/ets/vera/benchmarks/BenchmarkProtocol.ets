/** Current benchmark artifact contracts, shared by capture and host/device execution.
 * Only the current shape is supported; source locks identify the exact implementation.
 */
export const BENCHMARK_SUITE_SCHEMA: string = 'codewriter-benchmarks-suite'
export const BENCHMARK_CHECKPOINT_SCHEMA: string = 'codewriter-benchmarks-planning-checkpoint'
export const BENCHMARK_LOCK_SCHEMA: string = 'codewriter-benchmarks-lock'
export const BENCHMARK_RUN_SCHEMA: string = 'codewriter-benchmarks-run'
