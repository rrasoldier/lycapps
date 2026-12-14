import type { CapacitorConfig } from "@capacitor/cli";

const config: CapacitorConfig = {
  appId: "com.lycapps.santapool",
  appName: "SantaPool",
  webDir: "dist",
  backgroundColor: "#09090b",
  ios: {
    // The web layer handles safe areas itself with env(safe-area-inset-*).
    contentInset: "never",
  },
};

export default config;
