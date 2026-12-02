# Boxes: each one Lite on one machine, an install of its own name (make use NAME=<name>). Each target is one
# verb of bin/lite; `make` lists them. Settings given as key=value (make up size=m) reach bin/lite's
# environment and are saved in the install's terraform.tfvars; ARGS passes
# Terraform flags; YES=1 and VERBOSE=1 pass through too. Each experiment, a file in ../experiments, is a
# target of its own name: make ceiling.

LITE := ../bin/lite
VERBS := use up plan preflight access status verify soak down secrets values tf
EXPERIMENTS := $(basename $(notdir $(wildcard ../experiments/*.yaml)))

.DEFAULT_GOAL := help
.PHONY: help $(VERBS) $(EXPERIMENTS)

help:
	@LITE_SHAPE=box $(LITE) help

$(VERBS):
	@LITE_SHAPE=box $(LITE) $@ $(ARGS)

$(EXPERIMENTS):
	@LITE_SHAPE=box $(LITE) $@ $(ARGS)
