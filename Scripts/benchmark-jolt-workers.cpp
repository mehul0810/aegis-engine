// Diagnostic for ADR 0090. Build against the same Jolt object for both revisions.
#include "AegisPhysicsBridge.h"
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <memory>
#include <vector>

using Pose = AegisPhysicsTransform;
using Frame = std::array<Pose, 128>;
using Clock = std::chrono::steady_clock;

static bool matches(Pose a, Pose b) {
    auto p = a.position, q = b.position;
    auto r = a.rotation, s = b.rotation;
    auto close = [](float x, float y) { return std::abs(x - y) <= 0.0001f; };
    return close(p.x, q.x) && close(p.y, q.y) && close(p.z, q.z)
        && close(r.x, s.x) && close(r.y, s.y) && close(r.z, s.z) && close(r.w, s.w);
}

static bool run(bool dense, unsigned workers, unsigned round, std::vector<Frame> &reference) {
    std::unique_ptr<AegisPhysicsWorld, decltype(&aegis_physics_destroy)> owner(
        aegis_physics_create(256, {0, -10, 0}, nullptr), aegis_physics_destroy);
    auto *world = owner.get();
    if (!world || aegis_physics_configure_workers(world, workers) != workers) return false;
    if (!aegis_physics_add_box(world, {0,-1,0}, {40,1,40}, {0,0,0,1}, 0, 1)) return false;
    std::array<uint64_t, 128> ids{};
    for (unsigned i = 0; i < ids.size(); ++i) {
        AegisPhysicsVector center = dense
            ? AegisPhysicsVector{2.f * (i % 4), 1.f + i / 16, 2.f * ((i / 4) % 4)}
            : AegisPhysicsVector{2.f * (i % 16), 2.f + .1f * (i % 8), 2.f * (i / 16)};
        ids[i] = aegis_physics_add_box(world, center, {.5f,.5f,.5f}, {0,0,0,1}, 1, 1);
        if (!ids[i]) return false;
    }
    // Round zero checks all ticks separately. Timed rounds only read the last frame.
    constexpr unsigned warmup = 50, steps = 220;
    Clock::time_point start;
    for (unsigned tick = 0; tick < steps; ++tick) {
        if (tick == warmup) start = Clock::now();
        uint32_t used = 0;
        if (aegis_physics_step_adaptive(world, 1.f / 240, workers, 1, &used) || used != workers)
            return false;
        if (round && tick + 1 != steps) continue;
        const auto end = Clock::now();
        for (unsigned i = 0; i < ids.size(); ++i) {
            Pose pose{};
            if (!aegis_physics_transform(world, ids[i], &pose)) return false;
            if (!round && !workers) reference[tick][i] = pose;
            if (!matches(pose, reference[tick][i])) {
                std::fprintf(stderr, "Pose mismatch at tick %u body %u\n", tick + 1, i);
                return false;
            }
        }
        if (round) {
            auto peak = aegis_physics_scratch_peak(world);
            if (!peak || peak > aegis_physics_rigid_step_scratch_bound()) return false;
            double ns = std::chrono::duration<double, std::nano>(end - start).count();
            std::printf("%s,%u,%u,%.0f,%u\n", dense ? "stack" : "grid", workers, round,
                        ns / (steps - warmup), peak);
        }
    }
    return true;
}

int main() {
    std::puts("scene,workers,round,mean_ns,peak_bytes");
    std::vector<Frame> reference(220);
    for (bool dense : {false, true})
        for (unsigned round = 0; round <= 5; ++round)
            for (unsigned workers = 0; workers <= 4; ++workers)
                if (!run(dense, workers, round, reference)) {
                    std::fprintf(stderr, "Failed dense=%d workers=%u round=%u\n", dense, workers, round);
                    return 1;
                }
}
