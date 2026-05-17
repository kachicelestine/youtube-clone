# NewTube

A full-stack video platform built on Next.js 15 App Router. Covers the complete
creator-to-viewer loop: upload, async video processing, AI-assisted metadata
generation, discovery feeds, search, comments, reactions, subscriptions, and
playlist management.

---

## Table of Contents

1. [System Overview](#system-overview)
2. [Architecture](#architecture)
3. [Data Model](#data-model)
4. [Key Subsystems](#key-subsystems)
   - [Video Ingestion Pipeline](#video-ingestion-pipeline)
   - [AI Metadata Workflows](#ai-metadata-workflows)
   - [API Layer (tRPC)](#api-layer-trpc)
   - [Authentication & Authorization](#authentication--authorization)
   - [Rate Limiting](#rate-limiting)
   - [Pagination Strategy](#pagination-strategy)
   - [Feed Ranking](#feed-ranking)
   - [Search](#search)
5. [Tech Stack](#tech-stack)
6. [Project Structure](#project-structure)
7. [Running Locally](#running-locally)
8. [Running with Docker](#running-with-docker)
9. [Environment Variables](#environment-variables)
10. [Design Trade-offs](#design-trade-offs)
11. [Known Limitations & Scale Path](#known-limitations--scale-path)

---

## System Overview

```
                              ┌─────────────────────────────┐
                              │         Browser              │
                              │   React 19 + TanStack Query  │
                              └────────────┬────────────────┘
                                           │  HTTPS
                              ┌────────────▼────────────────┐
                              │      Next.js 15 (App Router) │
                              │  RSC  │  tRPC  │  API Routes │
                              └───┬───┴────┬───┴──────┬──────┘
                                  │        │          │
               ┌──────────────────┘        │          └────────────────┐
               ▼                           ▼                           ▼
   ┌───────────────────┐      ┌────────────────────┐      ┌────────────────────┐
   │   Neon Postgres   │      │  Upstash Redis     │      │  External Services │
   │  (serverless HTTP)│      │  (rate limiting)   │      │  Mux  UploadThing  │
   │   Drizzle ORM     │      │                    │      │  Clerk  OpenAI     │
   └───────────────────┘      └────────────────────┘      └────────────────────┘
```

All infrastructure is managed and serverless. There are no long-lived database
connections or self-hosted queue workers. The application server is stateless and
can be deployed as a container (Docker) or on Vercel without configuration changes.

---

## Architecture

### Module layout

The codebase uses a vertical-slice / screaming-architecture pattern. Each domain
owns its server procedures, types, and UI in one directory:

```
src/
├── app/                         Next.js App Router pages and API routes
│   ├── (auth)/                  Sign-in / sign-up (Clerk hosted UI)
│   ├── (home)/                  Viewer-side routes
│   │   ├── feed/                /feed/subscribed, /feed/trending
│   │   ├── search/
│   │   ├── videos/[videoId]/
│   │   ├── users/[userId]/
│   │   ├── playlists/
│   │   └── subscriptions/
│   ├── (studio)/                Creator-side routes
│   │   └── studio/
│   └── api/
│       ├── health/              Liveness probe (used by Docker HEALTHCHECK)
│       ├── trpc/[trpc]/         tRPC HTTP adapter
│       ├── uploadthing/         UploadThing webhook + signed URL generation
│       ├── users/webhook/       Clerk user-sync webhook
│       └── videos/
│           ├── webhook/         Mux asset lifecycle webhook
│           └── workflows/       Upstash Workflow handlers (AI pipelines)
│               ├── title/
│               ├── description/
│               └── thumbnail/
│
├── modules/                     Domain logic, one folder per bounded context
│   ├── videos/
│   │   ├── server/procedures.ts  tRPC router (create, update, remove, feeds)
│   │   ├── types.ts
│   │   └── ui/                   Components, sections, views
│   ├── comments/
│   ├── comment-reactions/
│   ├── video-reactions/
│   ├── video-views/
│   ├── suggestions/
│   ├── playlists/
│   ├── subscriptions/
│   ├── search/
│   ├── studio/
│   ├── users/
│   ├── categories/
│   └── home/
│
├── db/
│   ├── schema.ts                 Drizzle schema (single source of truth)
│   └── index.ts                  Neon HTTP client
│
├── trpc/
│   ├── init.ts                   Context, baseProcedure, protectedProcedure
│   ├── routers/_app.ts           Root router
│   └── query-client.ts
│
└── lib/
    ├── mux.ts
    ├── redis.ts
    ├── ratelimit.ts
    ├── uploadthing.ts
    └── workflow.ts
```

### Request flow (tRPC procedure)

```
Browser
  └─ TanStack Query (useQuery / useMutation)
       └─ tRPC client  ──POST /api/trpc/[procedure]──►  Next.js API route
                                                              │
                                                    createTRPCContext()
                                                    Clerk auth() ─► clerkUserId
                                                              │
                                               ┌─── baseProcedure  (public)
                                               └─── protectedProcedure
                                                        │
                                                   DB lookup user by clerkId
                                                   Upstash ratelimit.limit()
                                                        │
                                                   Drizzle query ─► Neon HTTP
                                                        │
                                                   superjson response
```

### Request flow (Server Component)

```
Next.js RSC render
  └─ createCallerFactory (server-side tRPC caller — no HTTP round-trip)
       └─ Drizzle query ─► Neon HTTP ─► Postgres
            └─ Streamed to browser via React Suspense
```

Server Components call tRPC procedures directly using the caller factory, so
there is no client-server round-trip for the initial page render. TanStack Query
hydrates the cache from the RSC payload and handles subsequent mutations and
refetches on the client.

---

## Data Model

```
users
  id (uuid PK)
  clerkId (unique)       ← synced from Clerk via webhook
  name, imageUrl
  bannerUrl, bannerKey   ← UploadThing

videos
  id (uuid PK)
  userId → users
  categoryId → categories
  title, description
  visibility             ← enum: public | private
  duration               ← milliseconds
  muxUploadId            ← direct upload ID
  muxAssetId             ← set on video.asset.created webhook
  muxPlaybackId          ← set on video.asset.ready webhook
  muxTrackId             ← set on video.asset.track.ready webhook (subtitles)
  muxTrackStatus
  muxStatus
  thumbnailUrl/Key       ← UploadThing (mirrored from Mux on asset.ready)
  previewUrl/Key         ← UploadThing animated GIF preview

subscriptions            ← (viewerId, creatorId) composite PK
videoViews               ← (userId, videoId) composite PK
videoReactions           ← (userId, videoId) composite PK, type: like|dislike
comments                 ← parentId self-reference for threaded replies
commentReactions         ← (userId, commentId) composite PK
playlists
playlistVideos           ← (playlistId, videoId) composite PK
categories
```

All junction tables use composite primary keys rather than surrogate IDs.
`ON DELETE CASCADE` propagates user and video deletions to all dependent rows.
Category deletion is `SET NULL` so orphaned videos remain visible without a
category.

---

## Key Subsystems

### Video Ingestion Pipeline

```
Creator clicks "Upload"
    │
    ├─ tRPC: studio.create
    │      └─ mux.video.uploads.create() ─► Mux direct-upload URL
    │      └─ db.insert(videos, { muxUploadId, status: "waiting" })
    │
    ├─ Client uploads file directly to Mux (no server bandwidth consumed)
    │
    └─ Mux fires webhooks to /api/videos/webhook
           │
           ├─ video.asset.created   → update muxAssetId, muxStatus
           │
           ├─ video.asset.ready     → extract playbackId, duration
           │       └─ UploadThing: mirror thumbnail.jpg + animated.gif from Mux CDN
           │       └─ db.update(videos, { muxPlaybackId, thumbnailUrl, previewUrl, duration })
           │
           ├─ video.asset.track.ready → db.update(videos, { muxTrackId, muxTrackStatus })
           │                            (subtitle track, used by AI workflows)
           │
           └─ video.asset.deleted   → db.delete(videos, { muxUploadId })
```

Webhook signatures are verified with `mux.webhooks.verifySignature()` before any
DB write is performed.

Thumbnails are mirrored to UploadThing at asset-ready time rather than being
served directly from `image.mux.com`. This decouples the app from Mux's image
CDN and allows thumbnail replacement without Mux involvement.

### AI Metadata Workflows

Title, description, and AI thumbnail generation are driven by
[Upstash Workflow](https://upstash.com/docs/workflow/getstarted) — a durable,
serverless step function built on QStash.

```
Creator clicks "Generate Title"
    │
    ├─ tRPC: videos.generateTitle
    │      └─ workflow.trigger({ url: .../api/videos/workflows/title, body: { userId, videoId } })
    │             └─ returns workflowRunId immediately (fire-and-forget)
    │
    └─ Upstash executes the workflow (retries each step independently on failure):
           │
           ├─ Step: get-video        → Drizzle SELECT, validate ownership
           │
           ├─ Step: get-transcript   → fetch from Mux CDN (.txt subtitle track)
           │
           └─ Step: generate-title   → context.api.openai.call() with gpt-4o
                                        system prompt tuned for SEO-optimised titles
                    └─ Step: update-video → Drizzle UPDATE
```

Each step is individually durable. If the OpenAI call times out, QStash retries
only that step — the DB read and transcript fetch are not re-executed.

### API Layer (tRPC)

The single API router is composed from 12 domain routers:

```
appRouter
  ├── users
  ├── studio         (creator CRUD — always protected)
  ├── videos         (feeds, getOne, create, update, remove, AI triggers)
  ├── search
  ├── comments       (threaded replies)
  ├── commentReactions
  ├── videoReactions
  ├── videoViews
  ├── suggestions    (related videos)
  ├── playlists      (CRUD + video association)
  ├── subscriptions
  └── categories
```

All procedures are either `baseProcedure` (public, no auth required) or
`protectedProcedure` (requires a valid Clerk session and an existing local
user row, and passes the rate-limit check).

superjson is used as the tRPC transformer so that `Date`, `BigInt`, and
`undefined` survive the HTTP boundary without manual serialization.

### Authentication & Authorization

Clerk handles identity. The integration has two parts:

**Edge middleware** (`src/middleware.ts`) — runs on every request. Protects routes
matching `/studio(.*)`, `/subscriptions`, `/feed/subscribed`, and `/playlists(.*)`
by calling `auth.protect()`, which redirects unauthenticated users to the sign-in
page.

**User sync** — Clerk fires `user.created` and `user.updated` webhook events to
`/api/users/webhook`. The handler verifies the Svix signature, then upserts the
local `users` row. This keeps the local DB in sync with Clerk without hitting
Clerk's API on every request.

The local `users.id` (UUID) is the internal identity used throughout the schema.
`users.clerkId` is the foreign key to Clerk and is indexed separately.

### Rate Limiting

Every `protectedProcedure` passes through an Upstash sliding-window rate limiter:

```
100 requests per 10-second window, keyed on users.id
```

The limiter is evaluated synchronously inside the tRPC middleware before the
procedure body runs. Exceeding the limit returns `TRPCError { code: "TOO_MANY_REQUESTS" }`.

### Pagination Strategy

All list endpoints use **keyset (cursor) pagination** rather than LIMIT/OFFSET.

Each cursor carries the columns that define the sort order:

| Feed | Cursor |
|---|---|
| Home, Search, Suggestions | `{ id, updatedAt }` |
| Trending | `{ id, viewCount }` |

The WHERE clause expands the cursor into a compound inequality:

```sql
WHERE (updated_at < cursor.updatedAt)
   OR (updated_at = cursor.updatedAt AND id < cursor.id)
ORDER BY updated_at DESC, id DESC
LIMIT n + 1
```

Fetching `limit + 1` rows allows detecting whether a next page exists without a
`COUNT(*)` query. The last item is removed from the response and its values become
`nextCursor` for the client.

Keyset pagination is stable under concurrent inserts — rows inserted between pages
are not skipped or duplicated. OFFSET pagination would drift as new videos appear.

### Feed Ranking

| Feed | Signal |
|---|---|
| Home | `ORDER BY updated_at DESC` — recency |
| Trending | `ORDER BY view_count DESC` — all-time view count |
| Subscribed | Recency, filtered to subscribed creator IDs via CTE |
| Suggestions | Same-category recency, excluding the current video |

View counts are computed as `db.$count(videoViews, eq(videoViews.videoId, videos.id))`
— a correlated subquery issued inline with each feed query. This is a deliberate
simplicity trade-off; see [Known Limitations](#known-limitations--scale-path).

### Search

Search uses Postgres `ILIKE` pattern matching on `videos.title`:

```sql
WHERE title ILIKE '%query%'
  AND visibility = 'public'
```

Supports optional `categoryId` filter and the same keyset cursor as other feeds.

---

## Tech Stack

| Layer | Technology | Role |
|---|---|---|
| Framework | Next.js 15 (App Router) | SSR, RSC, routing, API routes |
| Language | TypeScript | End-to-end type safety |
| Runtime / PM | Bun 1 | Package manager, dev server |
| API | tRPC v11 | Type-safe RPC over HTTP |
| Data fetching | TanStack Query | Client cache, mutations, optimistic updates |
| ORM | Drizzle ORM | Type-safe SQL query builder |
| Database | Neon Postgres (serverless HTTP) | Primary data store |
| Auth | Clerk | Identity, session management, webhooks |
| Video | Mux | Upload, encoding, adaptive playback, subtitles |
| File storage | UploadThing | Thumbnails, animated previews, channel banners |
| Cache / rate-limit | Upstash Redis | Sliding-window rate limiter |
| Async workflows | Upstash Workflow + QStash | Durable AI pipelines |
| AI | OpenAI GPT-4o | Title, description, thumbnail generation |
| UI | shadcn/ui + Radix UI | Accessible component primitives |
| Styling | Tailwind CSS v3 | Utility-first styles |
| Validation | Zod + drizzle-zod | Runtime schema validation |
| Serialization | superjson | tRPC transformer (Date, undefined, etc.) |
| Containerisation | Docker + Docker Compose | Local and production container runtime |

---

## Project Structure

```
.
├── src/                  Application source (see Architecture section)
├── drizzle/              Migration files (generated by drizzle-kit)
├── public/               Static assets
├── Dockerfile            Multi-stage production image (deps → builder → runner)
├── Dockerfile.dev        Hot-reload development image
├── docker-compose.yml    Production compose
├── docker-compose.dev.yml Development compose (volume-mounted source)
├── .dockerignore
├── Makefile              Common Docker + DB commands
├── drizzle.config.ts
├── next.config.ts        output: "standalone" for Docker
├── tailwind.config.ts
└── .env.example
```

---

## Running Locally

### Prerequisites

- Bun >= 1.0
- Active accounts for: Neon, Clerk, Mux, UploadThing, Upstash, OpenAI
- ngrok (or equivalent) for receiving webhooks during local development

### Setup

```bash
# 1. Install dependencies
bun install

# 2. Copy and fill in environment variables
cp .env.example .env.local

# 3. Push the schema to your Neon database
bunx drizzle-kit push

# 4. Seed video categories
bun run src/scripts/seed-categories.ts

# 5. Start the dev server + ngrok tunnel in parallel
bun run dev:all
```

`dev:all` runs `next dev` alongside an ngrok tunnel. The tunnel URL must match
the `NEXT_PUBLIC_APP_URL` value and the webhook URLs registered in the Mux,
Clerk, and Upstash dashboards.

If you only need the Next.js server without webhooks:

```bash
bun run dev
```

---

## Running with Docker

All Docker workflows are wrapped in `make` targets. Run `make` with no arguments
to see the full list.

### Development (hot-reload)

```bash
make dev
```

Source is bind-mounted from the host. Edits are reflected immediately via Next.js
HMR. The `.next` build cache and `node_modules` are preserved in named Docker
volumes so container restarts stay fast.

### Production

```bash
# Build once
cp .env.example .env.local   # fill in every value
make build

# Run
make up
make logs
```

The production image uses Next.js standalone output. The final `node:22-alpine`
layer contains only the compiled server and its traced dependencies — no bun, no
source files, no dev tooling. Typical image size is ~200–250 MB.

### Database migrations (from inside the dev container)

```bash
make migrate           # bunx drizzle-kit migrate
make migrate-generate  # generate migration from schema changes
```

---

## Environment Variables

Copy `.env.example` to `.env.local`. All variables are required for full
functionality.

| Variable | Where to get it | Build-time? |
|---|---|---|
| `DATABASE_URL` | Neon dashboard → Connection string | No |
| `NEXT_PUBLIC_APP_URL` | Your deployment URL | Yes |
| `NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY` | Clerk dashboard → API Keys | Yes |
| `CLERK_SECRET_KEY` | Clerk dashboard → API Keys | No |
| `CLERK_SIGNING_SECRET` | Clerk dashboard → Webhooks | No |
| `MUX_TOKEN_ID` | Mux dashboard → Settings → API Access | No |
| `MUX_TOKEN_SECRET` | Mux dashboard → Settings → API Access | No |
| `MUX_WEBHOOK_SECRET` | Mux dashboard → Webhooks | No |
| `OPENAI_API_KEY` | OpenAI platform | No |
| `UPSTASH_REDIS_REST_URL` | Upstash console → Redis | No |
| `UPSTASH_REDIS_REST_TOKEN` | Upstash console → Redis | No |
| `UPSTASH_WORKFLOW_URL` | Your deployment URL (same as APP_URL) | No |
| `QSTASH_TOKEN` | Upstash console → QStash | No |

Variables marked **Build-time: Yes** are `NEXT_PUBLIC_*` and are inlined into
the JavaScript bundle at `next build`. They must be passed as Docker build args
(already wired in `docker-compose.yml`) and must not contain secrets.

---

## Design Trade-offs

### Serverless Postgres over HTTP (Neon) vs a persistent connection pool

**Chosen:** Neon's HTTP driver — each query is an HTTPS POST. Zero connection
management, works from serverless runtimes and edge functions.

**Trade-off:** Each query carries HTTP overhead (~5–20 ms extra vs a pooled TCP
connection). For a workload dominated by short queries this is acceptable. Under
sustained high concurrency, a connection pooler (PgBouncer / Neon's built-in
pooler) running in front of Neon reclaims most of that overhead.

---

### tRPC vs REST vs GraphQL

**Chosen:** tRPC v11 with superjson. The TypeScript type of every procedure input
and output is inferred automatically on the client — no code generation, no schema
files, no manual DTO mapping.

**Trade-off:** tRPC is a monorepo-first solution. External consumers (mobile apps,
third-party integrations) cannot call these endpoints without the TypeScript
client. If an external API surface is ever required, REST or a public GraphQL
schema would need to be added on top.

---

### Upstash Workflow for AI pipelines vs BullMQ / Celery

**Chosen:** Upstash Workflow — serverless, HTTP-native, each step independently
retried by QStash without a long-lived worker process.

**Trade-off:** Vendor lock-in. The workflow API is specific to Upstash. Migrating
to a self-hosted queue (BullMQ, Temporal) would require rewriting the step
handlers, but the business logic (fetch transcript → call OpenAI → write DB)
is trivially portable. The operational simplicity — no worker fleet, no Redis
queue maintenance — outweighs the lock-in risk at this scale.

---

### ILIKE search vs Postgres full-text search vs a dedicated search engine

**Chosen:** `ILIKE '%query%'` — zero configuration, works on the existing schema.

**Trade-off:** `ILIKE` cannot use a B-tree index on the left-anchored wildcard
pattern. At tens of thousands of videos this becomes a sequential scan. The
correct upgrade path is a Postgres `tsvector` column with a GIN index (still
within Neon, no new infrastructure), or a dedicated engine (Typesense, Meilisearch)
for ranking, typo tolerance, and faceted filtering.

---

### Keyset pagination vs OFFSET pagination

**Chosen:** Keyset cursors using `(updated_at, id)` or `(view_count, id)`.

**Trade-off:** Keyset pagination is stable and O(index scan) at any page depth.
OFFSET pagination degrades to O(n) and drifts when rows are inserted between
page fetches. The downside is that random-access ("jump to page 47") is not
possible without re-scanning from the beginning — acceptable for infinite-scroll
UIs, not for traditional page-number navigation.

---

### Inline view-count subqueries vs denormalised count columns

**Chosen:** Correlated subqueries — `db.$count(videoViews, eq(videoViews.videoId, videos.id))`.

**Trade-off:** Every feed query issues a correlated subquery per returned row.
For a page of 20 videos that is 20 additional count expressions evaluated by the
planner (usually efficient with a partial index, but not free). The alternative is
a `view_count` integer column maintained by triggers or application-level
increment-on-write. Denormalisation trades read performance for write complexity
and eventual consistency risk. For the current load profile, the subquery approach
is simpler and correct.

---

### UploadThing for asset storage vs direct S3

**Chosen:** UploadThing — managed signed-URL generation, no S3 bucket
configuration, direct browser-to-storage upload.

**Trade-off:** UploadThing's pricing is per-GB transferred and stored, with limits
on the free tier. At volume, direct S3 + CloudFront is significantly cheaper and
more configurable (lifecycle policies, multi-region replication, presigned URL
expiry). Migration is straightforward: swap the upload endpoint and CDN base URL.

---

### Single-level like/dislike vs weighted engagement score

**Chosen:** Binary `reaction_type` enum (like | dislike), one row per user per
video.

**Trade-off:** The current model can compute a net-score but not a
confidence-adjusted one. YouTube's public-facing like count uses a variant of the
Wilson score interval to account for the ratio of likes to total votes, not just
the raw count. Implementing Wilson score requires only a derived column or a view;
the underlying data is already sufficient.

---

## Known Limitations & Scale Path

| Limitation | Current behaviour | Scale path |
|---|---|---|
| Trending algorithm | Raw all-time view count | Time-decayed score (e.g., Wilson score with exponential decay on `created_at`) |
| Search | `ILIKE` sequential scan | Postgres `tsvector` GIN index, then Typesense / Meilisearch |
| View counts | Correlated subquery per row | Materialised `view_count` column, incremented with atomic `UPDATE … SET view_count = view_count + 1` |
| No CDN for video delivery | Mux handles adaptive streaming | Mux already terminates at its own CDN edge; no change needed |
| Subtitles language | English only | Mux supports multi-language `generated_subtitles`; schema already stores `muxTrackId` |
| No notification system | Subscriptions stored, not acted on | Add a `notifications` table; fan-out on video publish via QStash |
| Mux CORS origin | `*` in development | Set to `NEXT_PUBLIC_APP_URL` in production (marked with TODO in source) |
| No analytics | Studio shows no creator metrics | Add a time-series events table or integrate PostHog / Plausible |
