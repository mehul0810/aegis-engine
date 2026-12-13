#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Core/JobSystemSingleThreaded.h>
#include <Jolt/Core/JobSystemThreadPool.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Body/BodyFilter.h>
#include <Jolt/Physics/Collision/ShapeCast.h>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CollisionCollectorImpl.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/StateRecorder.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/MeshShape.h>
#include <Jolt/Physics/Collision/Shape/ConvexHullShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/RegisterTypes.h>
#include "AegisPhysicsBridge.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <cstring>
#include <memory>
#include <new>
#include <exception>

using namespace JPH;
static constexpr uint32_t maximum_active_worlds = AEGIS_PHYSICS_MAX_ACTIVE_WORLDS;
static std::atomic<uint32_t> active_worlds{0};

static bool reserve_world_slot() {
    uint32_t current = active_worlds.load(std::memory_order_relaxed);
    while (current < maximum_active_worlds) {
        if (active_worlds.compare_exchange_weak(current, current + 1, std::memory_order_acq_rel,
                                                std::memory_order_relaxed)) return true;
    }
    return false;
}

static void release_world_slot() {
    active_worlds.fetch_sub(1, std::memory_order_acq_rel);
}

class Layers final : public BroadPhaseLayerInterface {
public:
    uint GetNumBroadPhaseLayers() const override { return 2; }
    BroadPhaseLayer GetBroadPhaseLayer(ObjectLayer layer) const override { return BroadPhaseLayer(uint8(layer)); }
#if defined(JPH_EXTERNAL_PROFILE) || defined(JPH_PROFILE_ENABLED)
    const char *GetBroadPhaseLayerName(BroadPhaseLayer layer) const override {
        return uint8(layer) == 0 ? "static" : "moving";
    }
#endif
};
class PairFilter final : public ObjectLayerPairFilter {
public:
    bool ShouldCollide(ObjectLayer a, ObjectLayer b) const override { return a == 1 || b == 1; }
};
class BroadFilter final : public ObjectVsBroadPhaseLayerFilter {
public:
    bool ShouldCollide(ObjectLayer a, BroadPhaseLayer b) const override { return a == 1 || uint8(b) == 1; }
};
struct Record { BodyID native; int motion; float mass; };
struct CharacterRecord { Ref<CharacterVirtual> native; float stepHeight; };
// Updates and controller calls are serialized by the world. Jolt orders
// temporary allocations and releases even when jobs change threads.
class WorldScratch final : public TempAllocator {
    // Reserve the arena in the same checked, throwing allocation as its world.
    // A failed reservation is caught by create_world before Jolt starts an update.
    alignas(JPH_RVECTOR_ALIGNMENT) uint8_t arena[AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES];
    size_t used = 0;

    static size_t aligned(uint bytes) {
        return AlignUp(size_t(bytes), size_t(JPH_RVECTOR_ALIGNMENT));
    }
public:
    size_t peak = 0;
    void *Allocate(uint bytes) override {
        if (!bytes) return nullptr;
        const size_t length = aligned(bytes);
        // Jolt cannot unwind an in-flight job or accept a failed allocation.
        // Preserve its hard capacity and LIFO guards rather than corrupting state.
        if (length > sizeof(arena) - used) std::terminate();
        void *block = arena + used;
        used += length;
        peak = std::max(peak, used);
        return block;
    }
    void Free(void *block, uint bytes) override {
        if (!block && !bytes) return;
        const size_t length = aligned(bytes);
        if (length > used || block != arena + (used - length)) std::terminate();
        used -= length;
    }
};

// Each pool belongs to exactly one serialized world. Bound all pools together.
static std::atomic<uint32_t> reserved_workers{0};
static constexpr uint32_t maximum_workers = 4;
struct PhysicsWorkers {
    std::unique_ptr<JobSystemThreadPool> pool;
    uint32_t count = 0;

    uint32_t waiting = 0;
    uint32_t idle = 0;

    ~PhysicsWorkers() { release(); }

    void release() {
        pool.reset(); // Join before making the reservation available to another world.
        reserved_workers.fetch_sub(count, std::memory_order_relaxed);
        count = 0;
    }

    // Only resize between completed updates. A single power or workload change
    // immediately falls back to serial without starting or joining threads.
    void reconcile(uint32_t limit, bool busy) {
        if (!busy || limit < count || !limit) {
            waiting = 0;
            if (pool && ++idle >= 60) {
                release();
                idle = 0;
            }
            return;
        }
        idle = 0;
        if (!pool && ++waiting >= 60) {
            configure(limit);
            waiting = 0;
        }
    }

