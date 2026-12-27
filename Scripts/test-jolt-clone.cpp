// Isolated process only. Compile the bridge here to reach token exhaustion
// without introducing a production hook or issuing billions of handles.
#include <sys/mman.h>
#include <atomic>
#include <pthread.h>
#include <cerrno>
#include <thread>
// Supply a refusing allocator beneath the bridge in this executable only.
// Never change the installed table while worlds are live.
#include <Jolt/Jolt.h>
static thread_local unsigned denyRequest, backedRequests;
// Only count the synchronous configure/release pair on its owner thread.
static thread_local bool trackingPool, testingAdmission;
static thread_local int poolBalance;
static bool denied(size_t bytes);
static bool denyUpdate(size_t n);
static bool refuseAligned(size_t bytes, size_t alignment);
namespace JPH {
static AllocateFunction baseAllocate;
static AlignedAllocateFunction baseAligned;
static ReallocateFunction baseReallocate;
static void *recordBlock(void *block) {
    if (trackingPool && block) ++poolBalance;
    return block;
}
static void *testAllocate(size_t n) {
    return denyUpdate(n) || denied(n) ? nullptr : recordBlock(baseAllocate(n));
}
static void installTestDefaults() {
    RegisterDefaultAllocator();
    baseAllocate = Allocate;
    baseAligned = AlignedAllocate;
    baseReallocate = Reallocate;
    static const auto baseFree = Free;
    static const auto baseAlignedFree = AlignedFree;
    Free = [](void *p) {
        if (trackingPool && p) --poolBalance;
        baseFree(p);
    };
    AlignedFree = [](void *p) {
        if (trackingPool && p) --poolBalance;
        baseAlignedFree(p);
    };
    Allocate = testAllocate;
    AlignedAllocate = [](size_t n, size_t a) { return refuseAligned(n, a) ? nullptr : recordBlock(baseAligned(n, a)); };
    Reallocate = [](void *p, size_t old, size_t n) {
        return denied(n) ? nullptr : baseReallocate(p, old, n);
    };
}
}
// Substitute only the private adapter's POSIX calls. A denied launch never
// creates an invalid thread object or invokes a fatal Jolt semaphore path.
static thread_local unsigned denyNative;
static std::atomic<int> liveSignals{0}, liveThreads{0};
static bool nativeRefusal() { return denyNative && --denyNative == 0; }
static int createSignal(pthread_cond_t *c, const pthread_condattr_t *a) {
    if (nativeRefusal()) return EAGAIN;
    int result = pthread_cond_init(c, a);
    if (!result) ++liveSignals;
    return result;
}
static int destroySignal(pthread_cond_t *c) {
    int result = pthread_cond_destroy(c);
    if (!result) --liveSignals;
    return result;
}
static int launchWorker(pthread_t *t, const pthread_attr_t *a, void *(*run)(void *), void *arg) {
    if (nativeRefusal()) return EAGAIN;
    int result = pthread_create(t, a, run, arg);
    if (!result) ++liveThreads;
    return result;
}
static int joinWorker(pthread_t t, void **value) {
    int result = pthread_join(t, value);
    if (!result) --liveThreads;
    return result;
}
#define RegisterDefaultAllocator installTestDefaults
#define pthread_cond_init createSignal
#define pthread_cond_destroy destroySignal
#define pthread_create launchWorker
#define pthread_join joinWorker
#include "../Sources/Physics/CBridge/PhysicsJobPool.h"
#undef pthread_cond_init
#undef pthread_cond_destroy
#undef pthread_create
#undef pthread_join
static bool denyMapping = false, denyAccess = false;
#define mmap(...) (denyMapping ? MAP_FAILED : ::mmap(__VA_ARGS__))
#define mprotect(...) (denyAccess ? -1 : ::mprotect(__VA_ARGS__))
#include "../Sources/Physics/CBridge/AegisPhysicsBridge.cpp"
#undef RegisterDefaultAllocator
#undef mprotect
#undef mmap
#include <cstdio>
#include <thread>
#include <chrono>

// Only this disposable executable replaces array allocation. Arm a single
// refusal on the calling thread for the contact event array, never a solver job.
static thread_local size_t refusedArrayBytes;
void *operator new[](size_t bytes) {
    if (refusedArrayBytes && bytes == refusedArrayBytes) {
        refusedArrayBytes = 0;
        throw std::bad_alloc();
    }
    return ::operator new(bytes);
}
void operator delete[](void *block) noexcept { ::operator delete(block); }
void operator delete[](void *block, size_t) noexcept { ::operator delete(block); }

static bool contactAdmission() {
    AegisPhysicsWorldOwner world(aegis_physics_create(2, {}, nullptr));
    if (!world) return false;
    auto sensor = aegis_physics_add_sphere(world.get(), {}, 1, 3, 1, 0, 0);
    auto moving = aegis_physics_add_sphere(world.get(), {0.5f, 0, 0}, 0.25f, 1, 1, 0, 0);
    if (!sensor || !moving) return false;
    constexpr uint32_t capacity = 4096;
    refusedArrayBytes = capacity * sizeof(AegisContact);
    const int admitted = aegis_physics_start_contacts(world.get(), capacity);
    const bool injected = refusedArrayBytes == 0;
    refusedArrayBytes = 0;
    if (!injected || admitted || world->contacts || world->system.GetContactListener()) return false;
    if (!aegis_physics_start_contacts(world.get(), capacity)
        || aegis_physics_step(world.get(), 1.0f / 60)) return false;
    AegisContact event{};
    uint32_t discarded = 0;
    return aegis_physics_drain_contacts(world.get(), &event, 1, &discarded) == 1
        && !discarded && event.step == 1 && event.phase == 0 && event.sensor
        && ((event.a == sensor && event.b == moving) || (event.a == moving && event.b == sensor));
}

// A locked rebuild cannot unwind. Startup also serves tree storage but
// can still refuse the other allocations before publishing the world.
static thread_local unsigned rebuildFallbacks;
static thread_local uint64_t cloneRefusalToken;
static thread_local size_t refuseContactBytes;
static bool denied(size_t bytes) {
    ++backedRequests;
    if (refuseContactBytes && bytes == refuseContactBytes && aegis::JoltAdmissionScope::checking()) {
        refuseContactBytes = 0;
        return true;
    }
    if ((trackingPool || testingAdmission) && !aegis::JoltAdmissionScope::checking()) return false;
    if (aegis::JoltPrepaidStorage::serving() && !aegis::JoltAdmissionScope::checking()) {
        ++rebuildFallbacks;
        return false;
    }
    if (cloneRefusalToken && next_body.load() != cloneRefusalToken) return false;
    return denyRequest && --denyRequest == 0;
}

// Pin the measured release layout. Count requests from any solver thread,
// but never inject a null into a live job or unchecked worker allocation.
static std::atomic<unsigned> jobPages{0};
static thread_local bool denyJobPage;
static bool refuseJobPage(size_t bytes, size_t alignment) {
    if (bytes != 131072 || alignment != JPH_CACHE_LINE_SIZE) return false;
    ++jobPages;
    if (!denyJobPage || !aegis::JoltAdmissionScope::checking()) return false;
    denyJobPage = false;
    return true;
}

