# ──────────────────────────────────────────────────────────────────────────────
#  new-tube — Docker convenience targets
#  Usage: make <target>
# ──────────────────────────────────────────────────────────────────────────────

.DEFAULT_GOAL := help
.PHONY: help \
        build build-no-cache \
        up down restart logs shell \
        dev dev-down dev-logs dev-shell \
        migrate lint typecheck \
        prune

COMPOSE      := docker compose
COMPOSE_DEV  := docker compose -f docker-compose.dev.yml

# ── Help ──────────────────────────────────────────────────────────────────────

help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} \
	     /^[a-zA-Z_-]+:.*?##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@echo ""

# ── Production ────────────────────────────────────────────────────────────────

build: ## Build the production image (uses layer cache)
	$(COMPOSE) build

build-no-cache: ## Build the production image from scratch (no cache)
	$(COMPOSE) build --no-cache

up: ## Start the production container (detached)
	$(COMPOSE) up -d

down: ## Stop and remove the production container
	$(COMPOSE) down

restart: ## Rolling restart of the production container
	$(COMPOSE) restart app

logs: ## Tail production logs (Ctrl-C to stop)
	$(COMPOSE) logs -f app

shell: ## Open a shell in the running production container
	$(COMPOSE) exec app sh

# ── Development ───────────────────────────────────────────────────────────────

dev: ## Start the dev container with hot-reload
	$(COMPOSE_DEV) up

dev-down: ## Stop and remove dev containers + anonymous volumes
	$(COMPOSE_DEV) down -v

dev-logs: ## Tail dev logs
	$(COMPOSE_DEV) logs -f app

dev-shell: ## Open a shell in the running dev container
	$(COMPOSE_DEV) exec app sh

# ── Database / tooling (runs inside the dev container) ───────────────────────

migrate: ## Run Drizzle migrations (requires dev container to be running)
	$(COMPOSE_DEV) exec app bunx drizzle-kit migrate

migrate-generate: ## Generate a new Drizzle migration from schema changes
	$(COMPOSE_DEV) exec app bunx drizzle-kit generate

lint: ## Run ESLint inside the dev container
	$(COMPOSE_DEV) exec app bun run lint

typecheck: ## Run tsc --noEmit inside the dev container
	$(COMPOSE_DEV) exec app bunx tsc --noEmit

# ── Housekeeping ──────────────────────────────────────────────────────────────

prune: ## Remove ALL stopped containers, dangling images, and unused volumes
	docker system prune -f
	docker volume prune -f
