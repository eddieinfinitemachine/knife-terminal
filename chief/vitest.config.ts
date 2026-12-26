import { defineConfig } from "vitest/config";

// The end-to-end tests run real git and real processes: 5 s is too short on a busy Mac.
export default defineConfig({ test: { testTimeout: 60_000, hookTimeout: 60_000 } });
