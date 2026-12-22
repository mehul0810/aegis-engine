#pragma once

#include "JoltRegistration.h"
#include <Jolt/Core/FixedSizeFreeList.h>
#include <Jolt/Core/JobSystem.h>
#include <Jolt/Physics/PhysicsSettings.h>
#include <memory>
#include <mutex>
#include <pthread.h>
#include <vector>

namespace aegis {

// Private to one serialized rigid world. The pinned PhysicsSystem has one
// barrier per Update and no unrelated work can enter this queue (ADR 0090).
class PhysicsJobPool final : public JPH::JobSystem {
    class Signal {
        pthread_cond_t condition;
    public:
        Signal() {
            if (pthread_cond_init(&condition, nullptr) != 0) throw std::bad_alloc();
        }
        ~Signal() { pthread_cond_destroy(&condition); }
        Signal(const Signal &) = delete;
        Signal &operator=(const Signal &) = delete;
        void wait(std::unique_lock<std::mutex> &lock) {
            pthread_cond_wait(&condition, lock.mutex()->native_handle());
        }
        void wake() { pthread_cond_signal(&condition); }
        void wakeAll() { pthread_cond_broadcast(&condition); }
    };

    struct UpdateBarrier final : Barrier {
        Signal progress;
        std::atomic<unsigned> pending{0};
        void AddJob(const JobHandle &handle) override { AddJobs(&handle, 1); }
        void AddJobs(const JobHandle *handles, JPH::uint count) override {
            // A job can finish before SetBarrier returns. Count the batch
            // first and remove jobs that already completed on another thread.
            pending.fetch_add(count);
            unsigned completed = 0;
            for (JPH::uint i = 0; i < count; ++i)
                if (!handles[i].GetPtr()->SetBarrier(this)) ++completed;
            if (completed) pending.fetch_sub(completed);
        }
        void OnJobFinished(Job *) override {
            --pending;
            // The executor signals progress after dropping the queue reference.
        }
    };

    std::mutex mutex;
    Signal ready;
    std::unique_ptr<UpdateBarrier> barrier;
    JPH::FixedSizeFreeList<Job> jobs;
    std::vector<Job *, JPH::STLAllocator<Job *>> queue;
    std::vector<pthread_t, JPH::STLAllocator<pthread_t>> threads;
    JoltTreePage &page;
    size_t started = 0, head = 0, queued = 0, running = 0;
    unsigned sleeping = 0;
    bool stopping = false, waiting = false;

    void QueueJobs(Job **batch, JPH::uint count) override {
        std::unique_lock lock(mutex);
        // Each live job can become runnable once. There are at most as
        // many queue entries as slots in the same fixed-size job page.
        JPH_ASSERT(queued + count <= queue.size());
        const bool notifyCaller = waiting && !queued && count;
        // The update caller also drains work. Avoid waking the whole pool
        // for short dependency chains whose executor will loop back here.
        // A submission to an idle pool must always make progress.
        const bool wakeWorker = sleeping && count && queued + count > 2 * running
            && !(notifyCaller && count == 1);
        for (JPH::uint i = 0; i < count; ++i) {
            batch[i]->AddRef();
            queue[(head + queued++) % queue.size()] = batch[i];
        }
        lock.unlock();
        if (wakeWorker) {
            if (count > 2 * threads.size()) ready.wakeAll();
            else ready.wake();
        }
        if (notifyCaller) barrier->progress.wake();
    }
    void QueueJob(Job *job) override { QueueJobs(&job, 1); }
    void FreeJob(Job *job) override { jobs.DestructObject(job); }

    void executeNext(std::unique_lock<std::mutex> &lock) {
        Job *job = queue[head];
        head = (head + 1) % queue.size();
        --queued;
        ++running;
        lock.unlock();
        job->Execute();
        job->Release();
        lock.lock();
        if (--running == 0 && waiting) barrier->progress.wake();
    }
    void work() {
        JoltTreePage::Scope scope(page);
        JoltUpdateReserve reserve;
        std::unique_lock lock(mutex);
        for (;;) {
            while (!queued && !stopping) {
                ++sleeping;
                ready.wait(lock);
                --sleeping;
            }
            if (!queued) return;
            executeNext(lock);
        }
    }

public:
    PhysicsJobPool(JoltTreePage &treePage, unsigned count)
        : barrier(std::make_unique<UpdateBarrier>()), queue(JPH::cMaxPhysicsJobs),
          threads(count), page(treePage) {
        jobs.Init(JPH::cMaxPhysicsJobs, JPH::cMaxPhysicsJobs);
    }
    // Called only on a fully constructed, unpublished pool. Only successful
    // launches enter the join set. No throwing container insertion follows.
    bool start() {
        for (; started < threads.size(); ++started) {
            if (pthread_create(&threads[started], nullptr, [](void *context) -> void * {
                static_cast<PhysicsJobPool *>(context)->work();
                return nullptr;
            }, this) != 0) return false;
        }
        return true;
    }
    ~PhysicsJobPool() override {
        {
            std::lock_guard lock(mutex);
            stopping = true;
            ready.wakeAll();
        }
        for (size_t i = 0; i < started; ++i) pthread_join(threads[i], nullptr);
    }
    int GetMaxConcurrency() const override { return int(threads.size()) + 1; }
    JobHandle CreateJob(const char *name, JPH::ColorArg color, const JobFunction &function,
                        JPH::uint32 dependencies = 0) override {
        auto index = jobs.ConstructObject(name, color, this, function, dependencies);
        // The private rigid graph is bounded below this limit before use.
        // Reject excess direct submissions without indexing an invalid slot.
        if (index == decltype(jobs)::cInvalidObjectIndex) return {};
        auto *job = &jobs.Get(index);
        JobHandle handle(job);
        if (!dependencies) QueueJob(job);
        return handle;
    }
    Barrier *CreateBarrier() override { return barrier.get(); }
    void DestroyBarrier(Barrier *b) override { JPH_ASSERT(b == barrier.get()); }
    void WaitForJobs(Barrier *b) override {
        JPH_ASSERT(b == barrier.get());
        std::unique_lock lock(mutex);
        while (queued || running || barrier->pending) {
            if (queued) executeNext(lock);
            else {
                waiting = true;
                barrier->progress.wait(lock);
                waiting = false;
            }
        }
    }
};

} // namespace aegis
