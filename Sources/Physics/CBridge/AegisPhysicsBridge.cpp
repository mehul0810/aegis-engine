#include <Jolt/Jolt.h>
#include <Jolt/Core/JobSystemSingleThreaded.h>
#include "PhysicsJobPool.h"
#include <Jolt/Core/TempAllocator.h>
#include <Jolt/Physics/Body/BodyCreationSettings.h>
#include <Jolt/Physics/Body/BodyLock.h>
#include <Jolt/Physics/Body/BodyLockMulti.h>
#include <Jolt/Physics/Constraints/SwingTwistConstraint.h>
#include <Jolt/Physics/Body/BodyFilter.h>
#include <Jolt/Physics/Collision/ShapeCast.h>
#include <Jolt/Physics/Collision/BroadPhase/QuadTree.h>
#include <Jolt/Physics/Collision/ContactListener.h>
#include <tuple>
#include <Jolt/Physics/Collision/RayCast.h>
#include <Jolt/Physics/Collision/CollisionCollectorImpl.h>
#include <Jolt/Physics/Collision/CastResult.h>
#include <Jolt/Physics/StateRecorder.h>
#include <Jolt/Physics/Character/CharacterVirtual.h>
#include <Jolt/Physics/Collision/Shape/BoxShape.h>
#include <Jolt/Physics/Collision/Shape/MeshShape.h>
#include <Jolt/Physics/Collision/Shape/ConvexHullShape.h>
#include <Jolt/Physics/Collision/Shape/SphereShape.h>
#include <Jolt/Physics/Collision/Shape/StaticCompoundShape.h>
#include <Jolt/Physics/Collision/Shape/CapsuleShape.h>
#include <Jolt/Physics/PhysicsSystem.h>
#include <Jolt/Physics/PhysicsUpdateContext.h>
#include "JoltRegistration.h"
#include "AegisPhysicsBridge.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>
#include <sys/mman.h>
#include <unordered_map>
#include <vector>
#include <cstring>
#include <memory>
#include <new>
#include <exception>
#include <limits>

using namespace JPH;
static constexpr uint32_t maximum_active_worlds = AEGIS_PHYSICS_MAX_ACTIVE_WORLDS;
static constexpr uint32_t maximum_bodies = 256;
static constexpr uint32_t maximum_joints = 64;
static constexpr uint32_t maximum_contacts = 2048;
static constexpr int maximum_in_flight_pairs = 16384;
static constexpr int collision_steps = 1;

// Pinned Jolt 5.6.0, rigid bodies only. Sum even mutually exclusive blocks,
// including per-allocation padding, before permitting a solver configuration.
// Re-audit the allocation sites in ADR 0233 on any dependency change.
static_assert(JPH_VERSION_MAJOR == 5 && JPH_VERSION_MINOR == 6 && JPH_VERSION_PATCH == 0);
#ifdef JPH_USE_STD_VECTOR
#error "Recheck step array growth before using a different Jolt container"
#endif
static constexpr size_t scratchBlock(size_t bytes) {
    constexpr size_t alignment = JPH_RVECTOR_ALIGNMENT;
    return (bytes + alignment - 1) / alignment * alignment;
}
static constexpr size_t rigidStepScratchBound() {
    using Step = PhysicsUpdateContext::Step;
    constexpr size_t bodies = maximum_bodies;
    constexpr size_t links = maximum_contacts + maximum_joints;
    constexpr size_t splits = links / LargeIslandSplitter::cLargeIslandTreshold;
    // PhysicsSystem::Update, active constraints and continuous collision detection.
    size_t total = scratchBlock(sizeof(Step) * collision_steps)
        + scratchBlock(sizeof(BodyPair) * maximum_in_flight_pairs)
        + scratchBlock(sizeof(Constraint *) * maximum_joints)
        + scratchBlock(sizeof(Step::CCDBody) * bodies)
        + scratchBlock(sizeof(int) * bodies)
        + scratchBlock(sizeof(Step::CCDBody *) * bodies);
    // ContactConstraintManager reserves for the maximum manifold size.
    total += scratchBlock(size_t(ContactConstraintManager::cMaxConstraintSize) * maximum_contacts)
        + scratchBlock(sizeof(uint32_t) * maximum_contacts);
    // IslandBuilder: contact/joint links and indices, body IDs, three end
    // arrays, sort indices, comparison counts and position iteration counts.
    total += 2 * scratchBlock(sizeof(uint32_t) * maximum_contacts)
        + 2 * scratchBlock(sizeof(uint32_t) * maximum_joints)
        + scratchBlock(sizeof(BodyID) * bodies)
        + 3 * scratchBlock(sizeof(uint32_t) * (bodies + 1))
        + 2 * scratchBlock(sizeof(uint32_t) * bodies)
        + scratchBlock(sizeof(uint8_t) * bodies);
#ifdef JPH_TRACK_SIMULATION_STATS
    total += scratchBlock(sizeof(IslandBuilder::IslandStats) * bodies);
#endif
#ifdef JPH_VALIDATE_ISLAND_BUILDER
    total += scratchBlock(2 * sizeof(uint32_t) * maximum_contacts);
#endif
    // Disjoint islands each require at least the split threshold in links.
    total += scratchBlock(LargeIslandSplitter::cNumSplits / 8 * bodies)
        + 2 * scratchBlock(sizeof(uint32_t) * links)
        + scratchBlock(sizeof(LargeIslandSplitter::Splits) * splits);
    return total;
}
static_assert(collision_steps == 1 && rigidStepScratchBound() <= AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES,
              "Rigid update exceeds the primary scratch reservation");
uint32_t aegis_physics_rigid_step_scratch_bound(void) { return uint32_t(rigidStepScratchBound()); }

static constexpr uint32_t character_hits = AEGIS_PHYSICS_MAX_CHARACTER_HITS;
static constexpr size_t active_contact_capacity = character_hits + 1; // Extra floor or sweep contact.
static_assert(active_contact_capacity * sizeof(CharacterContact) * AEGIS_PHYSICS_MAX_CHARACTERS <= 512 * 1024);
static constexpr float predictive_distance = 0.1f;
static constexpr uint32_t character_constraint_iterations = 12;

// Pinned CharacterVirtual::ExtendedUpdate (ADR 0234). MoveToContact may
// retain its list while UpdateSupportingContact solves a copy. WalkStairs
// can keep steep normals live across both. Movement iterations are serial.
static constexpr size_t characterMoveScratchBound() {
    constexpr size_t contacts = active_contact_capacity;
    constexpr size_t constraints = 2 * contacts; // steep slopes add a second plane
    // Constraint is private. Round each field separately to overestimate
    // padding without depending on access to its internal representation.
    constexpr size_t constraintBytes = scratchBlock(sizeof(CharacterContact *))
        + 2 * scratchBlock(sizeof(float)) + scratchBlock(sizeof(Vec3))
        + scratchBlock(sizeof(Plane)) + scratchBlock(sizeof(bool));
    return 2 * scratchBlock(contacts * sizeof(CharacterContact))
        + scratchBlock(contacts * sizeof(Vec3))
        + scratchBlock(contacts * sizeof(CharacterContactKey))
        + scratchBlock(constraints * constraintBytes)
        + scratchBlock(constraints * sizeof(void *))
        + scratchBlock(character_constraint_iterations * sizeof(void *));
}
static_assert(characterMoveScratchBound() <= AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES,
              "Character movement exceeds the primary scratch reservation");
uint32_t aegis_physics_character_move_scratch_bound(void) { return uint32_t(characterMoveScratchBound()); }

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
struct Record { BodyID native; int motion; float mass; uint32_t leaves; };
struct JointRecord { Ref<TwoBodyConstraint> constraint; uint64_t bodyA; uint64_t bodyB; };
static std::atomic<uint64_t> next_joint{1};
struct CharacterRecord { Ref<CharacterVirtual> native; float stepHeight; float floorSnap; };
// Updates and controller calls are serialized by the world. Jolt orders
// temporary allocations and releases even when jobs change threads.
class WorldScratch final : public TempAllocator {
    static constexpr size_t capacity = AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES;
    uint8_t *arena;
    bool funded = false;
    size_t used = 0, spilled = 0, operationPeak = 0;
    size_t primaryLimit = capacity;

