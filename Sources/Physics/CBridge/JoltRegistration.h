#pragma once

#include <Jolt/Jolt.h>
#include <Jolt/Core/Factory.h>
#include <Jolt/RegisterTypes.h>
#include <new>
#include <atomic>
#include <cstdint>
#include <cstring>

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
// During Update, the pinned incremental tree builds one layer at a time.
// Unlike scratch allocations, its two arrays use ordinary Allocate/Free.
// Keep emergency storage valid across thread and world teardown. Only the
// borrowing side needs thread-local eligibility. See ADR 0090.
class JoltUpdateReserve {
    inline static thread_local bool enabled = false;
    const bool previous = enabled;
public:
    static constexpr size_t capacity = 24;
    static constexpr size_t bytes = 4096;
private:
    alignas(64) inline static unsigned char blocks[capacity][bytes]{};
    inline static std::atomic<bool> busy[capacity]{};
public:
    JoltUpdateReserve() noexcept { enabled = true; }
    ~JoltUpdateReserve() { enabled = previous; }
    JoltUpdateReserve(const JoltUpdateReserve &) = delete;
    JoltUpdateReserve &operator=(const JoltUpdateReserve &) = delete;

    static void setWorker(int) noexcept { enabled = true; }
    static void clearWorker(int) noexcept { enabled = false; }
    static bool eligible() noexcept { return enabled && !JoltAdmissionScope::checking(); }

    static void *borrow(size_t n) noexcept {
        if (!eligible() || !n || n > bytes) return nullptr;
        for (size_t i = 0; i < capacity; ++i) {
            if (!busy[i].exchange(true, std::memory_order_acquire)) return blocks[i];
        }
        return nullptr;
    }

    static size_t index(void *p) noexcept {
        const auto offset = reinterpret_cast<uintptr_t>(p) - reinterpret_cast<uintptr_t>(blocks);
        return offset < sizeof(blocks) && offset % bytes == 0 ? offset / bytes : capacity;
    }
    static void release(size_t i) noexcept { busy[i].store(false, std::memory_order_release); }
};

// One possible additional node page per world. Only the owning caller or
// its dedicated workers can transfer the real aligned allocation to Jolt.
class JoltTreePage {
    inline static thread_local JoltTreePage *current = nullptr;
    const size_t bytes;
    std::atomic<void *> page;
public:
    explicit JoltTreePage(size_t n) : bytes(n),
        page(n ? JPH::AlignedAllocate(n, JPH_CACHE_LINE_SIZE) : nullptr) {
        if (n && !page.load()) throw std::bad_alloc();
    }
    ~JoltTreePage() {
        if (auto *unused = page.load()) JPH::AlignedFree(unused);
    }
    bool pending() const noexcept { return page.load() != nullptr; }
    static void bind(JoltTreePage *owner) noexcept { current = owner; }
    class Scope {
        JoltTreePage *previous = current;
    public:
        explicit Scope(JoltTreePage &owner) noexcept { bind(&owner); }
        ~Scope() { bind(previous); }
        Scope(const Scope &) = delete;
        Scope &operator=(const Scope &) = delete;
    };
    static void *take(size_t n, size_t alignment) noexcept {
        if (!current || !n || n != current->bytes || alignment != JPH_CACHE_LINE_SIZE) return nullptr;
        return current->page.exchange(nullptr);
    }
};

// Pay for a bounded group of ordinary Jolt blocks before an operation
// that cannot safely unwind halfway through. Transfer each block once.
class JoltPrepaidStorage {
    struct Block { void *pointer; size_t bytes, alignment; };
    Block blocks[4]{};
    size_t count = 0;
    inline static thread_local JoltPrepaidStorage *current = nullptr;
public:
    JoltPrepaidStorage() = default;
    JoltPrepaidStorage(const JoltPrepaidStorage &) = delete;
    JoltPrepaidStorage &operator=(const JoltPrepaidStorage &) = delete;
    ~JoltPrepaidStorage() {
        for (auto &block : blocks) {
            if (!block.pointer) continue;
            if (block.alignment) JPH::AlignedFree(block.pointer);
            else JPH::Free(block.pointer);
        }
    }

    void reserve(size_t bytes, size_t alignment = 0) {
        if (count == 4) throw std::bad_alloc();
        void *p = alignment ? JPH::AlignedAllocate(bytes, alignment) : JPH::Allocate(bytes);
        if (!p) throw std::bad_alloc();
        blocks[count++] = {p, bytes, alignment};
    }

    class Scope {
        JoltPrepaidStorage *previous = current;
    public:
        explicit Scope(JoltPrepaidStorage &storage) noexcept { current = &storage; }
        ~Scope() { current = previous; }
        Scope(const Scope &) = delete;
        Scope &operator=(const Scope &) = delete;
    };

    bool consumed() const noexcept {
        for (const auto &block : blocks) if (block.pointer) return false;
        return true;
    }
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
            // matching free functions paired and never swap hooks around a call.
            static const auto allocate = JPH::Allocate;
            static const auto aligned = JPH::AlignedAllocate;
            static const auto reallocate = JPH::Reallocate;
            static const auto freeBlock = JPH::Free;
            if (!allocate || !aligned || !reallocate || !JPH::Free || !JPH::AlignedFree) return {};
            JPH::Allocate = [](size_t n) {
                if (auto *p = JoltPrepaidStorage::take(n, 0)) return p;
                if (auto *p = allocate(n)) return p;
                return JoltAdmissionScope::checked(JoltUpdateReserve::borrow(n), n);
            };
            JPH::Free = [](void *p) {
                const auto i = JoltUpdateReserve::index(p);
                if (i == JoltUpdateReserve::capacity) freeBlock(p);
                else JoltUpdateReserve::release(i);
            };
            JPH::AlignedAllocate = [](size_t n, size_t alignment) {
                if (auto *p = JoltPrepaidStorage::take(n, alignment)) return p;
                if (auto *p = JoltTreePage::take(n, alignment)) return p;
                return JoltAdmissionScope::checked(aligned(n, alignment), n);
            };
            JPH::Reallocate = [](void *block, size_t oldSize, size_t n) {
                const auto i = JoltUpdateReserve::index(block);
                if (i == JoltUpdateReserve::capacity)
                    return JoltAdmissionScope::checked(reallocate(block, oldSize, n), n);
                // Never pass reserve memory to the system realloc. Keep the
                // original loan intact if a larger allocation is refused.
                if (oldSize > JoltUpdateReserve::bytes)
                    return JoltAdmissionScope::checked(nullptr, n);
                if (n && n <= JoltUpdateReserve::bytes) return block;
                void *replacement = nullptr;
                if (n) {
                    replacement = JoltAdmissionScope::checked(allocate(n), n);
                    if (!replacement) return replacement;
                    std::memcpy(replacement, block, oldSize);
                }
                JoltUpdateReserve::release(i);
                return replacement;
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
