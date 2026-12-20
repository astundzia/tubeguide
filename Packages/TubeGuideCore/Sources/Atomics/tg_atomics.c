#include "tg_atomics.h"

// Translation unit anchor so SwiftPM compiles TubeGuideAtomics cleanly across all Apple targets.
int tg_atomics_abi_version(void) {
    return 1;
}
