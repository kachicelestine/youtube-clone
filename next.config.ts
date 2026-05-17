import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // Produces .next/standalone — the self-contained node server used by Docker.
  // Vercel ignores this; it's safe to leave on permanently.
  output: "standalone",
  images: {
    remotePatterns: [
      {
        protocol: "https",
        hostname: "utfs.io",
      },
    ],
  },
};

export default nextConfig;