    void configure(uint32_t requested) {
        if (pool || !requested || requested > maximum_workers) return;
        uint32_t current = reserved_workers.load(std::memory_order_relaxed);
        for (;;) {
            if (current >= maximum_workers) return;
            const uint32_t slots = std::min(requested, maximum_workers - current);
            if (reserved_workers.compare_exchange_weak(current, current + slots, std::memory_order_relaxed)) {
                count = slots;
                break;
            }
        }
        try {
            pool = std::make_unique<JobSystemThreadPool>();
            pool->Init(cMaxPhysicsJobs, cMaxPhysicsBarriers, int(count));
        } catch (...) {
            pool.reset();
            reserved_workers.fetch_sub(count, std::memory_order_relaxed);
            count = 0;
        }
    }
};

struct AegisPhysicsWorld {
    Layers layers;
    PairFilter pairs;
    BroadFilter filter;
    WorldScratch temporary;
    JobSystemSingleThreaded jobs{cMaxPhysicsJobs};
    PhysicsSystem system;
    PhysicsWorkers workers;
    std::mutex mutex;
    std::unordered_map<uint64_t, Record> bodies;
    std::unordered_map<uint64_t, CharacterRecord> characters;
    CharacterVsCharacterCollisionSimple characterCollisions;
    uint32_t maximum;
    uint32_t maximumCharacters;
    AegisPhysicsVector gravity;
    bool failed = false;

    AegisPhysicsWorld(uint32_t limit, uint32_t characterLimit, AegisPhysicsVector g)
        : maximum(limit), maximumCharacters(characterLimit), gravity(g) {
        system.Init(limit, 0, 4096, 2048, layers, filter, pairs);
        system.SetGravity(Vec3(g.x, g.y, g.z));
        bodies.reserve(limit);
        characters.reserve(characterLimit);
    }
    ~AegisPhysicsWorld() {
        for (const auto &entry : characters)
            characterCollisions.Remove(entry.second.native.GetPtr());
        characters.clear();
        auto &interface = system.GetBodyInterface();
        for (const auto &entry : bodies) {
            interface.RemoveBody(entry.second.native);
            interface.DestroyBody(entry.second.native);
        }
    }
};

struct AegisPhysicsWorldDeleter {
    void operator()(AegisPhysicsWorld *world) const noexcept {
        if (!world) return;
        delete world;
        // Keep the admission slot until member destruction has freed the scratch buffer.
        release_world_slot();
    }
};
using AegisPhysicsWorldOwner = std::unique_ptr<AegisPhysicsWorld, AegisPhysicsWorldDeleter>;

static AegisPhysicsWorldOwner create_world(uint32_t maximum, uint32_t character_limit,
                                            AegisPhysicsVector gravity, int32_t *out_result) {
    if (!reserve_world_slot()) {
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED;
        return nullptr;
    }
    try {
        AegisPhysicsWorldOwner world(new AegisPhysicsWorld(maximum, character_limit, gravity));
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_OK;
        return world;
    } catch (const std::bad_alloc &) {
        release_world_slot();
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED;
        return nullptr;
    } catch (...) {
        release_world_slot();
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_FAILED;
        return nullptr;
    }
}
static bool valid_vector(AegisPhysicsVector v, float limit) {
    return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z)
        && std::abs(v.x) <= limit && std::abs(v.y) <= limit && std::abs(v.z) <= limit;
}
static bool valid_quaternion(AegisPhysicsQuaternion q) {
    if (!std::isfinite(q.x) || !std::isfinite(q.y) || !std::isfinite(q.z) || !std::isfinite(q.w)) return false;
    const double lengthSquared = double(q.x) * q.x + double(q.y) * q.y + double(q.z) * q.z + double(q.w) * q.w;
    return lengthSquared >= 0.998 && lengthSquared <= 1.002;
}
static int32_t ground_state(CharacterBase::EGroundState state) {
    switch (state) {
        case CharacterBase::EGroundState::OnGround: return AEGIS_PHYSICS_CHARACTER_ON_GROUND;
        case CharacterBase::EGroundState::OnSteepGround: return AEGIS_PHYSICS_CHARACTER_ON_STEEP_GROUND;
        case CharacterBase::EGroundState::NotSupported: return AEGIS_PHYSICS_CHARACTER_NOT_SUPPORTED;
        case CharacterBase::EGroundState::InAir: return AEGIS_PHYSICS_CHARACTER_IN_AIR;
    }
    return AEGIS_PHYSICS_CHARACTER_IN_AIR;
}
static bool register_jolt() {
    static std::once_flag registration;
    static bool available = false;
    std::call_once(registration, [] {
        // Do not replace a Jolt factory owned by a different integration.
        if (Factory::sInstance != nullptr) return;
        RegisterDefaultAllocator();
        Factory::sInstance = new Factory();
        RegisterTypes();
        available = true;
    });
    return available;
}
static std::atomic<uint64_t> next_body{1};
static std::atomic<uint64_t> next_character{1};
uint32_t aegis_physics_max_active_worlds(void) { return maximum_active_worlds; }
AegisPhysicsWorld *aegis_physics_create(uint32_t maximum, AegisPhysicsVector gravity, int32_t *out_result) {
    if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_FAILED;
    if (maximum < 1 || maximum > 256 || !valid_vector(gravity, 1000)) return nullptr;
    if (!register_jolt()) return nullptr;
    return create_world(maximum, 16, gravity, out_result).release();
}
uint32_t aegis_physics_scratch_peak(AegisPhysicsWorld *world) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    return uint32_t(world->temporary.peak);
}
void aegis_physics_destroy(AegisPhysicsWorld *world) {
    AegisPhysicsWorldOwner owner(world);
}
uint64_t aegis_physics_add_box(AegisPhysicsWorld *world, AegisPhysicsVector p,
                               AegisPhysicsVector extent, AegisPhysicsQuaternion orientation,
                               int dynamic, float mass) {
    return aegis_physics_add_box_with_surface(world, p, extent, orientation, dynamic, mass, 0.2f, 0.0f);
}
// Static bodies never enter the active set. Refresh nearby moving bodies
// when their support changes, including sleepers just above the surface.
static void wake_neighbors(BodyInterface &interface, BodyID id) {
    auto bounds = interface.GetShape(id)->GetWorldSpaceBounds(
        interface.GetCenterOfMassTransform(id), Vec3::sReplicate(1.0f));
    bounds.ExpandBy(Vec3::sReplicate(0.05f));
    interface.ActivateBodiesInAABox(bounds, SpecifiedBroadPhaseLayerFilter(BroadPhaseLayer(1)),
                                    SpecifiedObjectLayerFilter(1));
}

