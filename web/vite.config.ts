import path from "node:path";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

export default defineConfig({
  plugins: [react(), tailwindcss()],
  resolve: {
    alias: {
      "@": path.resolve(import.meta.dirname, "src"),
    },
  },
  build: {
    // Keep binary assets (especially LFS-tracked .webp skies) as separate immutable files.
    assetsInlineLimit: 0,
    sourcemap: false,
  },
});