static std::atomic<unsigned> treeRequests{0};
static bool refuseAligned(size_t bytes, size_t alignment) {
    if (bytes == treePageBytes && alignment == JPH_CACHE_LINE_SIZE) ++treeRequests;
    return refuseJobPage(bytes, alignment) || denied(bytes);
}

// Uneven spacing forces a second node page during incremental preparation,
// after seven periodic rebuilds that fit within the first page.
static bool incrementalPages() {
    for (unsigned workers : {0u, 2u}) {
        treeRequests = 0;
        AegisPhysicsWorldOwner owner(aegis_physics_create(256, {0, -10, 0}, nullptr));
        auto *w = owner.get();
        if (!w || treeRequests != 2 || aegis_physics_configure_workers(w, workers) != workers) return false;
        uint64_t last = 0;
        for (unsigned i = 0; i < 255; ++i) {
            last = aegis_physics_add_box(w, {float(i * i) / 32, 0, 0}, {0.05f, 0.05f, 0.05f},
                                         {0, 0, 0, 1}, 1, 1);
            if (!last) return false;
        }
        if (!w->treePage.pending() || treeRequests != 2) return false;
        for (int i = 0; i < 4; ++i) {
            uint32_t used = 0;
            if (aegis_physics_step_adaptive(w, 1.0f / 60, workers, 1, &used) || used != workers) return false;
        }
        if (w->treePage.pending() || treeRequests != 2) return false;
        AegisPhysicsTransform pose{};
        if (!aegis_physics_transform(w, last, &pose) || !(pose.position.y < 0)
            || !aegis_physics_add_box(w, {2048, 0, 0}, {0.05f, 0.05f, 0.05f}, {0, 0, 0, 1}, 1, 1)
            || w->insertions || treeRequests != 2) return false;
        std::thread teardown([&] { owner.reset(); });
        teardown.join();
        if (reserved_workers.load() || active_worlds.load()) return false;
    }
    return true;
}

using Reserve = aegis::JoltUpdateReserve;
static std::atomic<bool> refuseUpdates{false};
static std::atomic<unsigned> refusedArrays{0};
static bool denyUpdate(size_t n) {
    if (!refuseUpdates || !Reserve::eligible() || !n || n > Reserve::bytes) return false;
    ++refusedArrays;
    return true;
}

// Fill every block outside the solver. Never force exhaustion inside Jolt.
static bool reserveBoundary() {
    void *slots[Reserve::capacity]{};
    {
        Reserve scope;
        if (Reserve::borrow(0) || Reserve::borrow(Reserve::bytes + 1)) return false;
        {
            aegis::JoltAdmissionScope admission;
            denyRequest = 1;
            try { JPH::Allocate(16); return false; } catch (const std::bad_alloc &) {}
            if (denyRequest) return false;
        }
        for (auto &slot : slots) {
            slot = JPH::Allocate(Reserve::bytes);
            if (Reserve::index(slot) == Reserve::capacity
                || reinterpret_cast<uintptr_t>(slot) % alignof(Vec3)) return false;
        }
        if (JPH::Allocate(1)) return false;
        auto *p = static_cast<unsigned char *>(slots[0]);
        p[0] = 17;
        p[Reserve::bytes - 1] = 42;
        denyRequest = 1;
        if (JPH::Reallocate(p, Reserve::bytes, Reserve::bytes + 1) || denyRequest
            || p[Reserve::bytes - 1] != 42 || JPH::Reallocate(p, Reserve::bytes, 32) != p) return false;
        slots[0] = JPH::Reallocate(p, 32, Reserve::bytes + 1);
        if (!slots[0] || static_cast<unsigned char *>(slots[0])[0] != 17) return false;
    }
    std::thread teardown([&] { for (auto *p : slots) JPH::Free(p); });
    teardown.join();
    return !Reserve::eligible();
}

static bool updateAdmission() {
    refuseUpdates = true;
    if (!reserveBoundary()) return false;
    AegisPhysicsWorldOwner worlds[maximum_active_worlds];
    uint64_t ids[maximum_active_worlds]{};
    for (unsigned i = 0; i < maximum_active_worlds; ++i) {
        worlds[i].reset(aegis_physics_create(256, {0, -10, 0}, nullptr));
        auto *w = worlds[i].get();
        if (!w || (i < 2 && aegis_physics_configure_workers(w, 2) != 2)) return false;
        // Include an inactive world, a singleton and two nearly full layers.
        const unsigned count = i == 2 ? 1 : i < 2 ? 255 : 15;
        for (unsigned j = 0; j < count; ++j) {
            ids[i] = aegis_physics_add_sphere(w, {float(j * 2), 10, 0}, 0.5f, i != 3, 1, 0.2f, 0);
            if (!ids[i]) return false;
        }
    }
    // Do not rely on which thread happens to pick the preparation job.
    // Queue directly without letting the caller help execute the work.
    static std::atomic<bool> workerBorrowed{false};
    workerBorrowed = false;
    {
        auto handle = worlds[0]->workers.pool->CreateJob("Test update reserve", Color::sBlue, [] {
            auto *block = JPH::Allocate(Reserve::bytes);
            const bool borrowed = Reserve::index(block) != Reserve::capacity;
            JPH::Free(block);
            workerBorrowed.store(borrowed, std::memory_order_release);
        });
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while ((!handle.IsDone() || !workerBorrowed.load(std::memory_order_acquire))
               && std::chrono::steady_clock::now() < deadline)
            std::this_thread::yield();
        if (!handle.IsDone() || !workerBorrowed) return false;
    }
    refusedArrays = 0;
    std::atomic<bool> valid{true};
    std::thread callers[maximum_active_worlds];
    for (unsigned i = 0; i < maximum_active_worlds; ++i) {
        callers[i] = std::thread([&, i] {
            auto *w = worlds[i].get();
            uint32_t used = 0;
            for (int tick = 0; tick < 2; ++tick) {
                if (aegis_physics_step_adaptive(w, 1.0f / 60, i < 2 ? 2 : 0, 1, &used)
                    || used != (i < 2 ? 2u : 0u) || Reserve::eligible()) valid = false;
            }
        });
    }
    for (auto &caller : callers) caller.join();
    const unsigned refused = refusedArrays.load();
    if (!valid || refused != 28 || !reserveBoundary()) return false;
    refuseUpdates = false;
    float referenceHeight = 0;
    for (unsigned i = 0; i < maximum_active_worlds; ++i) {
        auto *w = worlds[i].get();
        AegisPhysicsTransform pose{};
        if (aegis_physics_step(w, 1.0f / 60) || !aegis_physics_transform(w, ids[i], &pose)
            || (i == 3 ? pose.position.y != 10 : !(pose.position.y < 10))) return false;
        if (i == 0) referenceHeight = pose.position.y;
        if (i != 3 && pose.position.y != referenceHeight) return false;
        worlds[i].reset();
    }
    std::printf("Concurrent updates recovered %u array refusals, all reserve slots reused\n", refused);
    return !active_worlds.load() && !reserved_workers.load();
}

