// Isolated process only. Compile the bridge here to reach token exhaustion
// without introducing a production hook or issuing billions of handles.
#include "../Sources/Physics/CBridge/AegisPhysicsBridge.cpp"
#include <cstdio>

int main() {
    int32_t result = 0;
    AegisPhysicsWorldOwner world(aegis_physics_create(4, {}, &result));
    if (!world) return 1;
    uint64_t ids[2];
    for (int i = 0; i < 2; ++i) {
        ids[i] = aegis_physics_add_sphere(world.get(), {float(i * 3), 0, 0}, 0.5f, 1, 1, 0.5f, 0);
        if (!ids[i]) return 2;
    }
    uint64_t output[] = {11, 12};
    uint64_t duplicate[] = {ids[0], ids[0]};
    AegisPhysicsWorldOwner invalid(aegis_physics_clone(world.get(), duplicate, output, 2, &result));
    if (invalid || result != AEGIS_PHYSICS_WORLD_CREATE_FAILED || output[0] != 11 || output[1] != 12) return 8;
    uint64_t overlap[] = {ids[1], ids[0], 0};
    AegisPhysicsWorldOwner copy(aegis_physics_clone(world.get(), overlap, overlap + 1, 2, &result));
    if (!copy || result != AEGIS_PHYSICS_WORLD_CREATE_OK) return 9;
    AegisPhysicsTransform transform{};
    for (int i = 0; i < 2; ++i) {
        if (!aegis_physics_transform(copy.get(), overlap[i + 1], &transform)
            || transform.position.x != float(3 - i * 3)) return 10;
    }
    copy.reset();
    next_body.store(UINT64_MAX - 1);
    AegisPhysicsWorldOwner failed(aegis_physics_clone(world.get(), ids, output, 2, &result));
    if (failed || result != AEGIS_PHYSICS_WORLD_CREATE_FAILED || next_body.load() != UINT64_MAX) return 3;
    if (output[0] != 11 || output[1] != 12) {
        std::fprintf(stderr, "Partial clone mapping escaped\n");
        return 4;
    }
    if (active_worlds.load() != 1 || aegis_physics_step(world.get(), 1.0f / 60)) return 5;
    for (auto id : ids)
        if (!aegis_physics_transform(world.get(), id, &transform)) return 6;
    world.reset();
    if (active_worlds.load()) return 7;
    std::puts("Late clone refusal preserved output and source, all slots released");
}
