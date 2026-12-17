import { defineConfig } from "vite";
import { fileURLToPath } from "node:url";

export default defineConfig({
  build: {
    rollupOptions: {
      input: {
        main: fileURLToPath(new URL("./index.html", import.meta.url)),
        admin: fileURLToPath(new URL("./admin.html", import.meta.url)),
        public: fileURLToPath(new URL("./public.html", import.meta.url)),
        secretSanta: fileURLToPath(new URL("./secret-santa.html", import.meta.url)),
        secretSantaData: fileURLToPath(new URL("./secretedatasanta.html", import.meta.url))
      }
    }
  }
});
