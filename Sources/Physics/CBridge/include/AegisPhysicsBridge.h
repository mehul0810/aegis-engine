#ifndef AEGIS_PHYSICS_BRIDGE_H
#define AEGIS_PHYSICS_BRIDGE_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct AegisPhysicsWorld AegisPhysicsWorld;
typedef struct { float x, y, z; } AegisPhysicsVector;
typedef struct { float x, y, z, w; } AegisPhysicsQuaternion;
#define AEGIS_PHYSICS_CHARACTER_MAX_VERTICAL_SPEED_MPS 200.0f
#define AEGIS_PHYSICS_MAX_ACTIVE_WORLDS 8
enum {
    AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES = 16 * 1024 * 1024,
    AEGIS_PHYSICS_WORLD_CREATE_OK = 0,
    AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED = 1,
    AEGIS_PHYSICS_WORLD_CREATE_FAILED = 2
};
typedef struct { AegisPhysicsVector position; AegisPhysicsQuaternion rotation; } AegisPhysicsTransform;
uint32_t aegis_physics_max_active_worlds(void);
/* Operations are serialized per world. Raw C callers must ensure destruction
   does not race any other bridge call on the same pointer. */
AegisPhysicsWorld *aegis_physics_create(uint32_t max_bodies, AegisPhysicsVector gravity,
                                        int32_t *out_result);
uint32_t aegis_physics_scratch_peak(AegisPhysicsWorld *world);
void aegis_physics_destroy(AegisPhysicsWorld *world);
AegisPhysicsWorld *aegis_physics_clone(AegisPhysicsWorld *world,
                                       const uint64_t *old_ids, uint64_t *new_ids, uint32_t count,
                                       int32_t *out_result);
typedef struct { uint64_t body; float fraction; AegisPhysicsVector normal; } AegisPhysicsHit;
typedef struct { uint64_t body; float depth; AegisPhysicsVector normal; } AegisPhysicsOverlap;
int aegis_physics_overlap_dynamic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsOverlap *out);
int aegis_physics_cast_dynamic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector displacement, AegisPhysicsHit *out);
int aegis_physics_move_kinematic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector target, float seconds);
uint64_t aegis_physics_add_geometry(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsQuaternion orientation, const AegisPhysicsVector *points, uint32_t count,
    const uint32_t *indices, uint32_t index_count, int dynamic, float mass,
    float friction, float restitution);
uint64_t aegis_physics_add_box(AegisPhysicsWorld *world, AegisPhysicsVector position,
                               AegisPhysicsVector half_extent, AegisPhysicsQuaternion rotation,
                               int dynamic, float mass);
/* Friction and restitution are dimensionless and must each be finite and in [0, 1]. */
uint64_t aegis_physics_add_box_with_surface(AegisPhysicsWorld *world, AegisPhysicsVector position,
                               AegisPhysicsVector half_extent, AegisPhysicsQuaternion rotation,
                               int dynamic, float mass, float friction, float restitution);
uint64_t aegis_physics_add_sphere(AegisPhysicsWorld *world, AegisPhysicsVector position, float radius,
                                  int dynamic, float mass, float friction, float restitution);
typedef struct {
    AegisPhysicsTransform transform;
    AegisPhysicsVector velocity;
    AegisPhysicsVector ground_normal;
    int32_t ground_state;
} AegisPhysicsCharacterState;
enum {
    AEGIS_PHYSICS_CHARACTER_ON_GROUND = 0,
    AEGIS_PHYSICS_CHARACTER_ON_STEEP_GROUND = 1,
    AEGIS_PHYSICS_CHARACTER_NOT_SUPPORTED = 2,
    AEGIS_PHYSICS_CHARACTER_IN_AIR = 3
};
uint64_t aegis_physics_add_capsule_character(AegisPhysicsWorld *world, AegisPhysicsVector feet,
                                             float radius, float half_height, float max_slope_degrees,
                                             float step_height);
int aegis_physics_move_character(AegisPhysicsWorld *world, uint64_t character,
                                 AegisPhysicsVector horizontal_velocity, float heading_radians,
                                 float jump_speed, float seconds);
int aegis_physics_character_state(AegisPhysicsWorld *world, uint64_t character,
                                  AegisPhysicsCharacterState *out);
int aegis_physics_remove_character(AegisPhysicsWorld *world, uint64_t character);
int aegis_physics_remove(AegisPhysicsWorld *world, uint64_t body);
int aegis_physics_impulse(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector impulse);
int aegis_physics_impulse_at(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector impulse, AegisPhysicsVector point);
int aegis_physics_point_velocity(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector point, AegisPhysicsVector *out);
int aegis_physics_transform(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsTransform *out);
uint32_t aegis_physics_reserved_workers(AegisPhysicsWorld *world);
uint32_t aegis_physics_configure_workers(AegisPhysicsWorld *world, uint32_t requested);
uint32_t aegis_physics_step_adaptive(AegisPhysicsWorld *world, float seconds,
    uint32_t worker_limit, uint32_t threshold, uint32_t *workers_used);
uint32_t aegis_physics_step(AegisPhysicsWorld *world, float seconds);
int aegis_physics_cast_ray(AegisPhysicsWorld *world, AegisPhysicsVector start,
                           AegisPhysicsVector displacement, uint32_t mask, AegisPhysicsHit *out);
#ifdef __cplusplus
}
#endif
#endif