static bool poolRequests() {
    constexpr unsigned requests = 6;
    AegisPhysicsWorldOwner owner(aegis_physics_create(4, {}, nullptr));
    if (!owner) return false;
    auto *w = owner.get();
    for (unsigned slots = 1; slots <= maximum_workers; ++slots) {
        // Verify the current allocation count before refusing any request.
        // Repeat success after the last failure to catch leaked capacity.
        for (unsigned attempt = 0; attempt <= requests + 1; ++attempt) {
            const bool success = attempt == 0 || attempt > requests;
            backedRequests = 0;
            denyRequest = success ? 0 : attempt;
            trackingPool = true;
            const unsigned admitted = aegis_physics_configure_workers(w, slots);
            if (denyRequest || backedRequests != (success ? requests : attempt)
                || admitted != (success ? slots : 0u) || reserved_workers.load() != admitted
                || bool(w->workers.pool) != success || poolBalance != (success ? int(requests) : 0)
                || aegis::JoltAdmissionScope::checking() || aegis::JoltPrepaidStorage::serving()) return false;
            w->workers.release();
            trackingPool = false;
            if (poolBalance || reserved_workers.load()) return false;
        }
    }
    return true;
}

static bool adaptiveRefusal(unsigned request, unsigned native = 0, unsigned workers = 2, bool measured = false) {
    jobPages = 0;
    AegisPhysicsWorldOwner world(aegis_physics_create(4, {0, -10, 0}, nullptr));
    AegisPhysicsWorldOwner reference(aegis_physics_create(4, {0, -10, 0}, nullptr));
    if (!world || !reference || jobPages != 2) return false;
    auto add = [](AegisPhysicsWorld *w) {
        return aegis_physics_add_sphere(w, {0, 10, 0}, 0.5f, 1, 1, 0.2f, 0);
    };
    auto id = add(world.get()), control = add(reference.get());
    if (!id || !control) return false;
    float previous = 10;
    for (unsigned tick = 1; tick <= 121; ++tick) {
        // The first promotion is denied. The second must recover normally.
        trackingPool = tick == 60;
        denyNative = trackingPool ? native : 0;
        denyJobPage = trackingPool && request == 6;
        denyRequest = trackingPool && !denyJobPage ? request : 0;
        uint32_t used = UINT32_MAX;
        const auto step = measured ? aegis_physics_step_measured : aegis_physics_step_adaptive;
        const auto result = step(world.get(), 1.0f / 60, workers, 1, &used);
        trackingPool = false;
        const unsigned expectedPages = 2 + ((request == 6 || native > 2) && tick >= 60) + (tick >= 120);
        if (result || denyRequest || denyJobPage || denyNative || poolBalance
            || liveThreads != int(used) || liveSignals != (used ? 2 : 0)
            || aegis_physics_step(reference.get(), 1.0f / 60)
            || used != (tick < 120 ? 0u : workers) || reserved_workers.load() != used
            || jobPages != expectedPages || aegis::JoltAdmissionScope::checking()) return false;
        AegisPhysicsTransform a{}, b{};
        if (!aegis_physics_transform(world.get(), id, &a)
            || !aegis_physics_transform(reference.get(), control, &b)
            || !(a.position.y < previous) || a.position.y != b.position.y) return false;
        previous = a.position.y;
    }
    world.reset();
    reference.reset();
    return !reserved_workers.load() && !active_worlds.load() && !liveThreads && !liveSignals;
}

static bool workerAdmission() {
    for (unsigned request = 1; request <= 6; ++request)
        if (!adaptiveRefusal(request)) return false;
    return true;
}

static bool mixedAdmission() {
    AegisPhysicsWorldOwner world(aegis_physics_create(1, {}, nullptr));
    if (!world || !aegis_physics_add_sphere(world.get(), {0, 10, 0}, 0.5f, 1, 1, 0.2f, 0)) return false;
    auto step = [&](bool measured, unsigned ticks, unsigned expected) {
        auto advance = measured ? aegis_physics_step_measured : aegis_physics_step_adaptive;
        for (unsigned i = 0; i < ticks; ++i) {
            uint32_t used = UINT32_MAX;
            if (advance(world.get(), 1.f / 1000, measured ? 2 : 1, 1, &used) || used != expected)
                return false;
        }
        return true;
    };
    return step(true, 1, 0) && step(false, 58, 0) && step(true, 59, 0) && step(true, 1, 2);
}

static bool nativeAdmission() {
    for (unsigned count = 1; count <= maximum_workers; ++count)
        for (unsigned stage = 1; stage <= count + 2; ++stage)
            if (!adaptiveRefusal(0, stage, count)) return false;
    return true;
}

static bool jobDrain() {
    aegis::JoltTreePage page(0);
    PhysicsWorkers workers(page);
    workers.configure(4);
    if (!workers.pool) return false;
    auto &pool = *workers.pool;
    auto *barrier = pool.CreateBarrier();
    std::atomic<unsigned> executed{0};
    // Saturate one page with dependent handles, release them as a batch,
    // and reuse the same barrier after every job has dropped its queue ref.
    for (unsigned round = 1; round <= 3; ++round) {
        std::vector<JobHandle> handles;
        for (unsigned i = 0; i < cMaxPhysicsJobs; ++i)
            handles.push_back(pool.CreateJob("batch", Color::sBlue, [&] { ++executed; }, 1));
        if (pool.CreateJob("excess", Color::sBlue, [] {}, 1).IsValid()) return false;
        barrier->AddJobs(handles.data(), cMaxPhysicsJobs);
        JobHandle::sRemoveDependencies(handles.data(), cMaxPhysicsJobs);
        pool.WaitForJobs(barrier);
        if (executed != round * cMaxPhysicsJobs) return false;
    }
    auto parent = pool.CreateJob("parent", Color::sBlue, [&] {
        auto child = pool.CreateJob("child", Color::sBlue, [&] { ++executed; }, 1);
        barrier->AddJob(child);
        child.RemoveDependency();
    }, 1);
    barrier->AddJob(parent);
    parent.RemoveDependency();
    pool.WaitForJobs(barrier);
    pool.DestroyBarrier(barrier);
    return executed == 3 * cMaxPhysicsJobs + 1;
}

