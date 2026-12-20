// Standalone single-threaded fault control. Never replace hooks in a running host.
#include <Jolt/Jolt.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>
#include <AegisPhysicsBridge.h>
#include <cstdio>
#include <memory>
#include <new>

int main() {
    int32_t result = 0;
    std::unique_ptr<AegisPhysicsWorld, decltype(&aegis_physics_destroy)> world(
        aegis_physics_create(1, {}, &result), aegis_physics_destroy);
    if (!world) return 1;
    auto spawn = [&](int slot) {
        return aegis_physics_add_capsule_character(world.get(), {float(slot * 3), 0, 0},
                                                   0.35f, 0.55f, 45, 0.3f);
    };
    const auto first = spawn(0);
    if (!first) return 2;
    static auto allocate = JPH::Allocate;
    static auto aligned = JPH::AlignedAllocate;
    static unsigned failures = 0;
    JPH::Allocate = [](size_t size) -> void * {
        if (size == sizeof(JPH::CharacterVirtual)) { ++failures; throw std::bad_alloc(); }
        return allocate(size);
    };
    JPH::AlignedAllocate = [](size_t size, size_t alignment) -> void * {
        if (size == sizeof(JPH::CharacterVirtual)) { ++failures; throw std::bad_alloc(); }
        return aligned(size, alignment);
    };
    const auto refused = spawn(1);
    JPH::Allocate = allocate;
    JPH::AlignedAllocate = aligned;
    if (failures != 1 || refused != 0) return 3;
    for (int i = 1; i < 16; ++i) if (!spawn(i)) return 4;
    if (spawn(16)) return 5;
    if (!aegis_physics_move_character(world.get(), first, {1, 0, 0}, 0, 0, 1.0f / 60)) return 6;
    if (!aegis_physics_remove_character(world.get(), first) || !spawn(0)) return 7;
    world.reset();
    std::puts("Character allocation refused, all slots recovered and world destroyed");
}
