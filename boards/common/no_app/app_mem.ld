/* For an image that runs no application code: no application memory. Such an image names this directory
   with -L; every other names its own gen/, whose app_mem.ld loom2v writes. The board's linker script
   includes the one it finds, so a link that names neither stops. */
