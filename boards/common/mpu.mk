# boards/common/mpu.mk — what memory protection asks of every compile of an image, ThreadX's own sources
# included (boards/common/mpu.h). A board.mk includes this and hands $(call mpu_defs,<regions>) to its
# defines, the number being the MPU regions its core has.
#
# TX_ENABLE_EXECUTION_CHANGE_NOTIFY: ThreadX calls tx_switch.c at every thread switch, which moves the
# guard under the running thread's stack. The kernel's own files must be built with it.
# The kernel's timer thread gets its usual 1024 bytes and the room its guard takes (MPU_GUARD_ROOM).
mpu_defs = -DMCU_MPU_REGIONS=$(1) -DTX_ENABLE_EXECUTION_CHANGE_NOTIFY -DTX_TIMER_THREAD_STACK_SIZE=1280