    static size_t aligned(uint bytes) {
        return scratchBlock(bytes);
    }
public:
    size_t peak = 0, reservePeak = 0;
    bool idle() const { return used == 0; }
    // Lifetime peaks also include prior operations and the working watermark
    // can deliberately spill. Audit only this call after all jobs have joined.
    bool beginOperation() {
        if (!idle()) return false;
        operationPeak = 0;
        return true;
    }
    bool completedWithin(size_t bound) const { return idle() && operationPeak <= bound; }
    WorldScratch() {
        // Reserve adjacent addresses before any jobs run. Only admitted slots
        // may be written. A later extension never moves the primary stack.
        void *base = mmap(nullptr, 2 * capacity, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (base == MAP_FAILED) throw std::bad_alloc();
        if (mprotect(base, capacity, PROT_READ | PROT_WRITE) != 0) {
            munmap(base, 2 * capacity);
            throw std::bad_alloc();
        }
        arena = static_cast<uint8_t *>(base);
    }
    WorldScratch(const WorldScratch &) = delete;
    WorldScratch &operator=(const WorldScratch &) = delete;
    ~WorldScratch() override {
        munmap(arena, 2 * capacity);
        if (funded) release_world_slot();
    }
    bool fundReserve() {
        if (funded || !reserve_world_slot()) return false;
        if (mprotect(arena + capacity, capacity, PROT_READ | PROT_WRITE) != 0) {
            release_world_slot();
            return false;
        }
        funded = true;
        return true;
    }
    void setLimit(size_t bytes) { primaryLimit = std::min(bytes, capacity); }
    void *tryAllocate(uint bytes) {
        if (!bytes) return nullptr;
        const size_t length = aligned(bytes);
        if (length > (funded ? 2 * capacity : capacity) - used) return nullptr;
        void *block = arena + used;
        used += length;
        operationPeak = std::max(operationPeak, used);
        // Keep whole-block spill telemetry even when a block spans the seam.
        if (funded && (spilled || used > primaryLimit)) {
            spilled += length;
            reservePeak = std::max(reservePeak, spilled);
        }
        peak = std::max(peak, used);
        return block;
    }
    void *Allocate(uint bytes) override {
        void *block = tryAllocate(bytes);
        // Jolt cannot unwind or accept a failed nonzero allocation in flight.
        if (bytes && !block) std::terminate();
        return block;
    }
    void Free(void *block, uint bytes) override {
        if (!block && !bytes) return;
        const size_t length = aligned(bytes);
        if (length > used || block != arena + (used - length)) std::terminate();
        if (spilled) {
            if (length > spilled) std::terminate();
            spilled -= length;
        }
        used -= length;
    }
};

// Both pinned job systems use a single lazily allocated cMaxPhysicsJobs
// page. Hold one dependency so the job never queues. Dropping the sole
// handle returns its slot while keeping the page for the first real tick.
// A failed allocation advances the freelist cursor, so discard that entire
// system on failure. Only call before publishing the world or pool.
static void reserveJobPage(JobSystem &jobs) {
    aegis::JoltAdmissionScope admission;
    jobs.CreateJob("Reserve solver jobs", Color::sBlue, [] {}, 1);
}

// Each pool belongs to exactly one serialized world. Bound all pools together.
static std::atomic<uint32_t> reserved_workers{0};
static constexpr uint32_t maximum_workers = 4;
// Allow 20 initial job sites (19 in the pinned Update) and one CCD
// batch. Each fits a JobHandleArray. Each extra collision job consumes
// at least one newly processed active body. No soft bodies or side jobs.
static_assert(collision_steps == 1 &&
              21 * PhysicsUpdateContext::cMaxConcurrency + maximum_bodies < cMaxPhysicsJobs);
static_assert(aegis::JoltUpdateReserve::capacity >= 2 * (maximum_active_worlds + maximum_workers));
static_assert(aegis::JoltUpdateReserve::bytes >= maximum_bodies * sizeof(Vec3));
struct PhysicsWorkers {
    aegis::JoltTreePage &treePage;
    explicit PhysicsWorkers(aegis::JoltTreePage &page) : treePage(page) {}
    std::unique_ptr<aegis::PhysicsJobPool> pool;
    uint32_t count = 0;

    uint32_t waiting = 0;
    uint32_t idle = 0;
    uint32_t pendingTarget = UINT32_MAX;

    ~PhysicsWorkers() { release(); }

    void release() {
        pool.reset(); // Join before making the reservation available to another world.
        reserved_workers.fetch_sub(count, std::memory_order_relaxed);
        count = 0;
    }

    // Only resize between completed updates. A single power or workload change
    // immediately falls back to serial without starting or joining threads.
    void reconcile(uint32_t limit, bool busy) {
        // The C entry points may alternate. Never borrow a measured streak
        // for legacy admission, or count legacy ticks toward an exact size.
        if (pendingTarget != UINT32_MAX) {
            pendingTarget = UINT32_MAX;
            waiting = 0;
        }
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

    // A partial grant can be slower than serial. Only use the measured
    // size, and never churn threads on a single workload or power change.
    void reconcileMeasured(uint32_t target) {
        if (target == count) {
            waiting = idle = 0;
            return;
        }
        if (target != pendingTarget) {
            pendingTarget = target;
            waiting = 0;
        }
        ++waiting;
        if (pool && ++idle >= 60) {
            release();
            idle = 0;
        }
        if (waiting == 60) {
            configure(target, true);
            waiting = 0;
        }
    }

    void configure(uint32_t requested, bool exact = false) {
        if (pool || !requested || requested > maximum_workers) return;
        uint32_t current = reserved_workers.load(std::memory_order_relaxed);
        for (;;) {
            if (current >= maximum_workers) return;
            const uint32_t slots = std::min(requested, maximum_workers - current);
            if (exact && slots != requested) return;
            if (reserved_workers.compare_exchange_weak(current, current + slots, std::memory_order_relaxed)) {
                count = slots;
                break;
            }
        }
        try {
            aegis::JoltAdmissionScope admission;
            auto candidate = std::make_unique<aegis::PhysicsJobPool>(treePage, count);
            reserveJobPage(*candidate);
            if (!candidate->start()) {
                candidate.reset(); // Join the successful prefix before returning slots.
                release();
                return;
            }
            pool = std::move(candidate);
        } catch (...) {
            release();
        }
    }
};

// Jolt invokes these callbacks under body locks, potentially on solver workers.
// Copy values only. Never call back into the game or acquire the world mutex here.
struct ContactBuffer final : public ContactListener {
    struct Slot { BodyID id; uint64_t token = 0; bool sensor = false; };
    Slot previous[maximum_bodies];
    std::mutex mutex;
    const uint32_t capacity;
    std::unique_ptr<AegisContact[]> events;
    uint32_t count = 0, discarded = 0;
    uint64_t step = 0;

    explicit ContactBuffer(uint32_t limit) : capacity(limit), events(new AegisContact[limit]) {}