static bool startupAdmission() {
    // Pin the number of backed requests so adding a new initialization
    // allocation requires reviewing its rollback path before fault injection.
    for (unsigned limit : {1u, 192u, 193u, 256u}) {
        const unsigned requests = limit <= 192 ? 20 : 21;
        treeRequests = 0;
        backedRequests = 0;
        AegisPhysicsWorldOwner source(aegis_physics_create(limit, {}, nullptr));
        if (!source || backedRequests != requests || treeRequests != (limit <= 192 ? 1u : 2u)
            || source->treePage.pending() != (limit > 192)) return false;
        auto id = aegis_physics_add_sphere(source.get(), {9, 0, 0}, 0.5f, 1, 1, 0.2f, 0);
        if (!id) return false;
        uint64_t mapped = UINT64_MAX;
        for (unsigned n = 1; n <= requests; ++n) {
            for (bool clone : {false, true}) {
                int32_t result = 0;
                denyRequest = n;
                AegisPhysicsWorldOwner refused(clone
                    ? aegis_physics_clone(source.get(), &id, &mapped, 1, &result)
                    : aegis_physics_create(limit, {}, &result));
                if (refused || denyRequest || result != AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED
                    || active_worlds.load() != 1 || mapped != UINT64_MAX
                    || aegis::JoltAdmissionScope::checking() || aegis::JoltPrepaidStorage::serving()) return false;
            }
        }
        AegisPhysicsWorldOwner copy(aegis_physics_clone(source.get(), &id, &mapped, 1, nullptr));
        if (!copy || aegis_physics_step(source.get(), 1.0f / 60)
            || aegis_physics_step(copy.get(), 1.0f / 60)) return false;
        AegisPhysicsTransform a{}, b{};
        if (!aegis_physics_transform(source.get(), id, &a) || !aegis_physics_transform(copy.get(), mapped, &b)
            || a.position.x != 9 || b.position.x != 9) return false;
    }
    return !active_worlds.load();
}

static bool workerPageTransfer() {
    using Page = aegis::JoltTreePage;
    Page first(treePageBytes), second(treePageBytes);
    PhysicsWorkers workers(first);
    workers.configure(1);
    if (!workers.pool) return false;
    Page::Scope caller(second);
    static std::atomic<bool> released{false};
    released = false;
    auto handle = workers.pool->CreateJob("Transfer node page", Color::sBlue, [] {
        if (Page::take(treePageBytes - 1, JPH_CACHE_LINE_SIZE)
            || Page::take(treePageBytes, JPH_CACHE_LINE_SIZE / 2)) return;
        auto *p = Page::take(treePageBytes, JPH_CACHE_LINE_SIZE);
        if (!p || Page::take(treePageBytes, JPH_CACHE_LINE_SIZE)) return;
        JPH::AlignedFree(p);
        released.store(true, std::memory_order_release);
    });
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while ((!handle.IsDone() || !released.load(std::memory_order_acquire))
           && std::chrono::steady_clock::now() < deadline)
        std::this_thread::yield();
    return handle.IsDone() && released && !first.pending() && second.pending();
}

static bool isolatedReservation() {
    constexpr size_t bytes = 256 * QuadTree::Allocator::ObjectStorageSize;
    unsigned char *page = nullptr;
    bool isolated = false;
    {
        aegis::JoltPrepaidStorage storage;
        storage.reserve(128);
        storage.reserve(bytes, JPH_CACHE_LINE_SIZE);
        aegis::JoltPrepaidStorage::Scope scope(storage);
        std::thread other([&] {
            isolated = !aegis::JoltPrepaidStorage::serving();
            JPH::Free(JPH::Allocate(128));
        });
        other.join();
        JPH::Free(JPH::Allocate(128));
        page = static_cast<unsigned char *>(JPH::AlignedAllocate(bytes, JPH_CACHE_LINE_SIZE));
        if (!page) return false;
        page[bytes - 1] = 42;
    }
    // Persistent pages can be released by a different teardown thread.
    bool retained = false;
    std::thread teardown([&] {
        retained = page[bytes - 1] == 42;
        JPH::AlignedFree(page);
    });
    teardown.join();
    return isolated && retained && !rebuildFallbacks;
}

static bool rebuildAdmission() {
    AegisPhysicsWorldOwner owner(aegis_physics_create(256, {}, nullptr));
    if (!owner) return false;
    auto *world = owner.get();
    uint64_t ids[256]{}, mapped[256]{};
    auto add = [&](unsigned i) {
        return aegis_physics_add_box(world, {float(i * 2), 0, 0}, {0.5f, 0.5f, 0.5f},
                                     {0, 0, 0, 1}, i % 2, 1);
    };
    for (unsigned i = 0; i < 256; ++i) {
        if (i == 31 || i == 255) {
            // Box and body precede the four arrays and layer preparation.
            for (unsigned n = 3; n <= 7; ++n) {
                denyRequest = n;
                if (add(i) || denyRequest || world->bodies.size() != i || world->insertions != 31
                    || world->collisionLeaves != i || world->system.GetNumBodies() != i) return false;
                AegisPhysicsTransform pose{};
                if (!aegis_physics_transform(world, ids[i - 1], &pose)
                    || pose.position.x != float((i - 1) * 2)) return false;
            }
        }
        ids[i] = add(i);
        if (!ids[i] || world->insertions != (i + 1) % 32) return false;
    }
    // Refuse each request on the last clone body, from native creation
    // through all four reservations to the final layer preparation.
    for (unsigned n = 1; n <= 6; ++n) {
        cloneRefusalToken = next_body.load() + 256;
        denyRequest = n;
        int32_t result = 0;
        AegisPhysicsWorldOwner refused(aegis_physics_clone(world, ids, mapped, 256, &result));
        if (refused || denyRequest || result != AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED
            || active_worlds.load() != 1) return false;
        cloneRefusalToken = 0;
        for (auto token : mapped) if (token) return false;
    }
    AegisPhysicsWorldOwner copy(aegis_physics_clone(world, ids, mapped, 256, nullptr));
    if (!copy || copy->insertions || rebuildFallbacks || aegis::JoltPrepaidStorage::serving()) return false;
    if (aegis_physics_step(world, 1.0f / 60) || aegis_physics_step(copy.get(), 1.0f / 60)) return false;
    for (unsigned i = 0; i < 256; ++i) {
        AegisPhysicsTransform a{}, b{};
        if (!aegis_physics_transform(world, ids[i], &a) || !aegis_physics_transform(copy.get(), mapped[i], &b)
            || a.position.x != float(2 * i) || a.position.x != b.position.x) return false;
    }
    // Positive control: the same two layers with an empty reservation
    // must reach the backing allocator for both pairs of arrays.
    {
        aegis::JoltPrepaidStorage empty;
        aegis::JoltPrepaidStorage::Scope scope(empty);
        world->system.OptimizeBroadPhase();
    }
    if (rebuildFallbacks != 4) return false;
    rebuildFallbacks = 0;
    // The cadence counts successful insertions, not the current body
    // count. Rebuild once with one moving body and a dirty empty layer.
    for (unsigned i = 0; i < 256; ++i)
        if (!aegis_physics_remove(world, ids[i])) return false;
    for (unsigned i = 0; i < 32; ++i) {
        const auto id = add(i);
        if (!id || (i != 31 && !aegis_physics_remove(world, id))) return false;
    }
    if (world->insertions || rebuildFallbacks || aegis_physics_step(world, 1.0f / 60)) return false;
    owner.reset();
    copy.reset();
    return !active_worlds.load();
}

