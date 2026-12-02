#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/Core/JobSystemSingleThreaded.h>
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Body/BodyFilter.h>
#include <Jolt/Physics/Collision/ShapeCast.h>
#include <Jolt/Physics/Collision/CollisionCollectorImpl.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/StateRecorder.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/RegisterTypes.h>
#include "AegisPhysicsBridge.h"
#include <atomic>
#include <cmath>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <cstring>
#include <memory>

using namespace JPH;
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
struct AegisPhysicsWorld {
    Layers layers;
    PairFilter pairs;
    BroadFilter filter;
    TempAllocatorImpl temporary{16 * 1024 * 1024};
    JobSystemSingleThreaded jobs{cMaxPhysicsJobs};
    PhysicsSystem system;
    std::mutex mutex;
    std::unordered_map<uint64_t, Record> bodies;
    uint32_t maximum;
    AegisPhysicsVector gravity;
    bool failed = false;

    AegisPhysicsWorld(uint32_t limit, AegisPhysicsVector g) : maximum(limit), gravity(g) {
        system.Init(limit, 0, 4096, 2048, layers, filter, pairs);
        system.SetGravity(Vec3(g.x, g.y, g.z));
        bodies.reserve(limit);
    }
    ~AegisPhysicsWorld() {
        auto &interface = system.GetBodyInterface();
        for (const auto &entry : bodies) {
            interface.RemoveBody(entry.second.native);
            interface.DestroyBody(entry.second.native);
        }
    }
};
static bool valid_vector(AegisPhysicsVector v, float limit) {
    return std::isfinite(v.x) && std::isfinite(v.y) && std::isfinite(v.z)
        && std::abs(v.x) <= limit && std::abs(v.y) <= limit && std::abs(v.z) <= limit;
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
AegisPhysicsWorld *aegis_physics_create(uint32_t maximum, AegisPhysicsVector gravity) {
    if (maximum < 1 || maximum > 256 || !valid_vector(gravity, 1000) || !register_jolt()) return nullptr;
    return new AegisPhysicsWorld(maximum, gravity);
}
void aegis_physics_destroy(AegisPhysicsWorld *world) { delete world; }
uint64_t aegis_physics_add_box(AegisPhysicsWorld *world, AegisPhysicsVector p,
                               AegisPhysicsVector extent, int dynamic, float mass) {
    if (!world || !valid_vector(p, 100000) || !valid_vector(extent, 1000)
        || extent.x < .05f || extent.y < .05f || extent.z < .05f
        || (dynamic < 0 || dynamic > 3) || !std::isfinite(mass) || mass < .001f || mass > 100000) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed || world->bodies.size() >= world->maximum) return 0;
    uint64_t token = next_body.load(std::memory_order_relaxed);
    while (token != UINT64_MAX &&
           !next_body.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
    if (token == UINT64_MAX) return 0;
    BoxShapeSettings shape(Vec3(extent.x, extent.y, extent.z));
    auto result = shape.Create();
    if (result.HasError()) return 0;
    BodyCreationSettings settings(result.Get(), RVec3(p.x, p.y, p.z), Quat::sIdentity(),
        dynamic == 1 ? EMotionType::Dynamic : dynamic >= 2 ? EMotionType::Kinematic : EMotionType::Static, dynamic ? 1 : 0);
    settings.mIsSensor = dynamic == 3;
    if (dynamic == 1) {
        settings.mOverrideMassProperties = EOverrideMassProperties::CalculateInertia;
        settings.mMassPropertiesOverride.mMass = mass;
        settings.mMotionQuality = EMotionQuality::LinearCast;
    }
    auto &interface = world->system.GetBodyInterface();
    Body *body = interface.CreateBody(settings);
    if (!body) return 0;
    BodyID id = body->GetID();
    world->bodies.emplace(token, Record{id, dynamic, mass});
    interface.AddBody(id, dynamic ? EActivation::Activate : EActivation::DontActivate);
    return token;
}
int aegis_physics_remove(AegisPhysicsWorld *world, uint64_t value) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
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
uint32_t aegis_physics_step(AegisPhysicsWorld *world, float seconds) {
    if (!world || !std::isfinite(seconds) || seconds <= 0 || seconds > .05f) return UINT32_MAX;
    std::lock_guard guard(world->mutex);
    if (world->failed) return UINT32_MAX;
    auto result = uint32_t(world->system.Update(seconds, 1, &world->temporary, &world->jobs));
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
                                       const uint64_t *old_ids, uint64_t *new_ids, uint32_t count) {
    if (!world || (count && (!old_ids || !new_ids))) return nullptr;
    std::lock_guard guard(world->mutex);
    if (world->failed || count != world->bodies.size()) return nullptr;
    // Ensure every ID appears exactly once before constructing anything.
    std::unordered_map<uint64_t, bool> seen;
    for (uint32_t i = 0; i < count; ++i) {
        if (world->bodies.find(old_ids[i]) == world->bodies.end() || !seen.emplace(old_ids[i], true).second)
            return nullptr;
    }
    BoundedRecorder recorder;
    world->system.SaveState(recorder);
    if (recorder.IsFailed()) return nullptr;
    std::unique_ptr<AegisPhysicsWorld> copy(new AegisPhysicsWorld(world->maximum, world->gravity));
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
        copy->bodies.emplace(token, Record{created->GetID(), record.motion, record.mass});
        destination.AddBody(created->GetID(), EActivation::DontActivate);
        new_ids[i] = token;
    }
    if (!copy->system.RestoreState(recorder) || recorder.IsFailed()) return nullptr;
    return copy.release();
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
    for (const auto &record : world->bodies) {
        if (record.second.native == collector.mHit.mBodyID2) { out->body = record.first; break; }
    }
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
    for (const auto &record : world->bodies) {
        if (record.second.native == collector.mHit.mBodyID2) { out->body = record.first; break; }
    }
    if (!out->body) return 0;
    auto axis = collector.mHit.mPenetrationAxis;
    if (axis.LengthSq() <= 1.0e-12f) return 0;
    auto normal = -axis.Normalized();
    out->depth = collector.mHit.mPenetrationDepth;
    out->normal = {normal.GetX(), normal.GetY(), normal.GetZ()};
    return std::isfinite(out->depth) && std::isfinite(out->normal.x) &&
        std::isfinite(out->normal.y) && std::isfinite(out->normal.z);
}
