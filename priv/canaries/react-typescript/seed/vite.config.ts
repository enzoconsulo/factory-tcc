import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// The dev server forwards /api to the activity service.
export default defineConfig({
  plugins: [react()],
  server: { proxy: { "/api": "http://localhost:8080" } },
});
