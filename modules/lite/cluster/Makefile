# A cluster: many Lites on one Kubernetes cluster, each a tenant. Each target is one verb of bin/lite; `make`
# lists them. TENANT=<name> picks a tenant for verify, soak and down; ARGS passes Terraform flags; YES=1
# passes through.

LITE := ../bin/lite
VERBS := up plan access status verify soak down secrets values tf

.DEFAULT_GOAL := help
.PHONY: help $(VERBS)

help:
	@LITE_SHAPE=cluster $(LITE) help

$(VERBS):
	@LITE_SHAPE=cluster $(LITE) $@ $(ARGS)
