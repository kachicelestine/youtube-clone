# syntax=docker/dockerfile:1.7
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  new-tube — production Dockerfile                                           ║
# ║                                                                              ║
# ║  Stage layout:                                                               ║
# ║    deps    → install all dependencies with bun (leverages bun.lockb)        ║
# ║    builder → compile Next.js with standalone output                         ║
# ║    runner  → minimal node:alpine image — zero build tooling at runtime      ║
# ╚══════════════════════════════════════════════════════════════════════════════╝

ARG BUN_VERSION=1
ARG NODE_VERSION=22

# ──────────────────────────────────────────────────────────────────────────────
# Stage 1 – deps
# Install ALL dependencies (dev + prod) so the builder stage has everything
# it needs.  The runner stage inherits nothing from here; only the compiled
# .next/standalone output lands in production.
# ──────────────────────────────────────────────────────────────────────────────
FROM oven/bun:${BUN_VERSION}-alpine AS deps

WORKDIR /app

# Copy manifests first — Docker caches this layer until they change.
COPY package.json bun.lockb ./

# --frozen-lockfile: fail loudly if bun.lockb is out of sync with package.json.
RUN bun install --frozen-lockfile

# ──────────────────────────────────────────────────────────────────────────────
# Stage 2 – builder
# ──────────────────────────────────────────────────────────────────────────────
FROM oven/bun:${BUN_VERSION}-alpine AS builder

WORKDIR /app

# Carry over installed modules from deps stage.
COPY --from=deps /app/node_modules ./node_modules

# Copy the full source tree (respects .dockerignore).
COPY . .

# NEXT_PUBLIC_* variables are inlined at build time — pass them as build args.
# Only APP_URL and Clerk's publishable key are public-facing; everything else
# (secrets, API keys) stays runtime-only and must NOT be baked into the image.
ARG NEXT_PUBLIC_APP_URL=http://localhost:3000
ARG NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY

ENV NEXT_PUBLIC_APP_URL=${NEXT_PUBLIC_APP_URL}
ENV NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY=${NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY}

# Disable the anonymous telemetry event sent on every build.
ENV NEXT_TELEMETRY_DISABLED=1

RUN bun run build

# ──────────────────────────────────────────────────────────────────────────────
# Stage 3 – runner
# Uses plain node:alpine — no bun, no build tools, nothing extra.
# The .next/standalone tree is a self-contained Node.js server; it ships its
# own node_modules subset and does NOT need the project's node_modules.
# ──────────────────────────────────────────────────────────────────────────────
FROM node:${NODE_VERSION}-alpine AS runner

WORKDIR /app

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1

# Principle of least privilege: run as a non-root system user.
RUN addgroup --system --gid 1001 nodejs \
 && adduser  --system --uid 1001 nextjs

# Static assets served directly by Next.js.
COPY --from=builder /app/public ./public

# The standalone server and its bundled node_modules.
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./

# Pre-compiled client chunks (JS / CSS).  Must sit at .next/static inside
# the standalone tree so the server can resolve them.
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static

USER nextjs

EXPOSE 3000

ENV PORT=3000
ENV HOSTNAME=0.0.0.0

# busybox wget is available on alpine — used by the HEALTHCHECK.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD wget -qO- http://localhost:3000/api/health || exit 1

# next/standalone emits server.js at the root of the standalone directory.
CMD ["node", "server.js"]
