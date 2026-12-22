# `make` alone lists the targets. Each one runs a uv command, so the README's commands work without make.

.DEFAULT_GOAL := help

help: ## this screen
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-8s %s\n", $$1, $$2}'

setup: ## install smithtop and its dev tools into .venv (needs uv 0.13.4 or later)
	uv sync --group dev

check: ## every gate CI runs: ruff, then the offline tests
	uv run --group dev ruff check src tests
	uv run --group dev pytest -q

run: ## the dashboard of the active connection, from this checkout
	uv run smithtop

.PHONY: help setup check run
