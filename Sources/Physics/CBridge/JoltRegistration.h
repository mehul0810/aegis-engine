#pragma once

#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/RegisterTypes.h>
#include <new>

namespace aegis {

// One thread-safe initialization per process. RegisterTypes mutates global
// dispatch tables, so a partial failure must never be retried in this process.
inline bool registerJolt() noexcept {
    static JPH::Factory *const owner = []() noexcept -> JPH::Factory * {
        JPH::Factory *factory = nullptr;
        try {
            // RegisterTypes would abort on a mismatched library configuration.
            if (!JPH::VerifyJoltVersionID() || JPH::Factory::sInstance != nullptr) return nullptr;
#ifndef JPH_DISABLE_CUSTOM_ALLOCATOR
            // A foreign integration may install memory hooks before its factory.
            // Replacing even a single hook can mismatch allocation and release.
            if (JPH::Allocate || JPH::Reallocate || JPH::Free ||
                JPH::AlignedAllocate || JPH::AlignedFree) return nullptr;
#endif
            JPH::RegisterDefaultAllocator();
            // The factory outlives every world. Avoid Jolt's unchecked heap
            // allocator for this object and static destruction order at exit.
            alignas(JPH::Factory) static unsigned char storage[sizeof(JPH::Factory)];
            factory = ::new (storage) JPH::Factory();
            JPH::Factory::sInstance = factory;
            JPH::RegisterTypes();
            return factory;
        } catch (...) {
            if (factory && JPH::Factory::sInstance == factory) JPH::Factory::sInstance = nullptr;
            return nullptr;
        }
    }();
    return owner != nullptr && JPH::Factory::sInstance == owner;
}

} // namespace aegis
