#ifndef AEGIS_PHYSICS_BRIDGE_H
#define AEGIS_PHYSICS_BRIDGE_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct AegisPhysicsWorld AegisPhysicsWorld;
typedef struct { float x, y, z; } AegisPhysicsVector;
typedef struct { float x, y, z, w; } AegisPhysicsQuaternion;
typedef struct { AegisPhysicsVector position; AegisPhysicsQuaternion rotation; } AegisPhysicsTransform;
AegisPhysicsWorld *aegis_physics_create(uint32_t max_bodies, AegisPhysicsVector gravity);
void aegis_physics_destroy(AegisPhysicsWorld *world);
AegisPhysicsWorld *aegis_physics_clone(AegisPhysicsWorld *world,
                                       const uint64_t *old_ids, uint64_t *new_ids, uint32_t count);
typedef struct { uint64_t body; float fraction; AegisPhysicsVector normal; } AegisPhysicsHit;
typedef struct { uint64_t body; float depth; AegisPhysicsVector normal; } AegisPhysicsOverlap;
int aegis_physics_overlap_dynamic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsOverlap *out);
int aegis_physics_cast_dynamic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector displacement, AegisPhysicsHit *out);
int aegis_physics_move_kinematic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector target, float seconds);
uint64_t aegis_physics_add_box(AegisPhysicsWorld *world, AegisPhysicsVector position,
                               AegisPhysicsVector half_extent, int dynamic, float mass);
int aegis_physics_remove(AegisPhysicsWorld *world, uint64_t body);
int aegis_physics_impulse(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector impulse);
int aegis_physics_transform(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsTransform *out);
uint32_t aegis_physics_step(AegisPhysicsWorld *world, float seconds);
#ifdef __cplusplus
}
#endif
#endif
