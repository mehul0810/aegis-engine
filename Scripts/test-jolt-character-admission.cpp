// Standalone single-threaded fault control. Never replace hooks in a running host.
#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>
#include <AegisPhysicsBridge.h>
#include <cstdio>
#include <memory>
#include <new>

template<class T>
static bool rejectsOwnerChange(T &hook, T replacement, AegisPhysicsWorld *source, uint64_t body) {
    const auto original = hook;
    int32_t created = -1, cloned = -1;
    uint64_t output = 123;
    hook = replacement;
    auto *other = aegis_physics_create(1, {}, &created);
    auto *copy = aegis_physics_clone(source, &body, &output, 1, &cloned);
    const bool untouched = hook == replacement;
    hook = original;
    const bool rejected = !other && !copy && created == AEGIS_PHYSICS_WORLD_CREATE_FAILED
        && cloned == AEGIS_PHYSICS_WORLD_CREATE_FAILED && output == 123;
    if (other) aegis_physics_destroy(other);
    if (copy) aegis_physics_destroy(copy);
    return untouched && rejected;
}

// Forward to the real allocator so even a regression admitting a world
// cannot pair incompatible allocation and deallocation functions.
template<class R, class... Args>
static bool rejectsReplacement(R (*&hook)(Args...), AegisPhysicsWorld *source, uint64_t body) {
    // Free and AlignedFree share a signature. Refresh the target each time.
    static R (*original)(Args...);
    original = hook;
    static unsigned calls = 0;
    calls = 0;
    const auto replacement = +[](Args... args) -> R {
        ++calls;
        return original(args...);
    };
    return rejectsOwnerChange(hook, replacement, source, body) && calls == 0;
}

static bool ownershipAdmission() {
    using World = std::unique_ptr<AegisPhysicsWorld, decltype(&aegis_physics_destroy)>;
    int32_t result = 0;
    World source(aegis_physics_create(1, {}, &result), aegis_physics_destroy);
    if (!source) return false;
    const auto body = aegis_physics_add_sphere(source.get(), {3, 0, 0}, 0.5f, 1, 1, 0.5f, 0);
    JPH::Factory foreign;
    if (!body || !rejectsOwnerChange(JPH::Factory::sInstance, &foreign, source.get(), body)
        || !rejectsReplacement(JPH::Allocate, source.get(), body)
        || !rejectsReplacement(JPH::Reallocate, source.get(), body)
        || !rejectsReplacement(JPH::Free, source.get(), body)
        || !rejectsReplacement(JPH::AlignedAllocate, source.get(), body)
        || !rejectsReplacement(JPH::AlignedFree, source.get(), body)) return false;
    uint64_t mapped = 0;
    World copy(aegis_physics_clone(source.get(), &body, &mapped, 1, &result), aegis_physics_destroy);
    AegisPhysicsTransform transform{};
    return copy && result == AEGIS_PHYSICS_WORLD_CREATE_OK && mapped && mapped != body
        && aegis_physics_transform(copy.get(), mapped, &transform) && transform.position.x == 3
        && aegis_physics_transform(source.get(), body, &transform) && transform.position.x == 3
        && !aegis_physics_step(source.get(), 1.0f / 60);
}