static uint64_t add_shape(AegisPhysicsWorld *world, AegisPhysicsVector p,
                          AegisPhysicsQuaternion orientation, int dynamic, float mass,
                          float friction, float restitution, const ShapeSettings &shape) {
    if (!world || !valid_vector(p, 100000)
        || !valid_quaternion(orientation)
        || !std::isfinite(friction) || friction < 0 || friction > 1
        || !std::isfinite(restitution) || restitution < 0 || restitution > 1
        || (dynamic < 0 || dynamic > 3) || !std::isfinite(mass) || mass < .001f || mass > 100000) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed || world->bodies.size() >= world->maximum) return 0;
    uint64_t token = next_body.load(std::memory_order_relaxed);
    while (token != UINT64_MAX &&
           !next_body.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
    if (token == UINT64_MAX) return 0;
    auto result = shape.Create();
    if (result.HasError()) return 0;
    if (dynamic == 1 && (!(result.Get()->GetInnerRadius() >= 0.01f)
        || !(result.Get()->GetVolume() > 0.000001f))) return 0;
    const Quat rotation = Quat(orientation.x, orientation.y, orientation.z, orientation.w).Normalized();
    BodyCreationSettings settings(result.Get(), RVec3(p.x, p.y, p.z), rotation,
        dynamic == 1 ? EMotionType::Dynamic : dynamic >= 2 ? EMotionType::Kinematic : EMotionType::Static, dynamic ? 1 : 0);
    settings.mUserData = token;
    settings.mIsSensor = dynamic == 3;
    settings.mFriction = friction;
    settings.mRestitution = restitution;
    if (dynamic == 1) {
        settings.mOverrideMassProperties = EOverrideMassProperties::CalculateInertia;
        settings.mMassPropertiesOverride.mMass = mass;
        settings.mMotionQuality = EMotionQuality::LinearCast;
    }
    auto &interface = world->system.GetBodyInterface();
    Body *body = interface.CreateBody(settings);
    if (!body) return 0;
    BodyID id = body->GetID();
    try {
        world->bodies.emplace(token, Record{id, dynamic, mass});
    } catch (const std::bad_alloc &) {
        interface.DestroyBody(id);
        return 0;
    }
    interface.AddBody(id, dynamic ? EActivation::Activate : EActivation::DontActivate);
    if (dynamic == 0) wake_neighbors(interface, id);
    return token;
}
uint64_t aegis_physics_add_geometry(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsQuaternion orientation, const AegisPhysicsVector *points, uint32_t count,
    const uint32_t *indices, uint32_t index_count, int dynamic, float mass,
    float friction, float restitution) {
    if (!world || !points || (dynamic != 0 && dynamic != 1)
        || count < (dynamic ? 4u : 3u) || count > (dynamic ? 128u : 2048u)) return 0;
    for (uint32_t i = 0; i < count; ++i)
        if (!valid_vector(points[i], 1000)) return 0;
    if (dynamic) {
        if (indices || index_count) return 0;
        Array<Vec3> vertices;
        vertices.reserve(count);
        for (uint32_t i = 0; i < count; ++i)
            vertices.emplace_back(points[i].x, points[i].y, points[i].z);
        ConvexHullShapeSettings hull(vertices);
        return add_shape(world, p, orientation, 1, mass, friction, restitution, hull);
    }
    if (!indices || index_count < 3 || index_count > 12288 || index_count % 3) return 0;
    VertexList vertices;
    vertices.reserve(count);
    for (uint32_t i = 0; i < count; ++i)
        vertices.emplace_back(points[i].x, points[i].y, points[i].z);
    IndexedTriangleList triangles;
    triangles.reserve(index_count / 3);
    for (uint32_t i = 0; i < index_count; i += 3) {
        uint32_t a = indices[i], b = indices[i+1], c = indices[i+2];
        if (a >= count || b >= count || c >= count) return 0;
        triangles.emplace_back(a, b, c, 0);
    }
    MeshShapeSettings mesh(std::move(vertices), std::move(triangles));
    // Never silently cook a partial collider if Jolt removed malformed faces.
    if (mesh.mIndexedTriangles.size() != index_count / 3) return 0;
    return add_shape(world, p, orientation, 0, 1, friction, restitution, mesh);
}
uint64_t aegis_physics_add_box_with_surface(AegisPhysicsWorld *world, AegisPhysicsVector p,
                               AegisPhysicsVector extent, AegisPhysicsQuaternion orientation,
                               int dynamic, float mass, float friction, float restitution) {
    if (!valid_vector(extent, 1000) || extent.x < .05f || extent.y < .05f || extent.z < .05f) return 0;
    BoxShapeSettings box(Vec3(extent.x, extent.y, extent.z));
    return add_shape(world, p, orientation, dynamic, mass, friction, restitution, box);
}
uint64_t aegis_physics_add_sphere(AegisPhysicsWorld *world, AegisPhysicsVector p, float radius,
                                  int dynamic, float mass, float friction, float restitution) {
    if (!std::isfinite(radius) || radius < .05f || radius > 1000) return 0;
    SphereShapeSettings sphere(radius);
    return add_shape(world, p, {0, 0, 0, 1}, dynamic, mass, friction, restitution, sphere);
}
int aegis_physics_remove(AegisPhysicsWorld *world, uint64_t value) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
    if (it->second.motion == 0) wake_neighbors(interface, it->second.native);
    interface.RemoveBody(it->second.native);
    interface.DestroyBody(it->second.native);
    world->bodies.erase(it);
    return 1;
}
int aegis_physics_impulse(AegisPhysicsWorld *world, uint64_t value, AegisPhysicsVector impulse) {
    if (!world || !valid_vector(impulse, 100000)) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || it->second.motion != 1 || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
    auto velocity = interface.GetLinearVelocity(it->second.native);
    double x = double(velocity.GetX()) + double(impulse.x) / it->second.mass;
    double y = double(velocity.GetY()) + double(impulse.y) / it->second.mass;
    double z = double(velocity.GetZ()) + double(impulse.z) / it->second.mass;
    // Jolt AddImpulse can be called many times between updates. Reject a
    // cumulative kick above this bound before it can overflow native state.
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z)
        || x*x + y*y + z*z > 250000.0) return 0;
    interface.AddImpulse(it->second.native, Vec3(impulse.x, impulse.y, impulse.z));
    return 1;
}
int aegis_physics_point_velocity(AegisPhysicsWorld *world, uint64_t value,
                                 AegisPhysicsVector point, AegisPhysicsVector *out) {
    if (!world || !out || !valid_vector(point, 100000)) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
    auto v = interface.GetPointVelocity(it->second.native, RVec3(point.x, point.y, point.z));
    AegisPhysicsVector result{v.GetX(), v.GetY(), v.GetZ()};
    if (!valid_vector(result, 1000000)) return 0;
    *out = result;
    return 1;
}
int aegis_physics_impulse_at(AegisPhysicsWorld *world, uint64_t value,
                             AegisPhysicsVector impulse, AegisPhysicsVector point) {
    if (!world || !valid_vector(impulse, 100000) || !valid_vector(point, 100000)) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || it->second.motion != 1 || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
    auto id = it->second.native;
    Vec3 kick(impulse.x, impulse.y, impulse.z);
    Vec3 velocity = interface.GetLinearVelocity(id);
    double x = double(velocity.GetX()) + double(impulse.x) / it->second.mass;
    double y = double(velocity.GetY()) + double(impulse.y) / it->second.mass;
    double z = double(velocity.GetZ()) + double(impulse.z) / it->second.mass;
    RVec3 position(point.x, point.y, point.z);
    Vec3 lever(position - interface.GetCenterOfMassPosition(id));
    Vec3 spin = interface.GetAngularVelocity(id) +
        interface.GetInverseInertia(id).Multiply3x3(lever.Cross(kick));
    double ax = spin.GetX(), ay = spin.GetY(), az = spin.GetZ();
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z)
        || x*x + y*y + z*z > 250000.0
        || !std::isfinite(ax) || !std::isfinite(ay) || !std::isfinite(az)
        || ax*ax + ay*ay + az*az > 250000.0) return 0;
    interface.AddImpulse(id, kick, position);
    return 1;
}
int aegis_physics_transform(AegisPhysicsWorld *world, uint64_t value, AegisPhysicsTransform *out) {
    if (!world || !out) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
    RVec3 p; Quat q;
    interface.GetPositionAndRotation(it->second.native, p, q);
    *out = {{float(p.GetX()), float(p.GetY()), float(p.GetZ())},
            {q.GetX(), q.GetY(), q.GetZ(), q.GetW()}};
    return 1;
}
uint32_t aegis_physics_reserved_workers(AegisPhysicsWorld *world) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    return world->workers.count;
}
uint32_t aegis_physics_configure_workers(AegisPhysicsWorld *world, uint32_t requested) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    world->workers.configure(requested);
    return world->workers.count;
}
uint32_t aegis_physics_step(AegisPhysicsWorld *world, float seconds) {
    uint32_t used = 0;
    return aegis_physics_step_adaptive(world, seconds, 0, 1, &used);
}
uint32_t aegis_physics_step_adaptive(AegisPhysicsWorld *world, float seconds,
    uint32_t worker_limit, uint32_t threshold, uint32_t *workers_used) {
    if (!workers_used || !threshold || !world || !std::isfinite(seconds) || seconds <= 0 || seconds > .05f) return UINT32_MAX;
    std::lock_guard guard(world->mutex);
    if (world->failed) return UINT32_MAX;
    JobSystem *jobs = &world->jobs;
    *workers_used = 0;
    const bool busy = world->system.GetNumActiveBodies(EBodyType::RigidBody) >= threshold;
    world->workers.reconcile(worker_limit, busy);
    if (busy && world->workers.pool && worker_limit >= world->workers.count) {
        jobs = world->workers.pool.get();
        *workers_used = world->workers.count;
    }
    auto result = uint32_t(world->system.Update(seconds, 1, &world->temporary, jobs));
    if (result != 0) world->failed = true;
    return result;
}

