# The front door: `make` alone lists the targets. Each recipe is a plain command, so the README's
# commands work without make.

.DEFAULT_GOAL := help

help: ## this screen
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-10s %s\n", $$1, $$2}'

install: ## put `smithtop` on your PATH (uv tool install; pipx install when uv is missing)
	@if command -v uv >/dev/null 2>&1; then uv tool install --force .; \
	elif command -v pipx >/dev/null 2>&1; then pipx install --force .; \
	else echo "install uv (https://docs.astral.sh/uv/) or pipx first" >&2; exit 1; fi

uninstall: ## remove the installed `smithtop`
	@if command -v uv >/dev/null 2>&1 && uv tool list 2>/dev/null | grep -q '^smithtop '; then uv tool uninstall smithtop; \
	else pipx uninstall smithtop; fi

setup: ## smithtop and its dev tools in .venv (needs uv 0.13.4 or later)
	uv sync --group dev

check: ## every gate CI runs: ruff, then the offline tests
	uv run --group dev ruff check src tests
	uv run --group dev pytest -q

screenshots: ## redraw the README's screenshots from the made-up clusters (docs/screenshots)
	SMITHTOP_THEME=dark uv run python scripts/screenshots.py docs/screenshots
	SMITHTOP_THEME=light uv run python scripts/screenshots.py docs/screenshots

run: ## the dashboard from this checkout; ARGS="-C prod --check" passes flags
	uv run smithtop $(ARGS)

.PHONY: help install uninstall setup check screenshots run