    void append(AegisContact event) {
        std::lock_guard guard(mutex);
        if (!event.a || !event.b || count == capacity) {
            if (discarded != UINT32_MAX) ++discarded;
            return;
        }
        event.step = step;
        events[count++] = event;
    }
    void report(const Body &a, const Body &b, const ContactManifold &m, uint32_t phase) {
        const auto p = m.mRelativeContactPointsOn1.empty() ? m.mBaseOffset : m.GetWorldSpaceContactPointOn1(0);
        const Vec3 n = m.mWorldSpaceNormal;
        const float speed = (a.GetPointVelocity(p) - b.GetPointVelocity(p)).Dot(n);
        if (!std::isfinite(speed) || !std::isfinite(m.mPenetrationDepth) ||
            !std::isfinite(p.GetX()) || !std::isfinite(p.GetY()) || !std::isfinite(p.GetZ()) ||
            !std::isfinite(n.GetX()) || !std::isfinite(n.GetY()) || !std::isfinite(n.GetZ())) {
            append({});
            return;
        }
        append({a.GetUserData(), b.GetUserData(), 0, m.mSubShapeID1.GetValue(), m.mSubShapeID2.GetValue(),
                phase, {float(p.GetX()), float(p.GetY()), float(p.GetZ())},
                {n.GetX(), n.GetY(), n.GetZ()}, std::max(0.0f, speed), m.mPenetrationDepth,
                a.IsSensor() || b.IsSensor()});
    }
    void OnContactAdded(const Body &a, const Body &b, const ContactManifold &m, ContactSettings &) override {
        report(a, b, m, 0);
    }
    void OnContactPersisted(const Body &a, const Body &b, const ContactManifold &m, ContactSettings &) override {
        report(a, b, m, 1);
    }
    void OnContactRemoved(const SubShapeIDPair &pair) override {
        const auto a = pair.GetBody1ID(), b = pair.GetBody2ID();
        // The body may already have been removed or its slot reused.
        if (a.GetIndex() >= maximum_bodies || b.GetIndex() >= maximum_bodies) { append({}); return; }
        const Slot &left = previous[a.GetIndex()], &right = previous[b.GetIndex()];
        if (left.id != a || right.id != b) { append({}); return; }
        append({left.token, right.token, 0, pair.GetSubShapeID1().GetValue(), pair.GetSubShapeID2().GetValue(),
                2, {}, {}, 0, 0, left.sensor || right.sensor});
    }
};

class CharacterHitCount final : public CollideShapeCollector {
public:
    uint32_t hits = 0;
    void AddHit(const CollideShapeResult &) override {
        if (++hits > character_hits) ForceEarlyOut();
    }
};

// The pinned GetContactsAtPosition overwrites its flag after each query.
// This callback runs once per query before that write, including when no
// other characters are present. Preserve any earlier overflow in the move.
class CharacterCollisions final : public CharacterVsCharacterCollisionSimple {
public:
    mutable bool earlierOverflow = false;
    void CollideCharacter(const CharacterVirtual *actor, RMat44Arg transform,
                          const CollideShapeSettings &settings, RVec3Arg offset,
                          CollideShapeCollector &collector) const override {
        earlierOverflow |= actor->GetMaxHitsExceeded();
        CharacterVsCharacterCollisionSimple::CollideCharacter(actor, transform, settings, offset, collector);
    }
};

// Mirror the pinned BroadPhaseQuadTree::Init and FixedSizeFreeList page rounding.
static constexpr size_t nodesPerPage = 256;
static constexpr size_t treePageBytes = nodesPerPage * QuadTree::Allocator::ObjectStorageSize;
static constexpr size_t treeNodes(size_t bodies) {
    const size_t leaves = (bodies + 1) / 2;
    return 2 * (leaves + (leaves + 2) / 3);
}
static_assert(treeNodes(maximum_bodies) <= 2 * nodesPerPage);

struct AegisPhysicsWorld {
    Layers layers;
    PairFilter pairs;
    BroadFilter filter;
    WorldScratch temporary;
    JobSystemSingleThreaded jobs{cMaxPhysicsJobs};
    std::unique_ptr<ContactBuffer> contacts;
    aegis::JoltTreePage treePage; // Outlive both the system and its joined workers.
    PhysicsSystem system;
    PhysicsWorkers workers{treePage};
    std::mutex mutex;
    std::unordered_map<uint64_t, Record> bodies;
    std::unordered_map<uint64_t, JointRecord> joints;
    std::unordered_map<uint64_t, uint32_t> chainMembership;
    // At most 16 owners. A reserved hash table would still allocate a node per insert.
    std::vector<std::pair<uint64_t, CharacterRecord>> characters;
    auto findCharacter(uint64_t token) {
        return std::find_if(characters.begin(), characters.end(),
            [token](const auto &entry) { return entry.first == token; });
    }
    CharacterCollisions characterCollisions;
    // One possible capsule hit per convex leaf or triangle, at most 256 * 4096.
    uint32_t collisionLeaves = 0;
    // Repeated single-body insertion can build a linear tree. Rebalance
    // before dense casts exhaust Jolt's 128-entry local traversal stack.
    uint32_t insertions = 0;
    static constexpr uint32_t rebuildInterval = 32;
    // Called with the new record present but its body still unpublished.
    void prepareRebuild(aegis::JoltPrepaidStorage &storage) const {
        if (insertions + 1 != rebuildInterval) return;
        size_t counts[2]{};
        for (const auto &entry : bodies) ++counts[entry.second.motion != 0];
        for (size_t n : counts) {
            if (n) storage.reserve(n * sizeof(BodyID));
            if (n > 1) storage.reserve(n * sizeof(Vec3));
        }
    }
    // Both callers have an assigned, unpublished ID and hold the world
    // exclusively. Layer preparation must be the last fallible operation.
    BodyInterface::AddState prepareBody(uint64_t token, BodyID &id, int motion, float mass,
                                        uint32_t leaves, aegis::JoltPrepaidStorage &storage) {
        auto &interface = system.GetBodyInterface();
        try {
            bodies.emplace(token, Record{id, motion, mass, leaves});
            prepareRebuild(storage);
            return interface.AddBodiesPrepare(&id, 1);
        } catch (...) {
            bodies.erase(token);
            interface.DestroyBody(id);
            throw;
        }
    }
    void publishBody(BodyID &id, BodyInterface::AddState prepared, EActivation activation,
                     aegis::JoltPrepaidStorage &storage) {
        aegis::JoltTreePage::Scope pageScope(treePage);
        system.GetBodyInterface().AddBodiesFinalize(&id, 1, prepared, activation);
        if (++insertions == rebuildInterval) {
            aegis::JoltPrepaidStorage::Scope scope(storage);
            system.OptimizeBroadPhase();
            insertions = 0;
        }
    }
    uint32_t maximum;
    uint32_t maximumCharacters;
    AegisPhysicsVector gravity;
    bool failed = false;