int aegis_physics_move_kinematic(AegisPhysicsWorld *world, uint64_t value, AegisPhysicsVector target, float seconds) {
    if (!world || !valid_vector(target, 100000) || !std::isfinite(seconds) || seconds <= 0 || seconds > .05f) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (world->failed || it == world->bodies.end() || (it->second.motion != 2 && it->second.motion != 3)) return 0;
    auto &interface = world->system.GetBodyInterface();
    auto position = interface.GetPosition(it->second.native);
    auto delta = RVec3(target.x, target.y, target.z) - position;
    // Reject teleports and tracking glitches that would create unbounded velocity.
    if (delta.LengthSq() > Square(100.0f * seconds)) return 0;
    interface.MoveKinematic(it->second.native, RVec3(target.x, target.y, target.z),
                            interface.GetRotation(it->second.native), seconds);
    return 1;
}

uint64_t aegis_physics_add_capsule_character(AegisPhysicsWorld *world, AegisPhysicsVector feet,
                                             float radius, float cylinder_half_height,
                                             float max_slope_degrees, float step_height) {
    if (!world || !valid_vector(feet, 100000) || !std::isfinite(radius) || radius < 0.15f || radius > 0.8f
        || !std::isfinite(cylinder_half_height) || cylinder_half_height < 0.1f || cylinder_half_height > 1.2f
        || !std::isfinite(max_slope_degrees) || max_slope_degrees < 0.0f || max_slope_degrees > 60.0f
        || !std::isfinite(step_height) || step_height < 0.0f || step_height > 0.8f
        || std::abs(world->gravity.x) > 1.0e-4f || std::abs(world->gravity.z) > 1.0e-4f
        || world->gravity.y > 1.0e-4f) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed || world->characters.size() >= world->maximumCharacters) return 0;
    uint64_t token = next_character.load(std::memory_order_relaxed);
    while (token != UINT64_MAX &&
           !next_character.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
    if (token == UINT64_MAX) return 0;

    CapsuleShapeSettings capsule(cylinder_half_height, radius);
    auto shapeResult = capsule.Create();
    if (shapeResult.HasError()) return 0;
    CharacterVirtualSettings settings;
    settings.mShape = shapeResult.Get();
    settings.mShapeOffset = Vec3(0, cylinder_half_height + radius, 0);
    settings.mMaxSlopeAngle = DegreesToRadians(max_slope_degrees);
    settings.mMaxCollisionIterations = 5;
    settings.mMaxConstraintIterations = 12;
    settings.mMaxNumHits = 128;
    Ref<CharacterVirtual> character = new CharacterVirtual(&settings,
        RVec3(feet.x, feet.y, feet.z), Quat::sIdentity(), token, &world->system);
    if (!character) return 0;
    character->SetCharacterVsCharacterCollision(&world->characterCollisions);
    world->characterCollisions.Add(character.GetPtr());
    world->characters.emplace(token, CharacterRecord{character, step_height});
    return token;
}

