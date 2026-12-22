#pragma once

#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/RegisterTypes.h>
#include <new>

namespace aegis {

// Only synchronous admission sites with an enclosing rollback handler may
// turn a failed system allocation into an exception. Never throw into a
// solver worker or a partially published tree on behalf of another thread.
class JoltAdmissionScope {
    inline static thread_local bool active = false;
    const bool previous = active;
public:
    enum class Mode { checked, forward };
    explicit JoltAdmissionScope(Mode mode = Mode::checked) noexcept { active = mode == Mode::checked; }
    ~JoltAdmissionScope() { active = previous; }
    JoltAdmissionScope(const JoltAdmissionScope &) = delete;
    JoltAdmissionScope &operator=(const JoltAdmissionScope &) = delete;

    static bool checking() noexcept { return active; }
    static void *checked(void *block, size_t bytes) {
        if (!block && bytes && active) throw std::bad_alloc();
        return block;
    }
};

#ifndef JPH_DISABLE_CUSTOM_ALLOCATOR
// Prepay the pinned tree's two pairs of temporary arrays and possible
// second node page. Hand off ordinary Jolt allocations, never arena memory:
// the page can outlive the rebuild and be released on another thread.
class JoltTreeStorage {
    struct Block { void *pointer; size_t bytes, alignment; };
    Block blocks[5]{};
    size_t count = 0;
    inline static thread_local JoltTreeStorage *current = nullptr;
public:
    JoltTreeStorage() = default;
    JoltTreeStorage(const JoltTreeStorage &) = delete;
    JoltTreeStorage &operator=(const JoltTreeStorage &) = delete;
    ~JoltTreeStorage() {
        for (auto &block : blocks) {
            if (!block.pointer) continue;
            if (block.alignment) JPH::AlignedFree(block.pointer);
            else JPH::Free(block.pointer);
        }
    }

    void reserve(size_t bytes, size_t alignment = 0) {
        if (count == 5) throw std::bad_alloc();
        void *p = alignment ? JPH::AlignedAllocate(bytes, alignment) : JPH::Allocate(bytes);
        if (!p) throw std::bad_alloc();
        blocks[count++] = {p, bytes, alignment};
    }

    class Scope {
        JoltTreeStorage *previous = current;
    public:
        explicit Scope(JoltTreeStorage &storage) noexcept { current = &storage; }
        ~Scope() { current = previous; }
        Scope(const Scope &) = delete;
        Scope &operator=(const Scope &) = delete;
    };

    static bool serving() noexcept { return current != nullptr; }
    static void *take(size_t bytes, size_t alignment) noexcept {
        if (!serving()) return nullptr;
        for (auto &block : current->blocks) {
            if (block.pointer && block.bytes == bytes && block.alignment == alignment) {
                void *p = block.pointer;
                block.pointer = nullptr;
                return p;
            }
        }
        return nullptr;
    }
};
#endif

// Snapshot the dispatch table installed by Jolt. A matching factory alone
// cannot guarantee that allocations and releases use compatible functions.
struct JoltOwner {
    JPH::Factory *factory;
#ifndef JPH_DISABLE_CUSTOM_ALLOCATOR
    JPH::AllocateFunction allocate = JPH::Allocate;
    JPH::ReallocateFunction reallocate = JPH::Reallocate;
    JPH::FreeFunction free = JPH::Free;
    JPH::AlignedAllocateFunction alignedAllocate = JPH::AlignedAllocate;
    JPH::AlignedFreeFunction alignedFree = JPH::AlignedFree;
#endif

    bool current() const noexcept {
        if (!factory || factory != JPH::Factory::sInstance) return false;
#ifndef JPH_DISABLE_CUSTOM_ALLOCATOR
        return allocate == JPH::Allocate && reallocate == JPH::Reallocate && free == JPH::Free
            && alignedAllocate == JPH::AlignedAllocate && alignedFree == JPH::AlignedFree;
#else
        return true;
#endif
    }
};

// One thread-safe initialization per process. RegisterTypes mutates global
// dispatch tables, so a partial failure must never be retried in this process.
inline bool registerJolt() noexcept {
    static const JoltOwner owner = []() noexcept -> JoltOwner {
        JPH::Factory *factory = nullptr;
        try {
            // RegisterTypes would abort on a mismatched library configuration.
            if (!JPH::VerifyJoltVersionID() || JPH::Factory::sInstance != nullptr) return {};
#ifndef JPH_DISABLE_CUSTOM_ALLOCATOR
            // A foreign integration may install memory hooks before its factory.
            // Replacing even a single hook can mismatch allocation and release.
            if (JPH::Allocate || JPH::Reallocate || JPH::Free ||
                JPH::AlignedAllocate || JPH::AlignedFree) return {};
#endif
            JPH::RegisterDefaultAllocator();
#ifndef JPH_DISABLE_CUSTOM_ALLOCATOR
            // Capture once, before registration publishes any worlds. Keep
            // the matching deallocators and never swap hooks around a call.
            static const auto allocate = JPH::Allocate;
            static const auto aligned = JPH::AlignedAllocate;
            static const auto reallocate = JPH::Reallocate;
            if (!allocate || !aligned || !reallocate || !JPH::Free || !JPH::AlignedFree) return {};
            JPH::Allocate = [](size_t n) {
                if (auto *p = JoltTreeStorage::take(n, 0)) return p;
                return JoltAdmissionScope::checked(allocate(n), n);
            };
            JPH::AlignedAllocate = [](size_t n, size_t alignment) {
                if (auto *p = JoltTreeStorage::take(n, alignment)) return p;
                return JoltAdmissionScope::checked(aligned(n, alignment), n);
            };
            JPH::Reallocate = [](void *block, size_t oldSize, size_t n) {
                return JoltAdmissionScope::checked(reallocate(block, oldSize, n), n);
            };
#endif
            // The factory outlives every world. Avoid Jolt's unchecked heap
            // allocator for this object and static destruction order at exit.
            alignas(JPH::Factory) static unsigned char storage[sizeof(JPH::Factory)];
            factory = ::new (storage) JPH::Factory();
            JPH::Factory::sInstance = factory;
            const JoltOwner installed{factory};
            JPH::RegisterTypes();
            return installed;
        } catch (...) {
            if (factory && JPH::Factory::sInstance == factory) JPH::Factory::sInstance = nullptr;
            return {};
        }
    }();
    return owner.current();
}

} // namespace aegis
