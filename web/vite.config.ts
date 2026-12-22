import path from "node:path";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

const backendTarget =
  process.env.IRIDOPORTH_DEV_BACKEND_URL ?? "http://127.0.0.1:8080";

export default defineConfig({
  plugins: [react(), tailwindcss()],
  resolve: {
    alias: {
      "@": path.resolve(import.meta.dirname, "src"),
    },
  },
  server: {
    proxy: {
      "/healthz": backendTarget,
      "/api": backendTarget,
    },
  },
  build: {
    // Keep binary assets (especially LFS-tracked .webp skies) as separate immutable files.
    assetsInlineLimit: 0,
    sourcemap: false,
  },
});