int aegis_physics_move_character(AegisPhysicsWorld *world, uint64_t value,
                                 AegisPhysicsVector horizontal_velocity, float heading_radians,
                                 float jump_speed, float seconds) {
    if (!world || !valid_vector(horizontal_velocity, 100.0f)
        || std::abs(horizontal_velocity.y) > 1.0e-4f || !std::isfinite(heading_radians)
        || std::abs(heading_radians) > 100000.0f || !std::isfinite(jump_speed)
        || jump_speed < 0.0f || jump_speed > 20.0f || !std::isfinite(seconds)
        || seconds <= 0.0f || seconds > 0.05f) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->characters.find(value);
    if (world->failed || it == world->characters.end()) return 0;
    CharacterVirtual &character = *it->second.native;
    const Vec3 currentVelocity = character.GetLinearVelocity();
    const bool onWalkableGround = character.GetGroundState() == CharacterBase::EGroundState::OnGround;
    if (onWalkableGround) character.UpdateGroundVelocity();
    const Vec3 groundVelocity = character.GetGroundVelocity();
    const bool movingAwayFromGround = (currentVelocity - groundVelocity).GetY() > 0.0f;
    Vec3 velocity;
    if (onWalkableGround && !movingAwayFromGround) {
        velocity = groundVelocity + Vec3(horizontal_velocity.x, 0, horizontal_velocity.z);
        if (jump_speed > 0.0f) velocity.SetY(velocity.GetY() + jump_speed);
        velocity += Vec3(world->gravity.x, world->gravity.y, world->gravity.z) * seconds;
    } else {
        velocity = currentVelocity;
        velocity.SetX(horizontal_velocity.x);
        velocity.SetZ(horizontal_velocity.z);
        velocity += Vec3(world->gravity.x, world->gravity.y, world->gravity.z) * seconds;
    }
    velocity.SetY(std::clamp(velocity.GetY(), -AEGIS_PHYSICS_CHARACTER_MAX_VERTICAL_SPEED_MPS,
                             AEGIS_PHYSICS_CHARACTER_MAX_VERTICAL_SPEED_MPS));
    if (!valid_vector({velocity.GetX(), velocity.GetY(), velocity.GetZ()}, 200.0f)) return 0;
    character.SetLinearVelocity(velocity);
    character.SetRotation(Quat::sRotation(Vec3::sAxisY(), heading_radians));

    CharacterVirtual::ExtendedUpdateSettings update;
    update.mStickToFloorStepDown = Vec3(0, -std::max(0.08f, it->second.stepHeight), 0);
    update.mWalkStairsStepUp = Vec3(0, it->second.stepHeight, 0);
    update.mWalkStairsStepDownExtra = Vec3(0, -it->second.stepHeight, 0);
    auto broadPhase = world->system.GetDefaultBroadPhaseLayerFilter(1);
    auto objectLayer = world->system.GetDefaultLayerFilter(1);
    BodyFilter bodyFilter;
    ShapeFilter shapeFilter;
    character.ExtendedUpdate(seconds, Vec3(world->gravity.x, world->gravity.y, world->gravity.z),
                             update, broadPhase, objectLayer, bodyFilter, shapeFilter, world->temporary);
    return 1;
}

