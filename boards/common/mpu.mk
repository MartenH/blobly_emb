# boards/common/mpu.mk — what memory protection asks of every compile of an image, ThreadX's own sources
# included (boards/common/mpu.h). A board.mk includes this and hands $(call mpu_defs,<regions>) to its
# defines, the number being the MPU regions its core has.
#
# TX_INCLUDE_USER_DEFINE_FILE: ThreadX is built with tx_user.h, which says what of it is ours.
mpu_defs = -DMCU_MPU_REGIONS=$(1) -DTX_INCLUDE_USER_DEFINE_FILE