    AegisPhysicsWorld(uint32_t limit, uint32_t characterLimit, AegisPhysicsVector g)
        : treePage(treeNodes(limit) > nodesPerPage ? treePageBytes : 0),
          maximum(limit), maximumCharacters(characterLimit), gravity(g) {
        reserveJobPage(jobs);
        // QuadTree destruction assumes both layers already have valid roots.
        // Prepay their shared first page before Init constructs either layer.
        {
            aegis::JoltPrepaidStorage roots;
            roots.reserve(treePageBytes, JPH_CACHE_LINE_SIZE);
            aegis::JoltPrepaidStorage::Scope scope(roots);
            system.Init(limit, 0, 4096, maximum_contacts, layers, filter, pairs);
        }
        auto settings = system.GetPhysicsSettings();
        settings.mMaxInFlightBodyPairs = maximum_in_flight_pairs;
        system.SetPhysicsSettings(settings);
        system.SetGravity(Vec3(g.x, g.y, g.z));
        bodies.reserve(limit);
        characters.reserve(characterLimit);
        auto &colliders = characterCollisions.mCharacters;
        colliders.reserve(characterLimit);
        if (characterLimit && !colliders.data()) throw std::bad_alloc();
    }
    ~AegisPhysicsWorld() {
        system.SetContactListener(nullptr);
        for (auto &entry : joints) system.RemoveConstraint(entry.second.constraint);
        joints.clear();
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
    if (!aegis::registerJolt()) return nullptr;
    if (!reserve_world_slot()) {
        if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED;
        return nullptr;
    }
    try {
        aegis::JoltAdmissionScope admission;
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

// Jolt's float clamp can leave a vector a few representable values above its
// nominal length. Bound this rounding allowance; do not clamp saved velocities.
static float velocityAdmissionLimit(float limit) {
    for (int i = 0; i < 4; ++i) limit = std::nextafter(limit, std::numeric_limits<float>::infinity());
    return limit;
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
static std::atomic<uint64_t> next_body{1};
static std::atomic<uint64_t> next_character{1};
uint32_t aegis_physics_max_active_worlds(void) { return maximum_active_worlds; }
AegisPhysicsWorld *aegis_physics_create(uint32_t maximum, AegisPhysicsVector gravity, int32_t *out_result) {
    if (out_result) *out_result = AEGIS_PHYSICS_WORLD_CREATE_FAILED;
    if (maximum < 1 || maximum > maximum_bodies || !valid_vector(gravity, 1000)) return nullptr;
    return create_world(maximum, AEGIS_PHYSICS_MAX_CHARACTERS, gravity, out_result).release();
}
int aegis_physics_fund_reserve(AegisPhysicsWorld *world) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    return !world->failed && world->temporary.fundReserve();
}
void aegis_physics_scratch_limit(AegisPhysicsWorld *world, uint32_t bytes) {
    if (!world || !bytes) return;
    std::lock_guard guard(world->mutex);
    world->temporary.setLimit(bytes);
}
uint32_t aegis_physics_reserve_peak(AegisPhysicsWorld *world) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    return uint32_t(world->temporary.reservePeak);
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

template<class Cook>
static uint64_t add_shape(AegisPhysicsWorld *world, AegisPhysicsVector p,
                          AegisPhysicsQuaternion orientation, int dynamic, float mass,
                          float friction, float restitution, Cook cook, uint32_t leaves = 1,
                          Vec3 linear = Vec3::sZero(), Vec3 angular = Vec3::sZero(),
                          int32_t *out_capacity = nullptr) {
    if (!world || !valid_vector(p, 100000)
        || !valid_quaternion(orientation)
        || !std::isfinite(friction) || friction < 0 || friction > 1
        || !std::isfinite(restitution) || restitution < 0 || restitution > 1
        || (dynamic < 0 || dynamic > 3) || !std::isfinite(mass) || mass < .001f || mass > 100000) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed) return 0;
    auto capacityFailure = [out_capacity]() -> uint64_t {
        if (out_capacity) *out_capacity = 1;
        return 0;
    };
    if (world->bodies.size() >= world->maximum) return capacityFailure();
    uint64_t token = next_body.load(std::memory_order_relaxed);
    while (token != UINT64_MAX &&
           !next_body.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
    if (token == UINT64_MAX) return capacityFailure();
    auto &interface = world->system.GetBodyInterface();
    BodyID id;
    aegis::JoltPrepaidStorage rebuild;
    BodyInterface::AddState prepared;
    try {
        aegis::JoltAdmissionScope admission;
        auto result = cook();
        if (!result.IsValid()) return 0;
        if (dynamic == 1 && (!(result.Get()->GetInnerRadius() >= 0.01f)
            || !(result.Get()->GetVolume() > 0.000001f))) return 0;
        const Quat rotation = Quat(orientation.x, orientation.y, orientation.z, orientation.w).Normalized();
        BodyCreationSettings settings(result.Get(), RVec3(p.x, p.y, p.z), rotation,
            dynamic == 1 ? EMotionType::Dynamic : dynamic >= 2 ? EMotionType::Kinematic : EMotionType::Static, dynamic ? 1 : 0);
        const float maxLinear = settings.mMaxLinearVelocity, maxAngular = settings.mMaxAngularVelocity;
        if (linear.Length() > velocityAdmissionLimit(maxLinear) ||
            angular.Length() > velocityAdmissionLimit(maxAngular)) return 0;
        // Body creation asserts against its current maximum. Admit the exact
        // saved value, then restore the normal limits before publication.
        settings.mMaxLinearVelocity = std::max(maxLinear, linear.Length());
        settings.mMaxAngularVelocity = std::max(maxAngular, angular.Length());
        settings.mLinearVelocity = linear;
        settings.mAngularVelocity = angular;
        settings.mUserData = token;
        settings.mIsSensor = dynamic == 3;
        settings.mFriction = friction;
        settings.mRestitution = restitution;
        if (dynamic == 1) {
            settings.mOverrideMassProperties = EOverrideMassProperties::CalculateInertia;
            settings.mMassPropertiesOverride.mMass = mass;
            settings.mMotionQuality = EMotionQuality::LinearCast;
        }
        Body *body = interface.CreateBody(settings);
        if (!body) return capacityFailure();
        if (dynamic == 1) {
            body->GetMotionProperties()->SetMaxLinearVelocity(maxLinear);
            body->GetMotionProperties()->SetMaxAngularVelocity(maxAngular);
        }
        id = body->GetID();
        prepared = world->prepareBody(token, id, dynamic, mass, leaves, rebuild);
    } catch (const std::bad_alloc &) {
        return capacityFailure();
    }
    // From here on the broad phase may observe the body. Never classify a
    // failure after publication as a recoverable admission refusal.
    world->publishBody(id, prepared, dynamic ? EActivation::Activate : EActivation::DontActivate, rebuild);
    world->collisionLeaves += leaves;
    if (dynamic == 0) wake_neighbors(interface, id);
    return token;
}

// A hull containing the required 1 cm sphere spans at least 2 cm on every
// axis. Reject clearly thinner inputs before Jolt builds a planar edge ring.
// Pick a stable plane in linear time. This is only a necessary condition.
static bool hasHullDepth(const AegisPhysicsVector *points, uint32_t count) {
    const auto point = [points](uint32_t i) { return DVec3(points[i].x, points[i].y, points[i].z); };
    const DVec3 origin = point(0);
    DVec3 edge = DVec3::sZero(), normal = DVec3::sZero();
    for (uint32_t i = 1; i < count; ++i) {
        const DVec3 delta = point(i) - origin;
        if (delta.LengthSq() > edge.LengthSq()) edge = delta;
    }
    for (uint32_t i = 1; i < count; ++i) {
        const DVec3 candidate = edge.Cross(point(i) - origin);
        if (candidate.LengthSq() > normal.LengthSq()) normal = candidate;
    }
    if (normal.LengthSq() == 0) return false;
    normal = normal.Normalized();
    double low = 0, high = 0;
    for (uint32_t i = 1; i < count; ++i) {
        const double projection = normal.Dot(point(i) - origin);
        low = std::min(low, projection);
        high = std::max(high, projection);
    }
    return high - low >= 0.01;
}

uint64_t aegis_physics_add_geometry(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsQuaternion orientation, const AegisPhysicsVector *points, uint32_t count,
    const uint32_t *indices, uint32_t index_count, int dynamic, float mass,
    float friction, float restitution) {
    return aegis_physics_try_add_geometry(world, p, orientation, points, count, indices, index_count,
                                          dynamic, mass, friction, restitution, nullptr);
}
uint64_t aegis_physics_try_add_geometry(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsQuaternion orientation, const AegisPhysicsVector *points, uint32_t count,
    const uint32_t *indices, uint32_t index_count, int dynamic, float mass,
    float friction, float restitution, int32_t *out_capacity) {
    if (out_capacity) *out_capacity = 0;
    if (!world || !points || (dynamic != 0 && dynamic != 1)
        || count < (dynamic ? 4u : 3u) || count > (dynamic ? 128u : 2048u)) return 0;
    for (uint32_t i = 0; i < count; ++i)
        if (!valid_vector(points[i], 1000)) return 0;
    if (dynamic) {
        if (indices || index_count || !hasHullDepth(points, count)) return 0;
        auto cook = [&] {
            Array<Vec3> vertices;
            vertices.reserve(count);
            for (uint32_t i = 0; i < count; ++i)
                vertices.emplace_back(points[i].x, points[i].y, points[i].z);
            ConvexHullShapeSettings hull(vertices);
            aegis::JoltAdmissionScope deepCook(aegis::JoltAdmissionScope::Mode::forward);
            return hull.Create();
        };
        return add_shape(world, p, orientation, 1, mass, friction, restitution, cook, 1,
                         Vec3::sZero(), Vec3::sZero(), out_capacity);
    }
    if (!indices || index_count < 3 || index_count > 12288 || index_count % 3) return 0;
    // Validate caller topology before allocating native vertex/triangle lists
    // or reserving an admission. Use double products to avoid underflow in
    // tiny but finite Float-authored triangles. Jolt still validates its own
    // supported geometry after this exact-degeneracy preflight.
    for (uint32_t i = 0; i < index_count; i += 3) {
        const uint32_t a = indices[i], b = indices[i+1], c = indices[i+2];
        if (a >= count || b >= count || c >= count || a == b || b == c || a == c) return 0;
        const double ux = double(points[b].x) - points[a].x;
        const double uy = double(points[b].y) - points[a].y;
        const double uz = double(points[b].z) - points[a].z;
        const double vx = double(points[c].x) - points[a].x;
        const double vy = double(points[c].y) - points[a].y;
        const double vz = double(points[c].z) - points[a].z;
        if (uy * vz - uz * vy == 0 && uz * vx - ux * vz == 0 && ux * vy - uy * vx == 0)
            return 0;
    }
    auto cook = [&]() -> ShapeSettings::ShapeResult {
        VertexList vertices;
        vertices.reserve(count);
        for (uint32_t i = 0; i < count; ++i)
            vertices.emplace_back(points[i].x, points[i].y, points[i].z);
        IndexedTriangleList triangles;
        triangles.reserve(index_count / 3);
        for (uint32_t i = 0; i < index_count; i += 3) {
            uint32_t a = indices[i], b = indices[i+1], c = indices[i+2];
            triangles.emplace_back(a, b, c, 0);
        }
        aegis::JoltAdmissionScope deepCook(aegis::JoltAdmissionScope::Mode::forward);
        MeshShapeSettings mesh(std::move(vertices), std::move(triangles));
        // Never silently cook a partial collider if Jolt removed malformed faces.
        if (mesh.mIndexedTriangles.size() != index_count / 3) return {};
        return mesh.Create();
    };
    return add_shape(world, p, orientation, 0, 1, friction, restitution, cook, index_count / 3,
                     Vec3::sZero(), Vec3::sZero(), out_capacity);
}
static bool valid_box(AegisPhysicsVector extent) {
    return valid_vector(extent, 1000) && extent.x >= .05f && extent.y >= .05f && extent.z >= .05f;
}
static bool valid_radius(float radius) {
    return std::isfinite(radius) && radius >= .05f && radius <= 1000;
}
uint64_t aegis_physics_add_box_with_surface(AegisPhysicsWorld *world, AegisPhysicsVector p,
                               AegisPhysicsVector extent, AegisPhysicsQuaternion orientation,
                               int dynamic, float mass, float friction, float restitution) {
    if (!valid_box(extent)) return 0;
    BoxShapeSettings box(Vec3(extent.x, extent.y, extent.z));
    return add_shape(world, p, orientation, dynamic, mass, friction, restitution, [&] { return box.Create(); });
}
int aegis_physics_valid_motion(AegisPhysicsVector p, AegisPhysicsQuaternion orientation,
    AegisPhysicsVector linear, AegisPhysicsVector angular) {
    // Match the limits used by add_shape and Jolt's default dynamic bodies.
    // Rounding the angular limit down rejects a velocity Jolt can produce.
    const BodyCreationSettings settings;
    const float maxLinear = settings.mMaxLinearVelocity;
    const float maxAngular = settings.mMaxAngularVelocity;
    const float linearLimit = velocityAdmissionLimit(maxLinear), angularLimit = velocityAdmissionLimit(maxAngular);
    return valid_vector(p, 100000) && valid_quaternion(orientation) &&
        valid_vector(linear, linearLimit) && Vec3(linear.x, linear.y, linear.z).Length() <= linearLimit &&
        valid_vector(angular, angularLimit) && Vec3(angular.x, angular.y, angular.z).Length() <= angularLimit;
}
uint64_t aegis_physics_add_moving_box(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsVector extent, AegisPhysicsQuaternion orientation, float mass, float friction,
    float restitution, AegisPhysicsVector linear, AegisPhysicsVector angular) {
    if (!valid_box(extent) || !aegis_physics_valid_motion(p, orientation, linear, angular)) return 0;
    BoxShapeSettings box(Vec3(extent.x, extent.y, extent.z));
    return add_shape(world, p, orientation, 1, mass, friction, restitution, [&] { return box.Create(); }, 1,
                     Vec3(linear.x, linear.y, linear.z), Vec3(angular.x, angular.y, angular.z));
}
int aegis_physics_velocities(AegisPhysicsWorld *world, uint64_t value, AegisPhysicsVector *linear,
    AegisPhysicsVector *angular) {
    if (!world || !linear || !angular) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || world->failed) return 0;
    Vec3 v, w;
    world->system.GetBodyInterface().GetLinearAndAngularVelocity(it->second.native, v, w);
    *linear = {v.GetX(), v.GetY(), v.GetZ()};
    *angular = {w.GetX(), w.GetY(), w.GetZ()};
    return 1;
}
uint64_t aegis_physics_add_sphere(AegisPhysicsWorld *world, AegisPhysicsVector p, float radius,
                                  int dynamic, float mass, float friction, float restitution) {
    if (!valid_radius(radius)) return 0;
    SphereShapeSettings sphere(radius);
    return add_shape(world, p, {0, 0, 0, 1}, dynamic, mass, friction, restitution, [&] { return sphere.Create(); });
}
uint64_t aegis_physics_add_compound(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsQuaternion rotation, const AegisCompoundPart *parts, uint32_t count,
    int motion, float mass, float friction, float restitution) {
    if (!world || !parts || count < 2 || count > AEGIS_PHYSICS_MAX_COMPOUND_PARTS) return 0;
    for (uint32_t i = 0; i < count; ++i) {
        const auto &part = parts[i];
        if (!valid_vector(part.offset, 1000) || !valid_quaternion(part.rotation)) return 0;
        if (part.kind == AEGIS_PART_BOX) {
            if (!valid_box(part.half_extent)) return 0;
        } else if (part.kind != AEGIS_PART_SPHERE || !valid_radius(part.radius)) return 0;
    }
    auto cook = [&] {
        // StaticCompound fixes the children relative to one another. The body
        // itself can move. Jolt retains the child settings until cooking.
        StaticCompoundShapeSettings compound;
        for (uint32_t i = 0; i < count; ++i) {
            const auto &part = parts[i];
            Ref<ShapeSettings> child;
            if (part.kind == AEGIS_PART_BOX) {
                const auto h = part.half_extent;
                child = new BoxShapeSettings(Vec3(h.x, h.y, h.z));
            } else {
                child = new SphereShapeSettings(part.radius);
            }
            const auto t = part.offset;
            const auto q = part.rotation;
            compound.AddShape(Vec3(t.x, t.y, t.z), Quat(q.x, q.y, q.z, q.w).Normalized(), child.GetPtr());
        }
        aegis::JoltAdmissionScope deepCook(aegis::JoltAdmissionScope::Mode::forward);
        return compound.Create();
    };
    return add_shape(world, p, rotation, motion, mass, friction, restitution, cook, count);
}
int aegis_physics_remove(AegisPhysicsWorld *world, uint64_t value) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(value);
    if (it == world->bodies.end() || world->failed) return 0;
    auto &interface = world->system.GetBodyInterface();
    if (world->chainMembership.count(value)) return 0;
    for (const auto &entry : world->joints)
        if (entry.second.bodyA == value || entry.second.bodyB == value) return 0;
    if (it->second.motion == 0) wake_neighbors(interface, it->second.native);
    interface.RemoveBody(it->second.native);
    interface.DestroyBody(it->second.native);
    world->collisionLeaves -= it->second.leaves;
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
static bool valid_impulse_group(AegisPhysicsWorld *world, const Record &record,
    const AegisPhysicsVector *impulses, const AegisPhysicsVector *points, uint32_t count) {
    auto &interface = world->system.GetBodyInterface();
    auto id = record.native;
    auto linear = interface.GetLinearVelocity(id);
    auto angular = interface.GetAngularVelocity(id);
    const auto center = interface.GetCenterOfMassPosition(id);
    const auto inverse = interface.GetInverseInertia(id);
    double x = linear.GetX(), y = linear.GetY(), z = linear.GetZ();
    for (uint32_t i = 0; i < count; ++i) {
        const auto &impulse = impulses[i];
        const auto &point = points[i];
        x += double(impulse.x) / record.mass;
        y += double(impulse.y) / record.mass;
        z += double(impulse.z) / record.mass;
        Vec3 kick(impulse.x, impulse.y, impulse.z);
        Vec3 lever(RVec3(point.x, point.y, point.z) - center);
        angular += inverse.Multiply3x3(lever.Cross(kick));
        double ax = angular.GetX(), ay = angular.GetY(), az = angular.GetZ();
        if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z)
            || x*x + y*y + z*z > 250000.0
            || !std::isfinite(ax) || !std::isfinite(ay) || !std::isfinite(az)
            || ax*ax + ay*ay + az*az > 250000.0) return 0;
    }
    return true;
}

int aegis_physics_impulse_groups(AegisPhysicsWorld *world, const AegisPhysicsImpulseGroup *groups,
    uint32_t group_count, const AegisPhysicsVector *impulses, const AegisPhysicsVector *points, uint32_t count) {
    if (!world || !groups || !group_count || group_count > AEGIS_PHYSICS_MAX_VEHICLE_BATCH ||
        count > group_count * 4 || (count && (!impulses || !points))) return 0;
    for (uint32_t i = 0; i < count; ++i)
        if (!valid_vector(impulses[i], 100000) || !valid_vector(points[i], 100000)) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed) return 0;
    BodyID ids[AEGIS_PHYSICS_MAX_VEHICLE_BATCH];
    uint32_t offset = 0;
    for (uint32_t i = 0; i < group_count; ++i) {
        const auto &group = groups[i];
        if (group.count > 4 || group.count > count - offset) return 0;
        auto it = world->bodies.find(group.body);
        if (it == world->bodies.end() || it->second.motion != 1) return 0;
        ids[i] = it->second.native;
        for (uint32_t j = 0; j < i; ++j) if (ids[j] == ids[i]) return 0;
        if (group.count && !valid_impulse_group(world, it->second, impulses + offset, points + offset,
                                                 group.count)) return 0;
        offset += group.count;
    }
    if (offset != count) return 0;