// Exercise the linked C entry points in this process only. Catch an escaping
// exception here so a regression fails the test without reaching Swift.
static bool bodyAdmission() {
    int32_t status = 0;
    std::unique_ptr<AegisPhysicsWorld, decltype(&aegis_physics_destroy)> owner(
        aegis_physics_create(2, {}, &status), aegis_physics_destroy);
    auto *world = owner.get();
    if (!world) return false;
    const auto survivor = aegis_physics_add_sphere(world, {9, 0, 0}, 0.5f, 1, 1, 0.2f, 0);
    if (!survivor) return false;

    static auto allocate = JPH::Allocate;
    static auto aligned = JPH::AlignedAllocate;
    static unsigned remaining;
    int32_t capacity = -1;
    auto check = [&](const char *name, unsigned request, auto add, bool reportsCapacity = false) {
        capacity = -1;
        remaining = request;
        JPH::Allocate = [](size_t size) -> void * {
            if (remaining && --remaining == 0) throw std::bad_alloc();
            return allocate(size);
        };
        JPH::AlignedAllocate = [](size_t size, size_t alignment) -> void * {
            if (remaining && --remaining == 0) throw std::bad_alloc();
            return aligned(size, alignment);
        };
        uint64_t refused = 0;
        bool escaped = false;
        try { refused = add(); } catch (const std::bad_alloc &) { escaped = true; }
        JPH::Allocate = allocate;
        JPH::AlignedAllocate = aligned;
        if (escaped || remaining || refused || (reportsCapacity && capacity != 1)) {
            std::fprintf(stderr, "%s: escaped=%d remaining=%u published=%d\n",
                         name, escaped, remaining, refused != 0);
            return false;
        }
        AegisPhysicsTransform pose{};
        if (!aegis_physics_transform(world, survivor, &pose) || pose.position.x != 9) return false;
        const auto accepted = add();
        if (!accepted || accepted == survivor || (reportsCapacity && capacity != 0)
            || aegis_physics_step(world, 1.0f / 60)
            || !aegis_physics_remove(world, accepted)) return false;
        std::printf("%s: allocation refused, slot reused and world stepped\n", name);
        return true;
    };
    const AegisPhysicsQuaternion identity{0, 0, 0, 1};
    const AegisPhysicsVector points[] = {{}, {1, 0, 0}, {0, 1, 0}, {0, 0, 1}};
    const uint32_t indices[] = {0, 1, 2};
    const AegisCompoundPart parts[] = {{AEGIS_PART_BOX, {}, {1, 1, 1}, identity, 0},
                                       {AEGIS_PART_SPHERE, {2, 0, 0}, {}, identity, 0.5f}};
    const uint32_t invalid[] = {0, 1, 3};
    if (aegis_physics_try_add_geometry(world, {}, identity, points, 3, invalid, 3, 0, 1, 0.2f, 0,
                                       &capacity) || capacity != 0) return false;
    auto box = [&] { return aegis_physics_add_box(world, {}, {1, 1, 1}, identity, 1, 1); };
    const auto occupied = box();
    if (!occupied || aegis_physics_try_add_geometry(world, {}, identity, points, 3, indices, 3,
                                                    0, 1, 0.2f, 0, &capacity)
        || capacity != 1 || !aegis_physics_remove(world, occupied)) return false;
    return check("box shape", 1, box) && check("dynamic body", 2, box)
        && check("broad phase preparation", 3, box)
        && check("moving box", 1, [&] {
            return aegis_physics_add_moving_box(world, {}, {1, 1, 1}, identity, 1, 0.2f, 0, {1, 0, 0}, {});
        }) && check("sphere", 1, [&] {
            return aegis_physics_add_sphere(world, {}, 1, 1, 1, 0.2f, 0);
        }) && check("hull", 1, [&] {
            return aegis_physics_add_geometry(world, {}, identity, points, 4, nullptr, 0, 1, 1, 0.2f, 0);
        }) && check("mesh", 1, [&] {
            return aegis_physics_try_add_geometry(world, {}, identity, points, 3, indices, 3, 0, 1,
                                                   0.2f, 0, &capacity);
        }, true) && check("compound", 1, [&] {
            return aegis_physics_add_compound(world, {}, identity, parts, 2, 1, 1, 0.2f, 0);
        });
}

int main() {
    if (!bodyAdmission()) return 11;
    if (!ownershipAdmission()) return 8;
    std::puts("Displaced factory and five allocator hooks refused creation and cloning, restored ownership succeeded");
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
    const AegisCharacterMove moves[] = {{first, {1, 0, 0}, 0, 0}, {first, {2, 0, 0}, 0, 0}};
    const auto batch = [&](const AegisCharacterMove *data, uint32_t count) {
        return aegis_physics_try_move_characters(world.get(), data, count, 1.0f / 60);
    };
    if (batch(nullptr, 1) != AEGIS_CHARACTER_MOVE_INVALID
        || batch(moves, 0) != AEGIS_CHARACTER_MOVE_INVALID
        || batch(moves, UINT32_MAX) != AEGIS_CHARACTER_MOVE_INVALID
        || batch(moves, 2) != AEGIS_CHARACTER_MOVE_INVALID) return 9;
    const uint64_t keys[] = {2, 1};
    if (aegis_physics_try_move_characters_with_order(world.get(), moves, keys, 2, 1.0f / 60)
        != AEGIS_CHARACTER_MOVE_INVALID) return 11;
    AegisPhysicsCharacterState state{};
    if (!aegis_physics_character_state(world.get(), first, &state) || state.transform.position.x != 0
        || batch(moves, 1) != AEGIS_CHARACTER_MOVE_OK
        || !aegis_physics_character_state(world.get(), first, &state) || state.transform.position.x <= 0) return 10;
    std::puts("Malformed character batches refused before movement, single input recovered");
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
