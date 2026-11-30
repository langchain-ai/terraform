# LangSmith Lite: a tenant's LangSmith, tracing only, as a box (box/) or a cluster of them (cluster/).
# Here, the module's own verbs; `make` lists them. A box's are `make -C box`, a cluster's `make -C cluster`.

LITE := bin/lite
VERBS := check render pins report compare

.DEFAULT_GOAL := help
.PHONY: help $(VERBS)

help:
	@LITE_SHAPE=module $(LITE) help

$(VERBS):
	@LITE_SHAPE=module $(LITE) $@ $(ARGS)