int aegis_physics_character_state(AegisPhysicsWorld *world, uint64_t value,
                                  AegisPhysicsCharacterState *out) {
    if (!world || !out) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->characters.find(value);
    if (world->failed || it == world->characters.end()) return 0;
    const CharacterVirtual &character = *it->second.native;
    const RVec3 p = character.GetPosition();
    const Quat q = character.GetRotation();
    const Vec3 v = character.GetLinearVelocity();
    const Vec3 n = character.GetGroundNormal();
    const int32_t ground = ground_state(character.GetGroundState());
    *out = {{{float(p.GetX()), float(p.GetY()), float(p.GetZ())},
             {q.GetX(), q.GetY(), q.GetZ(), q.GetW()}},
            {v.GetX(), v.GetY(), v.GetZ()}, {n.GetX(), n.GetY(), n.GetZ()}, ground};
    // The creation bound protects the initial local frame, but a live character can
    // move beyond it. Keep the resulting position readable while rejecting values
    // that cannot be represented by the public Float-based transform.
    return std::isfinite(out->transform.position.x)
        && std::isfinite(out->transform.position.y)
        && std::isfinite(out->transform.position.z)
        && valid_vector(out->velocity, 200.0f)
        && valid_vector(out->ground_normal, 1.01f);
}

int aegis_physics_remove_character(AegisPhysicsWorld *world, uint64_t value) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->characters.find(value);
    if (world->failed || it == world->characters.end()) return 0;
    world->characterCollisions.Remove(it->second.native.GetPtr());
    world->characters.erase(it);
    return 1;
}