    // Each body occurs once. No impulses are published until all groups pass.
    auto &interface = world->system.GetBodyInterface();
    offset = 0;
    for (uint32_t i = 0; i < group_count; ++i) {
        for (uint32_t j = 0; j < groups[i].count; ++j, ++offset) {
            const auto &kick = impulses[offset];
            const auto &point = points[offset];
            interface.AddImpulse(ids[i], Vec3(kick.x, kick.y, kick.z), RVec3(point.x, point.y, point.z));
        }
    }
    return 1;
}

int aegis_physics_impulses_at(AegisPhysicsWorld *world, uint64_t value,
    const AegisPhysicsVector *impulses, const AegisPhysicsVector *points, uint32_t count) {
    const AegisPhysicsImpulseGroup group{value, count};
    return count && aegis_physics_impulse_groups(world, &group, 1, impulses, points, count);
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
int aegis_physics_start_contacts(AegisPhysicsWorld *world, uint32_t capacity) {
    if (!world || !capacity || capacity > 4096) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed || world->contacts) return 0;
    try {
        world->contacts = std::make_unique<ContactBuffer>(capacity);
        world->system.SetContactListener(world->contacts.get());
        for (const auto &entry : world->bodies) {
            const auto &body = entry.second;
            world->contacts->previous[body.native.GetIndex()] = {body.native, entry.first, body.motion == 3};
        }
        return 1;
    } catch (const std::bad_alloc &) { return 0; }
}

uint32_t aegis_physics_drain_contacts(AegisPhysicsWorld *world, AegisContact *events,
                                      uint32_t capacity, uint32_t *discarded) {
    if (!world || !events || !discarded) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed || !world->contacts) return 0;
    auto &buffer = *world->contacts;
    const uint32_t count = buffer.discarded || capacity < buffer.count ? 0 : buffer.count;
    *discarded = uint32_t(std::min<uint64_t>(UINT32_MAX, uint64_t(buffer.discarded) + buffer.count - count));
    if (count) {
        std::copy_n(buffer.events.get(), count, events);
        auto key = [](const AegisContact &e) {
            return std::tie(e.step, e.a, e.b, e.subA, e.subB, e.phase, e.point.x, e.point.y, e.point.z,
                            e.normal.x, e.normal.y, e.normal.z, e.closingSpeed, e.penetration);
        };
        std::sort(events, events + count, [&](const auto &a, const auto &b) { return key(a) < key(b); });
    }
    buffer.count = buffer.discarded = 0;
    return count;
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
static uint32_t stepRigid(AegisPhysicsWorld *world, float seconds, uint32_t worker_limit,
                          uint32_t threshold, uint32_t *workers_used, bool measured,
                          size_t auditBound = rigidStepScratchBound()) {
    if (!workers_used || !threshold || !world || !std::isfinite(seconds) || seconds <= 0 || seconds > .05f) return UINT32_MAX;
    std::lock_guard guard(world->mutex);
    if (world->failed || !world->temporary.beginOperation()) return UINT32_MAX;
    JobSystem *jobs = &world->jobs;
    *workers_used = 0;
    const bool busy = world->system.GetNumActiveBodies(EBodyType::RigidBody) >= threshold;
    if (measured) world->workers.reconcileMeasured(busy ? worker_limit : 0);
    else world->workers.reconcile(worker_limit, busy);
    if (busy && world->workers.pool && (measured ? worker_limit == world->workers.count
                                                : worker_limit >= world->workers.count)) {
        jobs = world->workers.pool.get();
        *workers_used = world->workers.count;
    }
    if (world->contacts) ++world->contacts->step;
    uint32_t result;
    {
        aegis::JoltTreePage::Scope pageScope(world->treePage);
        aegis::JoltUpdateReserve reserve;
        result = uint32_t(world->system.Update(seconds, collision_steps, &world->temporary, jobs));
    }
    // The solver may already have changed bodies. Never publish a tick that
    // exceeded the audited grant, even when the funded arena let it drain.
    if (!world->temporary.completedWithin(auditBound)) result = UINT32_MAX;
    if (world->contacts) {
        auto &buffer = *world->contacts;
        for (const auto &entry : world->bodies) {
            const auto &body = entry.second;
            buffer.previous[body.native.GetIndex()] = {body.native, entry.first, body.motion == 3};
        }
        if (result != 0) buffer.count = 0;
    }
    if (result != 0) world->failed = true;
    return result;
}

uint32_t aegis_physics_step_adaptive(AegisPhysicsWorld *world, float seconds,
    uint32_t worker_limit, uint32_t threshold, uint32_t *workers_used) {
    return stepRigid(world, seconds, worker_limit, threshold, workers_used, false);
}
uint32_t aegis_physics_step_measured(AegisPhysicsWorld *world, float seconds,
    uint32_t worker_limit, uint32_t threshold, uint32_t *workers_used) {
    if (worker_limit > maximum_workers) return UINT32_MAX;
    return stepRigid(world, seconds, worker_limit, threshold, workers_used, true);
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

    try {
        aegis::JoltAdmissionScope admission;
        CapsuleShapeSettings capsule(cylinder_half_height, radius);
        auto shapeResult = capsule.Create();
        if (shapeResult.HasError()) return 0;
        CharacterVirtualSettings settings;
        settings.mShape = shapeResult.Get();
        settings.mShapeOffset = Vec3(0, cylinder_half_height + radius, 0);
        settings.mMaxSlopeAngle = DegreesToRadians(max_slope_degrees);
        settings.mMaxCollisionIterations = 5;
        settings.mMaxConstraintIterations = character_constraint_iterations;
        settings.mMaxNumHits = character_hits;
        settings.mPredictiveContactDistance = predictive_distance;
        Ref<CharacterVirtual> character = new CharacterVirtual(&settings,
            RVec3(feet.x, feet.y, feet.z), Quat::sIdentity(), token, &world->system);
        if (!character) return 0;
        // Pinned Jolt exposes only a const view of this non-const member.
        // We own the unpublished object exclusively here. MoveShape assigns
        // contacts after applying impulses, too late for allocation refusal.
        auto &contacts = const_cast<CharacterVirtual::ContactList &>(character->GetActiveContacts());
        contacts.reserve(active_contact_capacity);
        if (!contacts.data() || contacts.capacity() < active_contact_capacity) return 0;
        character->SetCharacterVsCharacterCollision(&world->characterCollisions);
        // Both lists have capacity from world creation. Publish the non-owning
        // collision pointer only after the world's strong reference is installed.
        world->characters.emplace_back(token, CharacterRecord{character, step_height, std::max(0.08f, step_height)});
    } catch (const std::bad_alloc &) {
        return 0;
    }
    world->characterCollisions.Add(world->characters.back().second.native.GetPtr());
    return token;
}

int aegis_physics_character_floor_snap(AegisPhysicsWorld *world, uint64_t value, float distance) {
    if (!world || !std::isfinite(distance) || distance < 0 || distance > 0.8f) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->findCharacter(value);
    if (world->failed || it == world->characters.end()) return 0;
    it->second.floorSnap = distance;
    return 1;
}

int aegis_physics_move_character(AegisPhysicsWorld *world, uint64_t value,
                                 AegisPhysicsVector horizontal_velocity, float heading_radians,
                                 float jump_speed, float seconds) {
    return aegis_physics_try_move_character(world, value, horizontal_velocity, heading_radians,
                                           jump_speed, seconds) == AEGIS_CHARACTER_MOVE_OK;
}
static int move_character_locked(AegisPhysicsWorld *world, uint64_t value,
                                 AegisPhysicsVector horizontal_velocity, float heading_radians,
                                 float jump_speed, float seconds, bool check_only,
                                 size_t auditBound = characterMoveScratchBound()) {
    if (!world || !valid_vector(horizontal_velocity, 100.0f)
        || std::abs(horizontal_velocity.y) > 1.0e-4f || !std::isfinite(heading_radians)
        || std::abs(heading_radians) > 100000.0f || !std::isfinite(jump_speed)
        || jump_speed < 0.0f || jump_speed > 20.0f || !std::isfinite(seconds)
        || seconds <= 0.0f || seconds > 0.05f) return 0;
    auto it = world->findCharacter(value);
    if (world->failed) return AEGIS_CHARACTER_MOVE_WORLD_FAILED;
    if (it == world->characters.end() || !world->temporary.beginOperation()) return AEGIS_CHARACTER_MOVE_INVALID;
    CharacterVirtual &character = *it->second.native;
    auto broadPhase = world->system.GetDefaultBroadPhaseLayerFilter(1);
    auto objectLayer = world->system.GetDefaultLayerFilter(1);
    BodyFilter bodyFilter;
    ShapeFilter shapeFilter;
    const auto heading = Quat::sRotation(Vec3::sAxisY(), heading_radians);
    if (world->collisionLeaves + world->characters.size() - 1 > character_hits) {
        // Count raw local hits before changing ground velocity or transferring
        // impulses. Stop at the first excess hit, before order-dependent reduction.
        CharacterHitCount count;
        character.CheckCollision(character.GetPosition(), heading, Vec3::sZero(), predictive_distance,
                                 character.GetShape(), character.GetPosition(), count,
                                 broadPhase, objectLayer, bodyFilter, shapeFilter);
        if (count.hits > character_hits) return AEGIS_CHARACTER_MOVE_CONTACT_LIMIT;
    }
    if (check_only) return AEGIS_CHARACTER_MOVE_OK;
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
    if (!valid_vector({velocity.GetX(), velocity.GetY(), velocity.GetZ()}, 200.0f))
        return AEGIS_CHARACTER_MOVE_VELOCITY_LIMIT;
    character.SetLinearVelocity(velocity);
    character.SetRotation(heading);

    CharacterVirtual::ExtendedUpdateSettings update;
    update.mStickToFloorStepDown = Vec3(0, -it->second.floorSnap, 0);
    update.mWalkStairsStepUp = Vec3(0, it->second.stepHeight, 0);
    update.mWalkStairsStepDownExtra = Vec3(0, -it->second.stepHeight, 0);
    character.ExtendedUpdate(seconds, Vec3(world->gravity.x, world->gravity.y, world->gravity.z),
                             update, broadPhase, objectLayer, bodyFilter, shapeFilter, world->temporary);
    if (!world->temporary.completedWithin(auditBound)
        || world->characterCollisions.earlierOverflow || character.GetMaxHitsExceeded()) {
        // Later probes can already have applied impulses. Never retry in place.
        if (world->contacts) world->contacts->count = 0;
        world->failed = true;
        return AEGIS_CHARACTER_MOVE_WORLD_FAILED;
    }
    return AEGIS_CHARACTER_MOVE_OK;
}

int aegis_physics_try_move_character(AegisPhysicsWorld *world, uint64_t value,
                                     AegisPhysicsVector horizontal_velocity, float heading_radians,
                                     float jump_speed, float seconds) {
    if (!world) return AEGIS_CHARACTER_MOVE_INVALID;
    std::lock_guard guard(world->mutex);
    const int result = move_character_locked(world, value, horizontal_velocity, heading_radians, jump_speed, seconds, false);
    // Preserve the original C status for callers of the single-move API.
    return result == AEGIS_CHARACTER_MOVE_VELOCITY_LIMIT ? AEGIS_CHARACTER_MOVE_INVALID : result;
}

int aegis_physics_try_move_characters(AegisPhysicsWorld *world, const AegisCharacterMove *moves,
                                      uint32_t count, float seconds) {
    return aegis_physics_try_move_characters_with_order(world, moves, nullptr, count, seconds);
}

int aegis_physics_try_move_characters_with_order(AegisPhysicsWorld *world, const AegisCharacterMove *moves,
    const uint64_t *creation_keys, uint32_t count, float seconds) {
    if (!world || !moves || !count || count > AEGIS_PHYSICS_MAX_CHARACTERS) return AEGIS_CHARACTER_MOVE_INVALID;
    uint32_t order[AEGIS_PHYSICS_MAX_CHARACTERS];
    auto key = [&](uint32_t i) { return creation_keys ? creation_keys[i] : moves[i].character; };
    for (uint32_t i = 0; i < count; ++i) {
        order[i] = i;
        for (uint32_t j = 0; j < i; ++j)
            if (moves[i].character == moves[j].character || key(i) == key(j)) return AEGIS_CHARACTER_MOVE_INVALID;
    }
    std::sort(order, order + count, [&](uint32_t a, uint32_t b) { return key(a) < key(b); });
    std::lock_guard guard(world->mutex);
    auto apply = [&](const AegisCharacterMove &move, bool check_only) {
        return move_character_locked(world, move.character, move.horizontal_velocity, move.heading_radians,
                                     move.jump_speed, seconds, check_only);
    };
    for (uint32_t i = 0; i < count; ++i) {
        const int result = apply(moves[order[i]], true);
        if (result != AEGIS_CHARACTER_MOVE_OK) return result;
    }
    for (uint32_t i = 0; i < count; ++i) {
        // Earlier capsules can enter later queries. Recheck each starting
        // pose and never return a retryable refusal after an applied move.
        const int result = apply(moves[order[i]], false);
        if (result != AEGIS_CHARACTER_MOVE_OK) {
            if (!i) return result;
            world->failed = true;
            return AEGIS_CHARACTER_MOVE_WORLD_FAILED;
        }
    }
    return AEGIS_CHARACTER_MOVE_OK;
}

int aegis_physics_character_state(AegisPhysicsWorld *world, uint64_t value,
                                  AegisPhysicsCharacterState *out) {
    if (!world || !out) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->findCharacter(value);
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
    auto it = world->findCharacter(value);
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
    if (!world || count > maximum_bodies || (count && (!old_ids || !new_ids))) return nullptr;
    try {
        std::lock_guard guard(world->mutex);
        if (world->failed || count != world->bodies.size() || !world->characters.empty() || !world->joints.empty() || !world->chainMembership.empty()) return nullptr;
        // Ensure every ID appears exactly once before constructing anything.
        bool seen[maximum_bodies]{};
        for (uint32_t i = 0; i < count; ++i) {
            const auto it = world->bodies.find(old_ids[i]);
            if (it == world->bodies.end()) return nullptr;
            const auto slot = it->second.native.GetIndex();
            if (slot >= maximum_bodies || seen[slot]) return nullptr;
            seen[slot] = true;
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
        uint64_t pending[maximum_bodies];
        for (uint32_t i = 0; i < count; ++i) {
            auto &record = world->bodies.at(old_ids[i]);
            BodyLockRead source(world->system.GetBodyLockInterface(), record.native);
            if (!source.Succeeded()) return nullptr;
            auto settings = source.GetBody().GetBodyCreationSettings();
            uint64_t token = next_body.load(std::memory_order_relaxed);
            while (token != UINT64_MAX &&
                   !next_body.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
            if (token == UINT64_MAX) return nullptr;
            settings.mUserData = token;
            aegis::JoltPrepaidStorage rebuild;
            BodyID id;
            BodyInterface::AddState prepared;
            {
                aegis::JoltAdmissionScope admission;
                Body *created = destination.CreateBodyWithID(record.native, settings);
                if (!created) return nullptr;
                id = created->GetID();
                prepared = copy->prepareBody(token, id, record.motion, record.mass, record.leaves, rebuild);
            }
            copy->publishBody(id, prepared, EActivation::DontActivate, rebuild);
            copy->collisionLeaves += record.leaves;
            pending[i] = token;
        }
        if (!copy->system.RestoreState(recorder) || recorder.IsFailed()) return nullptr;
        if (count) std::copy_n(pending, count, new_ids);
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

class SolidFilter final : public BodyFilter {
    BodyID ignored;
public:
    explicit SolidFilter(BodyID excluded = BodyID()) : ignored(excluded) {}
    bool ShouldCollide(const BodyID &id) const override { return id != ignored; }
    bool ShouldCollideLocked(const Body &body) const override { return !body.IsSensor(); }
};

// Both directions use the same segment, testing both triangle windings.
// Only the interior and corridor may overlap the parked chassis.
int aegis_physics_seat_path_clear(AegisPhysicsWorld *world, uint64_t chassis,
    AegisPhysicsVector outside, AegisPhysicsVector inside, float radius, float halfHeight) {
    if (!world || !valid_vector(outside, 100000) || !valid_vector(inside, 100000)
        || !(radius >= 0.15f && radius <= 0.8f) || !(halfHeight >= 0.1f && halfHeight <= 1.2f)) return -1;
    const Vec3 delta(inside.x - outside.x, inside.y - outside.y, inside.z - outside.z);
    if (delta.LengthSq() < 1.0e-8f || delta.LengthSq() > 64) return -1;
    std::lock_guard guard(world->mutex);
    auto it = world->bodies.find(chassis);
    if (world->failed || it == world->bodies.end()) return -1;
    CapsuleShape shape(halfHeight, radius);
    shape.SetEmbedded();
    // Match CharacterVirtual's upward padding. Keep the unpadded feet clear too.
    const RVec3 start(outside.x, outside.y + radius + halfHeight, outside.z);
    const auto &query = world->system.GetNarrowPhaseQuery();
    SolidFilter corridor(it->second.native);
    auto blocked = [&](RVec3 center, const SolidFilter &filter) {
        ClosestHitCollisionCollector<CollideShapeCollector> hit;
        CollideShapeSettings settings;
        settings.mBackFaceMode = EBackFaceMode::CollideWithBackFaces;
        query.CollideShape(&shape, Vec3::sOne(), RMat44::sTranslation(center), settings,
                           RVec3::sZero(), hit, BroadPhaseLayerFilter(), ObjectLayerFilter(), filter);
        return hit.HadHit() && hit.mHit.mPenetrationDepth > 0.0001f;
    };
    const RVec3 padded = start + Vec3(0, 0.02f, 0);
    if (blocked(start, SolidFilter()) || blocked(padded, SolidFilter()) || blocked(padded + delta, corridor)) return 0;
    RShapeCast cast(&shape, Vec3::sOne(), RMat44::sTranslation(padded), delta);
    ShapeCastSettings settings;
    settings.SetBackFaceMode(EBackFaceMode::CollideWithBackFaces);
    AnyHitCollisionCollector<CastShapeCollector> hit;
    query.CastShape(cast, settings, RVec3::sZero(), hit, BroadPhaseLayerFilter(), ObjectLayerFilter(), corridor);
    return !hit.HadHit();
}

int aegis_physics_capsule_clear(AegisPhysicsWorld *world, AegisPhysicsVector feet,
                                float radius, float halfHeight) {
    if (!world || !valid_vector(feet, 100000) || !(radius >= 0.15f && radius <= 0.8f)
        || !(halfHeight >= 0.1f && halfHeight <= 1.2f)) return -1;
    std::lock_guard guard(world->mutex);
    if (world->failed) return -1;
    CapsuleShape shape(halfHeight, radius);
    shape.SetEmbedded();
    ClosestHitCollisionCollector<CollideShapeCollector> collector;
    RVec3 center(feet.x, feet.y + radius + halfHeight, feet.z);
    world->system.GetNarrowPhaseQuery().CollideShape(&shape, Vec3::sOne(),
        RMat44::sTranslation(center), CollideShapeSettings(), RVec3::sZero(), collector,
        BroadPhaseLayerFilter(), ObjectLayerFilter(), SolidFilter());
    return !collector.HadHit() || collector.mHit.mPenetrationDepth <= 0.0001f;
}

class RayMotionFilter final : public BodyFilter, public BroadPhaseLayerFilter {
public:
    explicit RayMotionFilter(uint32_t selected, BodyID excluded = BodyID()) : mask(selected), excluded(excluded) {}
    bool ShouldCollide(BroadPhaseLayer layer) const override {
        return (mask & (layer == BroadPhaseLayer(0) ? 1u : 14u)) != 0;
    }
    bool ShouldCollideLocked(const Body &body) const override {
        uint32_t bit = body.IsSensor() ? 8 : body.IsDynamic() ? 2 : body.IsKinematic() ? 4 : 1;
        return (mask & bit) != 0;
    }
    bool ShouldCollide(const BodyID &body) const override { return body != excluded; }
private:
    uint32_t mask;
    BodyID excluded;
};

int aegis_physics_cast_ray(AegisPhysicsWorld *world, AegisPhysicsVector start,
                           AegisPhysicsVector displacement, uint32_t mask, AegisPhysicsHit *out) {
    return aegis_physics_cast_ray_excluding(world, start, displacement, mask, 0, out);
}

int aegis_physics_cast_ray_excluding(AegisPhysicsWorld *world, AegisPhysicsVector start,
                           AegisPhysicsVector displacement, uint32_t mask, uint64_t excluded, AegisPhysicsHit *out) {
    if (!world || !out || !valid_vector(start, 100000) || !valid_vector(displacement, 1000)
        || mask == 0 || (mask & ~15u) != 0) return 0;
    Vec3 delta(displacement.x, displacement.y, displacement.z);
    if (delta.LengthSq() < 1.0e-12f) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed) return 0;
    BodyID excludedID;
    if (excluded) {
        auto it = world->bodies.find(excluded);
        if (it == world->bodies.end()) return 0;
        excludedID = it->second.native;
    }
    *out = {0, 1, {0, 0, 0}};
    RRayCast ray(RVec3(start.x, start.y, start.z), delta);
    RayCastResult hit;
    RayMotionFilter filter(mask, excludedID);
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


// Connect two dynamic bodies through a world-space swing/twist frame.
uint64_t aegis_physics_add_joint(AegisPhysicsWorld *world, uint64_t a, uint64_t b,
    AegisPhysicsVector point, AegisPhysicsVector twist, AegisPhysicsVector plane,
    float swing, float twistMin, float twistMax) {
    return aegis_physics_try_add_joint(world, a, b, point, twist, plane, swing, twistMin, twistMax, nullptr);
}

uint64_t aegis_physics_try_add_joint(AegisPhysicsWorld *world, uint64_t a, uint64_t b,
    AegisPhysicsVector point, AegisPhysicsVector twist, AegisPhysicsVector plane,
    float swing, float twistMin, float twistMax, int32_t *out_capacity) {
    if (out_capacity) *out_capacity = 0;
    if (!world || !valid_vector(point, 100000) || !valid_vector(twist, 1) || !valid_vector(plane, 1)
        || !std::isfinite(swing) || swing < 0 || swing > JPH_PI
        || !std::isfinite(twistMin) || !std::isfinite(twistMax)
        || twistMin < -JPH_PI || twistMax > JPH_PI || twistMin > twistMax || a == b) return 0;
    Vec3 axis(twist.x, twist.y, twist.z), other(plane.x, plane.y, plane.z);
    if (std::abs(axis.LengthSq() - 1) > 0.001f || std::abs(other.LengthSq() - 1) > 0.001f
        || std::abs(axis.Dot(other)) > 0.001f) return 0;
    std::lock_guard guard(world->mutex);
    auto left = world->bodies.find(a), right = world->bodies.find(b);
    if (world->failed || left == world->bodies.end()
        || right == world->bodies.end() || left->second.motion != 1 || right->second.motion != 1) return 0;
    const auto refuse = [out_capacity]() -> uint64_t {
        if (out_capacity) *out_capacity = 1;
        return 0;
    };
    if (world->joints.size() >= maximum_joints) return refuse();
    BodyID ids[] = {left->second.native, right->second.native};
    BodyLockMultiWrite bodyLock(world->system.GetBodyLockInterface(), ids, 2);
    Body *bodyA = bodyLock.GetBody(0), *bodyB = bodyLock.GetBody(1);
    if (!bodyA || !bodyB) return 0;
    RVec3 anchor(point.x, point.y, point.z);
    if ((anchor - bodyA->GetCenterOfMassPosition()).LengthSq() > 10000
        || (anchor - bodyB->GetCenterOfMassPosition()).LengthSq() > 10000) return 0;
    SwingTwistConstraintSettings settings;
    settings.mPosition1 = settings.mPosition2 = anchor;
    settings.mTwistAxis1 = settings.mTwistAxis2 = axis;
    settings.mPlaneAxis1 = settings.mPlaneAxis2 = other;
    settings.mNormalHalfConeAngle = settings.mPlaneHalfConeAngle = swing;
    settings.mTwistMinAngle = twistMin;
    settings.mTwistMaxAngle = twistMax;
    uint64_t token = 0;
    bool registered = false;
    try {
        // The pinned constraint manager reserves its list before assigning the
        // constraint index. Both allocations can still unwind before publication.
        aegis::JoltAdmissionScope admission;
        Ref<TwoBodyConstraint> joint = settings.Create(*bodyA, *bodyB);
        if (!joint) return 0;
        token = next_joint.load(std::memory_order_relaxed);
        while (token != UINT64_MAX &&
               !next_joint.compare_exchange_weak(token, token + 1, std::memory_order_relaxed)) {}
        if (token == UINT64_MAX) return refuse();
        world->joints.emplace(token, JointRecord{joint, a, b});
        registered = true;
        bodyLock.ReleaseLocks();
        world->system.AddConstraint(joint);
        return token;
    } catch (const std::bad_alloc &) {
        if (registered) world->joints.erase(token);
        return refuse();
    }
}

int aegis_physics_remove_joint(AegisPhysicsWorld *world, uint64_t joint) {
    if (!world) return 0;
    std::lock_guard guard(world->mutex);
    auto it = world->joints.find(joint);
    if (world->failed || it == world->joints.end()) return 0;
    world->system.RemoveConstraint(it->second.constraint);
    world->joints.erase(it);
    return 1;
}

#include <Jolt/Physics/Collision/GroupFilterTable.h>

// One subgroup suppresses all self-collisions for the authored chain.
static std::atomic<uint32_t> next_chain{1};

uint32_t aegis_physics_make_chain(AegisPhysicsWorld *world, const uint64_t *tokens, uint32_t count) {
    return aegis_physics_try_make_chain(world, tokens, count, nullptr);
}

// The pinned BodyManager sets an invalid flag before appending to its reset list.
// A refused append cannot be retried safely. Stop before publishing any group changes.
static bool invalidateChainContacts(AegisPhysicsWorld *world, uint32_t group) {
    try {
        aegis::JoltAdmissionScope admission;
        auto &interface = world->system.GetBodyInterface();
        for (const auto &entry : world->chainMembership)
            if (entry.second == group)
                interface.InvalidateContactCache(world->bodies.at(entry.first).native);
        return true;
    } catch (const std::bad_alloc &) {
        world->failed = true;
        return false;
    }
}

uint32_t aegis_physics_try_make_chain(AegisPhysicsWorld *world, const uint64_t *tokens, uint32_t count,
                                      int32_t *out_status) {
    if (out_status) *out_status = 0;
    if (!world || !tokens || count < 2 || count > 64) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed) {
        if (out_status) *out_status = -1;
        return 0;
    }
    for (uint32_t i = 0; i < count; ++i) {
        auto it = world->bodies.find(tokens[i]);
        if (it == world->bodies.end() || it->second.motion != 1 ||
            world->chainMembership.find(tokens[i]) != world->chainMembership.end()) return 0;
        for (uint32_t j = 0; j < i; ++j) if (tokens[i] == tokens[j]) return 0;
    }
    uint32_t group = next_chain.load(std::memory_order_relaxed);
    while (group != UINT32_MAX &&
           !next_chain.compare_exchange_weak(group, group + 1, std::memory_order_relaxed)) {}
    if (group == UINT32_MAX) {
        if (out_status) *out_status = 1;
        return 0;
    }
    Ref<GroupFilterTable> filter;
    try {
        // Only preparation can unwind. Publish no body changes until all owners exist.
        aegis::JoltAdmissionScope admission;
        filter = new GroupFilterTable(1);
        for (uint32_t i = 0; i < count; ++i) world->chainMembership.emplace(tokens[i], group);
    } catch (const std::bad_alloc &) {
        for (uint32_t i = 0; i < count; ++i) world->chainMembership.erase(tokens[i]);
        if (out_status) *out_status = 1;
        return 0;
    }
    if (!invalidateChainContacts(world, group)) {
        if (out_status) *out_status = -1;
        return 0;
    }
    auto &interface = world->system.GetBodyInterface();
    for (uint32_t i = 0; i < count; ++i) {
        BodyID id = world->bodies.at(tokens[i]).native;
        interface.SetCollisionGroup(id, CollisionGroup(filter, group, 0));
        interface.ActivateBody(id);
    }
    return group;
}

int aegis_physics_release_chain(AegisPhysicsWorld *world, uint32_t group) {
    return aegis_physics_try_release_chain(world, group) == 1;
}

int aegis_physics_try_release_chain(AegisPhysicsWorld *world, uint32_t group) {
    if (!world || !group) return 0;
    std::lock_guard guard(world->mutex);
    if (world->failed) return 0;
    if (!invalidateChainContacts(world, group)) return -1;
    bool found = false;
    auto &interface = world->system.GetBodyInterface();
    for (auto it = world->chainMembership.begin(); it != world->chainMembership.end();) {
        if (it->second != group) { ++it; continue; }
        auto body = world->bodies.find(it->first);
        if (body == world->bodies.end()) return 0;
        BodyID id = body->second.native;
        interface.SetCollisionGroup(id, CollisionGroup());
        interface.ActivateBody(id);
        it = world->chainMembership.erase(it);
        found = true;
    }
    return found;
}
