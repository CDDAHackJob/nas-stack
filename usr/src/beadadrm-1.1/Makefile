# Modified by HackJob, 2026-12-22, from JT365/beada branch ub-6.11.0
# (commit 9e4d98f1e88c): BEADA_TEST=1 on the make command line compiles in
# the test_fail fault injection; the DKMS build never sets it. See
# README.provenance.
obj-m += beadaDRM.o
beadaDRM-objs := beada_drv.o statusLinkProtocol.o panelLinkProtocol.o beada_device.o
ifeq ($(BEADA_TEST),1)
ccflags-y += -DBEADA_TEST
endif
