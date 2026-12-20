// Build separately against the pinned Jolt headers. Replace only the global
// registration entry points in this executable, never in the engine.
#include "../Sources/Physics/CBridge/JoltRegistration.h"
#include <string_view>

static std::string_view scenario;
static int checks, allocators, registrations;

namespace JPH {
Factory *Factory::sInstance = nullptr;
AllocateFunction Allocate = nullptr;
ReallocateFunction Reallocate = nullptr;
FreeFunction Free = nullptr;
AlignedAllocateFunction AlignedAllocate = nullptr;
AlignedFreeFunction AlignedFree = nullptr;
bool VerifyJoltVersionIDInternal(uint64 version) {
    ++checks;
    return version == JPH_VERSION_ID && scenario != "mismatch";
}
void RegisterDefaultAllocator() {
    ++allocators;
    if (scenario == "allocator") throw std::bad_alloc();
}
void RegisterTypesInternal(uint64 version) {
    ++registrations;
    if (!Factory::sInstance || version != JPH_VERSION_ID) throw 1;
    if (scenario == "types") throw std::bad_alloc();
}
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    scenario = argv[1];
    JPH::Factory foreign;
    if (scenario == "foreign") JPH::Factory::sInstance = &foreign;
    const auto foreignFree = +[](void *) {};
    if (scenario == "foreign-hooks") JPH::Free = foreignFree;
    const bool expected = scenario == "success";
    for (int attempt = 0; attempt < 3; ++attempt) {
        if (aegis::registerJolt() != expected) return 3;
    }
    if (checks != 1) return 4;
    if (scenario == "foreign-hooks" && JPH::Free != foreignFree) return 8;
    const bool admitted = scenario != "mismatch" && scenario != "foreign" && scenario != "foreign-hooks";
    if (allocators != int(admitted) || registrations != int(admitted && scenario != "allocator")) return 5;
    if (!expected) return JPH::Factory::sInstance == (scenario == "foreign" ? &foreign : nullptr) ? 0 : 6;
    JPH::Factory::sInstance = &foreign;
    return !aegis::registerJolt() && JPH::Factory::sInstance == &foreign ? 0 : 7;
}
