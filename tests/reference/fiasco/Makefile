PKGDIR ?= .
L4DIR ?= $(PKGDIR)/../..

TARGET = l4-core-ipc-probe
SRC_C = ipc.c
REQUIRES_LIBS = l4sys libpthread
BID_CAN_PIE = y

include $(L4DIR)/mk/prog.mk
