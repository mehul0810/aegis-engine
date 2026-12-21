#pragma once

#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/RegisterTypes.h>
#include <new>

namespace aegis {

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