static bool nullAdmission() {
    int32_t result = 0;
    AegisPhysicsWorldOwner owner(aegis_physics_create(2, {}, &result));
    auto *world = owner.get();
    // Never pass a null allocation into unchecked Jolt code on the old bridge.
    if (!world || JPH::Allocate == JPH::testAllocate) return false;
    auto *storage = static_cast<unsigned char *>(JPH::Allocate(16));
    if (!storage) return false;
    storage[0] = 42;
    denyRequest = 1;
    try {
        aegis::JoltAdmissionScope scope;
        JPH::Reallocate(storage, 16, 32);
        return false;
    } catch (const std::bad_alloc &) {}
    if (denyRequest || storage[0] != 42) return false;
    JPH::Free(storage);

    const auto prior = aegis_physics_add_sphere(world, {9, 0, 0}, 0.5f, 1, 1, 0.2f, 0);
    if (!prior) return false;
    const AegisPhysicsQuaternion q{0, 0, 0, 1};
    auto box = [&] { return aegis_physics_add_box(world, {}, {1, 1, 1}, q, 1, 1); };
    for (unsigned n : {1u, 2u, 3u}) {
        denyRequest = n;
        if (box() || denyRequest || world->bodies.size() != 1) return false;
        const auto id = box();
        if (!id || !aegis_physics_remove(world, id)) return false;
    }
    AegisPhysicsVector points[] = {{}, {1, 0, 0}, {0, 0, 1}};
    uint32_t indices[] = {0, 1, 2};
    int32_t capacity = -1;
    const AegisPhysicsVector planar[] = {{}, {1, 1, 0}, {1, 0, 1}, {2, 1, 1}};
    denyRequest = 1;
    if (aegis_physics_try_add_geometry(world, {}, q, planar, 4, nullptr, 0, 1, 1, 0.2f, 0,
                                       &capacity) || denyRequest != 1 || capacity) return false;
    const AegisPhysicsVector volume[] = {{}, {1, 0, 0}, {0, 1, 0}, {0, 0, 1}};
    auto hull = [&] {
        return aegis_physics_try_add_geometry(world, {}, q, volume, 4, nullptr, 0, 1, 1, 0.2f, 0, &capacity);
    };
    if (hull() || denyRequest || capacity != 1) return false;
    const auto recovered = hull();
    if (!recovered || capacity || !aegis_physics_remove(world, recovered)) return false;
    auto mesh = [&] {
        return aegis_physics_try_add_geometry(world, {}, q, points, 3, indices, 3, 0, 1, 0.2f, 0, &capacity);
    };
    denyRequest = 1;
    if (mesh() || denyRequest || capacity != 1 || !mesh() || capacity != 0) return false;
    auto spawn = [&] { return aegis_physics_add_capsule_character(world, {}, 0.35f, 0.55f, 45, 0.3f); };
    for (unsigned n : {1u, 2u}) {
        denyRequest = n;
        if (spawn() || denyRequest || !world->characters.empty()) return false;
        const auto id = spawn();
        if (!id || !aegis_physics_remove_character(world, id)) return false;
    }
    AegisPhysicsTransform pose{};
    return aegis_physics_transform(world, prior, &pose) && pose.position.x == 9
        && !aegis_physics_step(world, 1.0f / 60);
}

static bool scratchAdmission() {
    int32_t result = 0;
    for (bool failMapping : {true, false}) {
        denyMapping = failMapping;
        denyAccess = !failMapping;
        AegisPhysicsWorldOwner refused(aegis_physics_create(4, {}, &result));
        if (refused || result != AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED
            || active_worlds.load()) return false;
    }
    denyAccess = false;
    AegisPhysicsWorldOwner world(aegis_physics_create(4, {}, &result));
    if (!world) return false;
    denyAccess = true;
    const int granted = aegis_physics_fund_reserve(world.get());
    denyAccess = false;
    if (granted || active_worlds.load() != 1 || aegis_physics_step(world.get(), 1.0f / 60)
        || !aegis_physics_fund_reserve(world.get())) return false;
    world.reset();
    return active_worlds.load() == 0;
}

// Exercise the exact allocator used by the solver without invoking Jolt's
// unrecoverable out-of-space path. A refused probe must leave the stack intact.
static bool scratchBoundary() {
    constexpr uint mib = 1024 * 1024;
    AegisPhysicsWorldOwner world(aegis_physics_create(4, {}, nullptr));
    if (!world) return false;
    auto &stack = world->temporary;
    if (stack.peak != 0 || !stack.idle()) return false;
    // Simulate an outstanding allocation from a different operation. Reject
    // before entering Jolt, then prove the same world can be stepped.
    auto *occupied = stack.Allocate(1);
    if (aegis_physics_step(world.get(), 1.0f / 60) != UINT32_MAX) return false;
    stack.Free(occupied, 1);
    const auto previousPeak = stack.peak;
    AegisPhysicsWorldOwner others[7];
    for (auto &other : others) {
        other.reset(aegis_physics_create(4, {}, nullptr));
        if (!other) return false;
    }
    if (active_worlds.load() != 8 || stack.fundReserve() || stack.tryAllocate(16 * mib + 1)
        || stack.peak != previousPeak || aegis_physics_step(world.get(), 1.0f / 60)) return false;
    for (auto &other : others) other.reset();
    if (!stack.fundReserve()
        || stack.fundReserve() || active_worlds.load() != 2) return false;
    auto *a = static_cast<uint8_t *>(stack.Allocate(12 * mib));
    auto *b = static_cast<uint8_t *>(stack.Allocate(8 * mib));
    if (uintptr_t(a) % JPH_RVECTOR_ALIGNMENT || b != a + 12 * mib) return false;
    b[4 * mib - 1] = 23;
    b[4 * mib] = 42;
    if (stack.tryAllocate(12 * mib + 1) || stack.peak != 20 * mib) return false;
    void *c = stack.tryAllocate(10 * mib);
    void *d = stack.tryAllocate(2 * mib);
    if (c != a + 20 * mib || d != a + 30 * mib || stack.tryAllocate(1)
        || stack.peak != 32 * mib || stack.reservePeak != 20 * mib
        || b[4 * mib - 1] != 23 || b[4 * mib] != 42) return false;
    stack.Free(d, 2 * mib);
    stack.Free(c, 10 * mib);
    stack.Free(b, 8 * mib);
    stack.Free(a, 12 * mib);
    if (stack.tryAllocate(32 * mib) != a || stack.tryAllocate(1)) return false;
    a[32 * mib - 1] = 7;
    stack.Free(a, 32 * mib);
    if (aegis_physics_step(world.get(), 1.0f / 60)) return false;
    world.reset();
    return active_worlds.load() == 0;
}

