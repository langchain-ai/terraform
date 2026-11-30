# A box: one Lite on one machine. Each target is one verb of bin/lite; `make` lists them. Settings given as
# NAME=value (make up size=m) reach bin/lite's environment and are saved in terraform.tfvars; ARGS passes
# Terraform flags; YES=1 and VERBOSE=1 pass through too.

LITE := ../bin/lite
VERBS := up plan preflight access status verify soak experiment down secrets values tf

.DEFAULT_GOAL := help
.PHONY: help $(VERBS)

help:
	@LITE_SHAPE=box $(LITE) help

$(VERBS):
	@LITE_SHAPE=box $(LITE) $@ $(ARGS)