class BoundedRecorder final : public StateRecorder {
public:
    static constexpr size_t maximum = 8 * 1024 * 1024;
    std::vector<uint8_t> bytes;
    size_t position = 0;
    bool failure = false;
    BoundedRecorder() { bytes.reserve(maximum); }
    void WriteBytes(const void *data, size_t count) override {
        if (count > maximum - bytes.size()) { failure = true; return; }
        auto start = static_cast<const uint8_t *>(data);
        bytes.insert(bytes.end(), start, start + count);
    }
    void ReadBytes(void *data, size_t count) override {
        if (count > bytes.size() - position) {
            failure = true;
            std::memset(data, 0, count);
            return;
        }
        std::memcpy(data, bytes.data() + position, count);
        position += count;
    }
    bool IsEOF() const override { return position == bytes.size(); }
    bool IsFailed() const override { return failure; }
};
AegisPhysicsWorld *aegis_physics_clone(AegisPhysicsWorld *world,
                                       const uint64_t *old_ids, uint64_t *new_ids, uint32_t count,
                                       int32_t *out_result) {
    if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_FAILED;
    if (!world || (count && (!old_ids || !new_ids))) return nullptr;
    try {
        std::lock_guard guard(world->mutex);
        if (world->failed || count != world->bodies.size() || !world->characters.empty()) return nullptr;
        // Ensure every ID appears exactly once before constructing anything.
        std::unordered_map<uint64_t, bool> seen;
        for (uint32_t i = 0; i < count; ++i) {
            if (world->bodies.find(old_ids[i]) == world->bodies.end()
                || !seen.emplace(old_ids[i], true).second) return nullptr;
        }
        int32_t create_result = AEGIS_PHYSICS_WORLD_CREATE_FAILED;
        AegisPhysicsWorldOwner copy = create_world(world->maximum, world->maximumCharacters,
                                                   world->gravity, &create_result);
        if (!copy) {
            if (out_result) *out_result = create_result;
            return nullptr;
        }
        BoundedRecorder recorder;
        world->system.SaveState(recorder);
        if (recorder.IsFailed()) return nullptr;
        auto &destination = copy->system.GetBodyInterface();
        for (uint32_t i = 0; i < count; ++i) {
            auto &record = world->bodies.at(old_ids[i]);
            BodyLockRead source(world->system.GetBodyLockInterface(), record.native);
            if (!source.Succeeded()) return nullptr;
            auto settings = source.GetBody().GetBodyCreationSettings();
            Body *created = destination.CreateBodyWithID(record.native, settings);
            if (!created) return nullptr;
            uint64_t token = next_body.load(std::memory_order_relaxed);
            while (token != UINT64_MAX &&
                   !next_body.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
            if (token == UINT64_MAX) { destination.DestroyBody(created->GetID()); return nullptr; }
            created->SetUserData(token);
            copy->bodies.emplace(token, Record{created->GetID(), record.motion, record.mass});
            destination.AddBody(created->GetID(), EActivation::DontActivate);
            new_ids[i] = token;
        }
        if (!copy->system.RestoreState(recorder) || recorder.IsFailed()) return nullptr;
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_OK;
        return copy.release();
    } catch (const std::bad_alloc &) {
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED;
        return nullptr;
    } catch (...) {
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_FAILED;
        return nullptr;
    }
}

class DynamicFilter final : public BodyFilter {
public:
    explicit DynamicFilter(BodyID self) : ignored(self) {}
    bool ShouldCollide(const BodyID &id) const override { return id != ignored; }
    bool ShouldCollideLocked(const Body &body) const override { return body.IsDynamic(); }
private:
    BodyID ignored;
};
int aegis_physics_cast_dynamic(AegisPhysicsWorld *world, uint64_t value, AegisPhysicsVector displacement, AegisPhysicsHit *out) {
    if (!world || !out || !valid_vector(displacement, 1000)) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (world->failed || it == world->bodies.end() || (it->second.motion != 2 && it->second.motion != 3)) return 0;
    auto &interface = world->system.GetBodyInterface();
    auto id = it->second.native;
    auto shape = interface.GetShape(id);
    const auto position = interface.GetCenterOfMassPosition(id);
    const auto rotation = interface.GetRotation(id);
    RShapeCast cast(shape, Vec3::sOne(), RMat44::sRotationTranslation(rotation, position),
                    Vec3(displacement.x, displacement.y, displacement.z));
    ClosestHitCollisionCollector<CastShapeCollector> collector;
    DynamicFilter filter(id);
    world->system.GetNarrowPhaseQuery().CastShape(cast, ShapeCastSettings(), RVec3::sZero(), collector,
                                                  BroadPhaseLayerFilter(), ObjectLayerFilter(), filter);
    *out = {0, 1, {0, 0, 0}};
    if (!collector.HadHit()) return 1;
    out->body = interface.GetUserData(collector.mHit.mBodyID2);
    if (!out->body) return 0;
    out->fraction = std::max(0.0f, std::min(1.0f, collector.mHit.mFraction));
    auto axis = collector.mHit.mPenetrationAxis;
    if (axis.LengthSq() > 1.0e-12f) {
        auto normal = -axis.Normalized();
        out->normal = {normal.GetX(), normal.GetY(), normal.GetZ()};
    }
    return 1;
}

int aegis_physics_overlap_dynamic(AegisPhysicsWorld *world, uint64_t value, AegisPhysicsOverlap *out) {
    if (!world || !out) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (world->failed || it == world->bodies.end() || (it->second.motion != 2 && it->second.motion != 3)) return 0;
    auto &interface = world->system.GetBodyInterface();
    auto id = it->second.native;
    auto shape = interface.GetShape(id);
    const auto position = interface.GetCenterOfMassPosition(id);
    const auto rotation = interface.GetRotation(id);
    ClosestHitCollisionCollector<CollideShapeCollector> collector;
    DynamicFilter filter(id);
    world->system.GetNarrowPhaseQuery().CollideShape(shape, Vec3::sOne(),
        RMat44::sRotationTranslation(rotation, position), CollideShapeSettings(),
        RVec3::sZero(), collector, BroadPhaseLayerFilter(), ObjectLayerFilter(), filter);
    *out = {0, 0, {0, 0, 0}};
    if (!collector.HadHit() || collector.mHit.mPenetrationDepth <= 0) return 1;
    out->body = interface.GetUserData(collector.mHit.mBodyID2);
    if (!out->body) return 0;
    auto axis = collector.mHit.mPenetrationAxis;
    if (axis.LengthSq() <= 1.0e-12f) return 0;
    auto normal = -axis.Normalized();
    out->depth = collector.mHit.mPenetrationDepth;
    out->normal = {normal.GetX(), normal.GetY(), normal.GetZ()};
    return std::isfinite(out->depth) && std::isfinite(out->normal.x) &&
        std::isfinite(out->normal.y) && std::isfinite(out->normal.z);
}

class RayMotionFilter final : public BodyFilter, public BroadPhaseLayerFilter {
public:
    explicit RayMotionFilter(uint32_t selected) : mask(selected) {}
    bool ShouldCollide(BroadPhaseLayer layer) const override {
        return (mask & (layer == BroadPhaseLayer(0) ? 1u : 14u)) != 0;
    }
    bool ShouldCollideLocked(const Body &body) const override {
        uint32_t bit = body.IsSensor() ? 8 : body.IsDynamic() ? 2 : body.IsKinematic() ? 4 : 1;
        return (mask & bit) != 0;
    }
private:
    uint32_t mask;
};

int aegis_physics_cast_ray(AegisPhysicsWorld *world, AegisPhysicsVector start,
                           AegisPhysicsVector displacement, uint32_t mask, AegisPhysicsHit *out) {
    if (!world || !out || !valid_vector(start, 100000) || !valid_vector(displacement, 1000)
        || mask == 0 || (mask & ~15u) != 0) return 0;
    Vec3 delta(displacement.x, displacement.y, displacement.z);
    if (delta.LengthSq() < 1.0e-12f) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed) return 0;
    *out = {0, 1, {0, 0, 0}};
    RRayCast ray(RVec3(start.x, start.y, start.z), delta);
    RayCastResult hit;
    RayMotionFilter filter(mask);
    if (!world->system.GetNarrowPhaseQuery().CastRay(ray, hit, filter,
                                                      ObjectLayerFilter(), filter)) return 1;
    BodyLockRead body(world->system.GetBodyLockInterface(), hit.mBodyID);
    if (!body.Succeeded()) return 0;
    out->body = body.GetBody().GetUserData();
    if (!out->body) return 0;
    Vec3 normal = hit.mFraction == 0 ? -delta.Normalized()
        : body.GetBody().GetWorldSpaceSurfaceNormal(hit.mSubShapeID2, ray.GetPointOnRay(hit.mFraction));
    out->fraction = hit.mFraction;
    out->normal = {normal.GetX(), normal.GetY(), normal.GetZ()};
    return std::isfinite(out->fraction) && std::isfinite(out->normal.x) &&
           std::isfinite(out->normal.y) && std::isfinite(out->normal.z);
}