static bool persistentContactAdmission() {
    AegisPhysicsWorldOwner world(aegis_physics_create(1, {}, nullptr));
    if (!world) return false;
    auto spawn = [&](uint32_t slot) {
        return aegis_physics_add_capsule_character(world.get(), {float(3 * slot), 0, 0}, 0.35f, 0.55f, 45, 0.3f);
    };
    const auto first = spawn(0);
    if (!first) return false;
    refuseContactBytes = (character_hits + 1) * sizeof(CharacterContact);
    if (spawn(1) || refuseContactBytes || aegis::JoltAdmissionScope::checking()
        || world->characters.size() != 1 || world->characterCollisions.mCharacters.size() != 1
        || !aegis_physics_move_character(world.get(), first, {1, 0, 0}, 0, 0, 1.0f / 60)) return false;
    for (uint32_t i = 1; i < AEGIS_PHYSICS_MAX_CHARACTERS; ++i) if (!spawn(i)) return false;
    return !spawn(AEGIS_PHYSICS_MAX_CHARACTERS) && !aegis_physics_step(world.get(), 1.0f / 60);
}

// Lower only the private postflight comparison. Never deny a live solver
// storage, and check that neither a discarded step nor a retry can publish.
static bool scratchAudit(unsigned workers) {
    auto simulate = [&](size_t bound, bool fail) {
        AegisPhysicsWorldOwner world(aegis_physics_create(2, {}, nullptr));
        auto *w = world.get();
        if (!w || aegis_physics_configure_workers(w, workers) != workers
            || !aegis_physics_add_sphere(w, {}, 1, 3, 1, 0, 0)
            || !aegis_physics_add_sphere(w, {0.5f, 0, 0}, 0.25f, 1, 1, 0, 0)
            || !aegis_physics_start_contacts(w, 4)) return false;
        uint32_t used = UINT32_MAX;
        const auto result = stepRigid(w, 1.0f / 60, workers, 1, &used, true, bound);
        if (used != workers || !w->temporary.idle() || w->failed != fail
            || w->contacts->step != 1 || w->contacts->count != (fail ? 0 : 1)) return false;
        AegisContact event{};
        uint32_t discarded = 0;
        const auto count = aegis_physics_drain_contacts(w, &event, 1, &discarded);
        if (!fail) return result == 0 && count == 1 && !discarded && event.step == 1 && event.sensor;
        return result == UINT32_MAX && !count && aegis_physics_step(w, 1.0f / 60) == UINT32_MAX
            && w->contacts->step == 1;
    };
    return simulate(1, true) && !reserved_workers.load() && !active_worlds.load()
        && simulate(rigidStepScratchBound(), false);
}

static bool characterAudit() {
    AegisPhysicsWorldOwner world(aegis_physics_create(2, {0, -9.81f, 0}, nullptr));
    auto *w = world.get();
    if (!w || !aegis_physics_add_sphere(w, {1.5f, 2, 0}, 0.25f, 1, 1, 0, 0)
        || !aegis_physics_add_box_with_surface(w, {0, -0.5f, 0}, {2, 0.5f, 2},
                                                  {0, 0, 0, 1}, 0, 1, 0.2f, 0)) return false;
    const auto id = aegis_physics_add_capsule_character(w, {}, 0.35f, 0.55f, 45, 0.3f);
    // A preceding rigid peak must not trip the smaller capsule budget.
    if (!id || aegis_physics_step(w, 1.0f / 60) || w->temporary.peak <= characterMoveScratchBound()
        || !aegis_physics_move_character(w, id, {1, 0, 0}, 0, 0, 1.0f / 60)) return false;
    {
        std::lock_guard guard(w->mutex);
        if (move_character_locked(w, id, {1, 0, 0}, 0, 0, 1.0f / 60, false, 1)
            != AEGIS_CHARACTER_MOVE_WORLD_FAILED) return false;
    }
    AegisPhysicsCharacterState state{};
    return w->failed && w->temporary.idle() && !aegis_physics_character_state(w, id, &state)
        && aegis_physics_try_move_character(w, id, {}, 0, 0, 1.0f / 60) == AEGIS_CHARACTER_MOVE_WORLD_FAILED
        && aegis_physics_step(w, 1.0f / 60) == UINT32_MAX;
}

static bool characterScratch() {
    AegisPhysicsWorldOwner world(aegis_physics_create(character_hits + 1, {0, -9.81f, 0}, nullptr));
    if (!world) return false;
    // Distinct stationary bodies prevent same-body contact reduction.
    for (uint32_t i = 0; i < character_hits; ++i) {
        if (!aegis_physics_add_box_with_surface(world.get(), {0, -0.5f, 0}, {2, 0.5f, 2},
                                                {0, 0, 0, 1}, 0, 1, 0.2f, 0)) return false;
    }
    const auto id = aegis_physics_add_capsule_character(world.get(), {}, 0.35f, 0.55f, 45, 0.3f);
    if (!id) return false;
    auto &actor = *world->findCharacter(id)->second.native;
    auto &stack = world->temporary;
    auto *occupied = stack.Allocate(1);
    const auto move = [&] {
        return aegis_physics_move_character(world.get(), id, {1, 0, 0}, 1, 0, 1.0f / 60);
    };
    if (move() || actor.GetRotation() != Quat::sIdentity() || !actor.GetActiveContacts().empty()) return false;
    stack.Free(occupied, 1);
    const auto extra = aegis_physics_add_box_with_surface(world.get(), {0, -0.5f, 0}, {2, 0.5f, 2},
                                                          {0, 0, 0, 1}, 0, 1, 0.2f, 0);
    if (!extra) return false;
    if (move()) {
        std::fprintf(stderr, "Overloaded capsule moved, max hits exceeded=%d\n", actor.GetMaxHitsExceeded());
        return false;
    }
    if (actor.GetRotation() != Quat::sIdentity() || !actor.GetActiveContacts().empty()
        || !aegis_physics_remove(world.get(), extra)) return false;
    const auto *initial = actor.GetActiveContacts().data();
    const auto before = backedRequests;
    if (!move() || !stack.idle() || actor.GetMaxHitsExceeded()
        || actor.GetActiveContacts().size() != character_hits
        || stack.peak > characterMoveScratchBound()) return false;
    std::printf("Capsule contacts=%u peak=%zu bound=%zu persistent=%zu move heap requests=%u\n",
                character_hits, stack.peak, characterMoveScratchBound(),
                actor.GetActiveContacts().capacity() * sizeof(CharacterContact), backedRequests - before);
    return initial && initial == actor.GetActiveContacts().data()
        && actor.GetActiveContacts().capacity() == character_hits + 1 && backedRequests == before;
}

static bool intermediateOverflow() {
    AegisPhysicsWorldOwner world(aegis_physics_create(character_hits + 1, {}, nullptr));
    if (!world) return false;
    // A glancing hit on a short wall leaves the final probe clear.
    for (uint32_t i = 0; i <= character_hits; ++i) {
        if (!aegis_physics_add_box_with_surface(world.get(), {1, 0, 1.15f}, {0.1f, 2, 0.15f},
                                                {0, 0, 0, 1}, 0, 1, 0.2f, 0)) return false;
    }
    const auto id = aegis_physics_add_capsule_character(world.get(), {}, 0.3f, 0.5f, 45, 0.3f);
    if (!id) return false;
    const auto result = aegis_physics_try_move_character(world.get(), id, {20, 0, 40}, 0, 0, 0.05f);
    return result == AEGIS_CHARACTER_MOVE_WORLD_FAILED && world->failed
        && world->characterCollisions.earlierOverflow
        && !world->findCharacter(id)->second.native->GetMaxHitsExceeded();
}

static bool clonedContactLimit() {
    constexpr uint32_t count = character_hits / 2 + 1;
    AegisPhysicsWorldOwner source(aegis_physics_create(count, {}, nullptr));
    if (!source) return false;
    const AegisPhysicsQuaternion identity{0, 0, 0, 1};
    const AegisCompoundPart floor[] = {
        {AEGIS_PART_BOX, {-1, -0.5f, 0}, {1, 0.5f, 2}, identity, 0},
        {AEGIS_PART_BOX, { 1, -0.5f, 0}, {1, 0.5f, 2}, identity, 0}
    };
    uint64_t ids[count], mapped[count];
    for (auto &id : ids) {
        id = aegis_physics_add_compound(source.get(), {}, identity, floor, 2, 0, 1, 0.2f, 0);
        if (!id) return false;
    }
    AegisPhysicsWorldOwner copy(aegis_physics_clone(source.get(), ids, mapped, count, nullptr));
    if (!copy || copy->collisionLeaves != 2 * count) return false;
    const auto actor = aegis_physics_add_capsule_character(copy.get(), {}, 0.3f, 0.5f, 45, 0.3f);
    const auto move = [&] {
        return aegis_physics_try_move_character(copy.get(), actor, {0, 0, 1}, 0, 0, 1.0f / 60);
    };
    return actor && move() == AEGIS_CHARACTER_MOVE_CONTACT_LIMIT
        && aegis_physics_remove(copy.get(), mapped[0]) && copy->collisionLeaves == character_hits
        && source->collisionLeaves == 2 * count && move() == AEGIS_CHARACTER_MOVE_OK;
}

static bool compoundAdmission() {
    AegisPhysicsWorldOwner world(aegis_physics_create(1, {}, nullptr));
    if (!world) return false;
    const AegisPhysicsQuaternion identity{0, 0, 0, 1};
    AegisCompoundPart parts[] = {
        {AEGIS_PART_BOX, {-1, 0, 0}, {0.5f, 0.5f, 0.5f}, identity, 0},
        {AEGIS_PART_SPHERE, {1, 0, 0}, {}, identity, 0.5f}
    };
    auto add = [&](const AegisCompoundPart *data, uint32_t count) {
        return aegis_physics_add_compound(world.get(), {}, identity, data, count, 1, 1, 0.2f, 0);
    };
    if (add(nullptr, 2) || add(parts, 1) || add(parts, UINT32_MAX)) return false;
    parts[1].kind = -1;
    if (add(parts, 2)) return false;
    parts[1].kind = AEGIS_PART_SPHERE;
    parts[1].radius = NAN;
    if (add(parts, 2)) return false;
    parts[1].radius = 0.5f;
    parts[0].rotation = {};
    if (add(parts, 2)) return false;
    parts[0].rotation = identity;
    return add(parts, 2) && !add(parts, 2) && !aegis_physics_step(world.get(), 1.0f / 60);
}

// Refuse only inside a checked scope. On an unchecked bridge this test
// reports a missing refusal without passing null to the solver.
static bool jointAdmission(unsigned request) {
    int32_t result = 0;
    AegisPhysicsWorldOwner owner(aegis_physics_create(3, {}, &result));
    auto *world = owner.get();
    if (!world || JPH::Allocate == JPH::testAllocate) return false;
    auto body = [&](float x) {
        return aegis_physics_add_sphere(world, {x, 0, 0}, 0.25f, 1, 1, 0.2f, 0);
    };
    auto a = body(0), b = body(1), c = body(2);
    auto link = [&](uint64_t left, uint64_t right, float x) {
        return aegis_physics_add_joint(world, left, right, {x, 0, 0}, {1, 0, 0}, {0, 1, 0},
                                       0.5f, -0.5f, 0.5f);
    };
    const auto first = link(a, b, 0.5f);
    if (!first || !c) return false;
    testingAdmission = true;
    denyRequest = request;
    int32_t capacity = -1;
    const auto refused = aegis_physics_try_add_joint(world, b, c, {1.5f, 0, 0}, {1, 0, 0}, {0, 1, 0},
                                                     0.5f, -0.5f, 0.5f, &capacity);
    testingAdmission = false;
    const bool injected = denyRequest == 0;
    denyRequest = 0;
    if (!injected || refused || capacity != 1 || world->joints.size() != 1 || world->system.GetConstraints().size() != 1
        || aegis::JoltAdmissionScope::checking() || aegis_physics_step(world, 1.0f / 60)) return false;
    const auto retry = link(b, c, 1.5f);
    return retry && world->system.GetConstraints().size() == 2 && !aegis_physics_step(world, 1.0f / 60)
        && aegis_physics_remove_joint(world, retry) && aegis_physics_remove_joint(world, first)
        && aegis_physics_remove(world, c) && aegis_physics_remove(world, b) && aegis_physics_remove(world, a);
}

static bool chainAdmission(bool refuseRelease) {
    int32_t status = 0;
    AegisPhysicsWorldOwner owner(aegis_physics_create(4, {}, &status));
    auto *world = owner.get();
    if (!world || JPH::Allocate == JPH::testAllocate) return false;
    uint64_t bodies[4];
    for (unsigned i = 0; i < 4; ++i) {
        bodies[i] = aegis_physics_add_sphere(world, {float(i), 0, 0}, 0.25f, 1, 1, 0.2f, 0);
        if (!bodies[i]) return false;
    }
    const auto first = aegis_physics_make_chain(world, bodies, 2);
    if (!first) return false;
    testingAdmission = true;
    denyRequest = 1;
    int32_t capacity = -1;
    const auto refused = aegis_physics_try_make_chain(world, bodies + 2, 2, &capacity);
    testingAdmission = false;
    const bool injected = denyRequest == 0;
    denyRequest = 0;
    if (!injected || refused || capacity != 1 || world->chainMembership.size() != 2
        || aegis::JoltAdmissionScope::checking()) return false;
    auto &interface = world->system.GetBodyInterface();
    for (unsigned i = 0; i < 4; ++i) {
        const auto &group = interface.GetCollisionGroup(world->bodies.at(bodies[i]).native);
        if (i < 2 ? group.GetGroupID() != first || !group.GetGroupFilter() : group.GetGroupFilter() != nullptr)
            return false;
    }
    if (aegis_physics_step(world, 1.0f / 60)) return false;
    const auto retry = aegis_physics_try_make_chain(world, bodies + 2, 2, &capacity);
    if (capacity != 0) return false;
    if (!retry || retry == first) return false;
    if (refuseRelease) {
        // The second chain filled the two retained reset-list slots after step.
        testingAdmission = true;
        denyRequest = 1;
        const int released = aegis_physics_try_release_chain(world, first);
        testingAdmission = false;
        const bool deniedGrowth = denyRequest == 0;
        denyRequest = 0;
        if (!deniedGrowth || released != -1 || !world->failed || world->chainMembership.size() != 4) return false;
        for (unsigned i = 0; i < 4; ++i) {
            const auto &group = interface.GetCollisionGroup(world->bodies.at(bodies[i]).native);
            if (group.GetGroupID() != (i < 2 ? first : retry)) return false;
        }
        return aegis_physics_step(world, 1.0f / 60) != 0;
    }
    if (!aegis_physics_release_chain(world, first) || !aegis_physics_release_chain(world, retry)) return false;
    for (auto body : bodies) if (!aegis_physics_remove(world, body)) return false;
    return true;
}

static bool chainCacheRefusal(unsigned request) {
    int32_t status = 0;
    AegisPhysicsWorldOwner owner(aegis_physics_create(2, {}, &status));
    auto *world = owner.get();
    if (!world || JPH::Allocate == JPH::testAllocate) return false;
    const uint64_t bodies[] = {aegis_physics_add_sphere(world, {}, 0.25f, 1, 1, 0.2f, 0),
                               aegis_physics_add_sphere(world, {1, 0, 0}, 0.25f, 1, 1, 0.2f, 0)};
    testingAdmission = true;
    denyRequest = request;
    const auto result = aegis_physics_try_make_chain(world, bodies, 2, &status);
    testingAdmission = false;
    const bool injected = denyRequest == 0;
    denyRequest = 0;
    if (!injected || result || status != -1 || !world->failed || aegis::JoltAdmissionScope::checking()) return false;
    status = 0;
    if (aegis_physics_try_make_chain(world, bodies, 2, &status) || status != -1
        || aegis_physics_make_chain(world, bodies, 2)) return false;
    for (auto body : bodies)
        if (world->system.GetBodyInterface().GetCollisionGroup(world->bodies.at(body).native).GetGroupFilter()) return false;
    return aegis_physics_step(world, 1.0f / 60) != 0;
}

int main() {
    if (!nullAdmission()) return 18;
    if (!chainCacheRefusal(2) || !chainCacheRefusal(3) || active_worlds.load()) return 30;
    std::puts("Both cache growth refusals stopped the world before group changes and released all slots");
    if (!chainAdmission(true) || !chainAdmission(false) || active_worlds.load()) return 29;
    std::puts("Collision filter refusal preserved the existing chain and both ungrouped bodies, retry passed");
    if (!jointAdmission(1) || !jointAdmission(2) || active_worlds.load()) return 28;
    std::puts("Joint creation and list growth refused, prior joint retained and retry stepped");
    std::puts("Seven null allocation refusals recovered with the original world");
    for (unsigned count = 1; count <= maximum_workers; ++count)
        for (unsigned stage = 1; stage <= count + 2; ++stage)
            if (!adaptiveRefusal(0, stage, count, true)) return 26;
    std::puts("18 measured worker startup refusals matched serial through retry");
    if (!mixedAdmission()) return 27;
    if (!nativeAdmission() || !jobDrain() || liveSignals || liveThreads || reserved_workers.load()) return 25;
    std::puts("18 native startup refusals, 2178 serial positions matched, 6145 batch and child jobs drained");
    if (!startupAdmission()) return 20;
    std::puts("82 world and 82 clone startup refusals recovered across four capacities");
    if (!workerPageTransfer() || !incrementalPages()) return 23;
    std::puts("Serial and pooled incremental trees consumed the second page without heap fallback");
    if (!updateAdmission()) return 22;
    if (!poolRequests()) return 24;
    std::puts("All six pool requests refused for 1-4 workers, zero retained blocks or slots, retry passed");
    if (!workerAdmission()) return 21;
    std::puts("Six tick-60 pool refusals recovered at tick 120, all 726 serial positions matched");
    if (!isolatedReservation() || !rebuildAdmission()) return 19;
    std::puts("Ten rebuild and six clone refusals recovered, 256 bodies stepped, heap fallback 0 vs 4");
    if (!persistentContactAdmission() || active_worlds.load()) return 45;
    std::puts("Persistent contact denial preserved the first capsule and recovered the full roster");
    if (!scratchAudit(0) || !scratchAudit(2) || reserved_workers.load() || active_worlds.load()) return 46;
    if (!characterAudit() || active_worlds.load()) return 47;
    std::puts("Serial, two-worker and capsule audit breaches sealed each world, fresh worlds recovered");
    if (!characterScratch()) return 14;
    if (!intermediateOverflow()) return 15;
    if (!clonedContactLimit()) return 16;
    std::puts("Intermediate overflow retained and cloned compound limit recovered");
    if (!compoundAdmission()) return 13;
    std::puts("Malformed compound children refused before single-slot recovery");
    if (!contactAdmission() || active_worlds.load()) return 44;
    std::puts("Contact array refusal left no listener, retry delivered one sensor event at tick one");
    if (!scratchAdmission()) return 12;
    std::puts("Injected scratch mapping and access refusal recovered all slots");
    if (!scratchBoundary()) return 11;
    std::puts("Contiguous scratch boundary, refusal, reuse and slot release passed");
    int32_t result = 0;
    AegisPhysicsWorldOwner world(aegis_physics_create(4, {}, &result));
    if (!world) return 1;
    uint64_t ids[2];
    for (int i = 0; i < 2; ++i) {
        ids[i] = aegis_physics_add_sphere(world.get(), {float(i * 3), 0, 0}, 0.5f, 1, 1, 0.5f, 0);
        if (!ids[i]) return 2;
    }
    uint64_t output[] = {11, 12};
    // Refuse destination scratch while a populated source still owns its slot.
    for (bool mapping : {true, false}) {
        denyMapping = mapping;
        denyAccess = !mapping;
        AegisPhysicsWorldOwner denied(aegis_physics_clone(world.get(), ids, output, 2, &result));
        denyMapping = denyAccess = false;
        if (denied || result != AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED
            || active_worlds.load() != 1 || output[0] != 11 || output[1] != 12) return 40;
        AegisPhysicsWorldOwner retry(aegis_physics_clone(world.get(), ids, output, 2, &result));
        if (!retry || result != AEGIS_PHYSICS_WORLD_CREATE_OK || active_worlds.load() != 2) return 41;
        for (int i = 0; i < 2; ++i) {
            AegisPhysicsTransform original{}, restored{};
            if (!aegis_physics_transform(world.get(), ids[i], &original)
                || !aegis_physics_transform(retry.get(), output[i], &restored)
                || original.position.x != float(i * 3) || restored.position.x != original.position.x) return 42;
            output[i] = 11 + i;
        }
    }
    if (active_worlds.load() != 1) return 43;
    std::puts("Clone mapping and access refusal preserved source, retry and slot balance");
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
    return 0;
}
