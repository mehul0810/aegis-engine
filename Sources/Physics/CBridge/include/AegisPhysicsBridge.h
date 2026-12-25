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
#define AEGIS_PHYSICS_MAX_COMPOUND_PARTS 16
#define AEGIS_PHYSICS_MAX_CHARACTER_HITS 128
#define AEGIS_PHYSICS_MAX_CHARACTERS 16
enum {
    AEGIS_PHYSICS_TEMP_ALLOCATOR_CAPACITY_BYTES = 16 * 1024 * 1024,
    AEGIS_PHYSICS_WORLD_CREATE_OK = 0,
    AEGIS_PHYSICS_WORLD_CREATE_CAPACITY_REACHED = 1,
    AEGIS_PHYSICS_WORLD_CREATE_FAILED = 2
};
typedef struct { AegisPhysicsVector position; AegisPhysicsQuaternion rotation; } AegisPhysicsTransform;
int aegis_physics_seat_path_clear(AegisPhysicsWorld *world, uint64_t chassis,
    AegisPhysicsVector outside, AegisPhysicsVector inside, float radius, float halfHeight);
int aegis_physics_capsule_clear(AegisPhysicsWorld *world, AegisPhysicsVector feet,
                                float radius, float halfHeight);
typedef struct {
    uint64_t a, b, step;
    uint32_t subA, subB, phase;
    AegisPhysicsVector point, normal;
    float closingSpeed, penetration;
    int sensor;
} AegisContact;
int aegis_physics_start_contacts(AegisPhysicsWorld *world, uint32_t capacity);
uint32_t aegis_physics_drain_contacts(AegisPhysicsWorld *world, AegisContact *events,
                                      uint32_t capacity, uint32_t *discarded);
uint32_t aegis_physics_max_active_worlds(void);
/* Operations are serialized per world. Raw C callers must ensure destruction
   does not race any other bridge call on the same pointer. */
AegisPhysicsWorld *aegis_physics_create(uint32_t max_bodies, AegisPhysicsVector gravity,
                                        int32_t *out_result);
int aegis_physics_fund_reserve(AegisPhysicsWorld *world);
void aegis_physics_scratch_limit(AegisPhysicsWorld *world, uint32_t bytes);
uint32_t aegis_physics_reserve_peak(AegisPhysicsWorld *world);
uint32_t aegis_physics_scratch_peak(AegisPhysicsWorld *world);
uint32_t aegis_physics_rigid_step_scratch_bound(void);
uint32_t aegis_physics_character_move_scratch_bound(void);
void aegis_physics_destroy(AegisPhysicsWorld *world);
/* Supply every live body exactly once. On success new_ids follows old_ids order.
   The ID buffers may overlap. Failure leaves new_ids unchanged.
   If supplied, out_result must be separate from both buffers. */
AegisPhysicsWorld *aegis_physics_clone(AegisPhysicsWorld *world,
                                       const uint64_t *old_ids, uint64_t *new_ids, uint32_t count,
                                       int32_t *out_result);
typedef struct { uint64_t body; float fraction; AegisPhysicsVector normal; } AegisPhysicsHit;
typedef struct { uint64_t body; float depth; AegisPhysicsVector normal; } AegisPhysicsOverlap;
int aegis_physics_overlap_dynamic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsOverlap *out);
int aegis_physics_cast_dynamic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector displacement, AegisPhysicsHit *out);
int aegis_physics_move_kinematic(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector target, float seconds);
/* Zero token on refusal. Optional out_capacity distinguishes a thrown
   allocation failure or unavailable body slot from malformed geometry. */
uint64_t aegis_physics_try_add_geometry(AegisPhysicsWorld *world, AegisPhysicsVector p,
    AegisPhysicsQuaternion orientation, const AegisPhysicsVector *points, uint32_t count,
    const uint32_t *indices, uint32_t index_count, int dynamic, float mass,
    float friction, float restitution, int32_t *out_capacity);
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
int aegis_physics_valid_motion(AegisPhysicsVector position, AegisPhysicsQuaternion rotation,
    AegisPhysicsVector linear, AegisPhysicsVector angular);
uint64_t aegis_physics_add_moving_box(AegisPhysicsWorld *world, AegisPhysicsVector position,
    AegisPhysicsVector half_extent, AegisPhysicsQuaternion rotation, float mass, float friction,
    float restitution, AegisPhysicsVector linear, AegisPhysicsVector angular);
int aegis_physics_velocities(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector *linear,
    AegisPhysicsVector *angular);
uint64_t aegis_physics_add_sphere(AegisPhysicsWorld *world, AegisPhysicsVector position, float radius,
                                  int dynamic, float mass, float friction, float restitution);
enum { AEGIS_PART_BOX = 0, AEGIS_PART_SPHERE = 1 };
typedef struct {
    int32_t kind;
    AegisPhysicsVector offset, half_extent;
    AegisPhysicsQuaternion rotation;
    float radius;
} AegisCompoundPart;
/* Local, non-nested children. The caller retains the array for this call only. */
uint64_t aegis_physics_add_compound(AegisPhysicsWorld *world, AegisPhysicsVector position,
    AegisPhysicsQuaternion rotation, const AegisCompoundPart *parts, uint32_t count,
    int motion, float mass, float friction, float restitution);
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
enum {
    AEGIS_CHARACTER_MOVE_INVALID = 0,
    AEGIS_CHARACTER_MOVE_OK = 1,
    AEGIS_CHARACTER_MOVE_CONTACT_LIMIT = 2,
    AEGIS_CHARACTER_MOVE_WORLD_FAILED = 3,
    AEGIS_CHARACTER_MOVE_VELOCITY_LIMIT = 4
};
/* CONTACT_LIMIT precedes movement. WORLD_FAILED requires rebuilding the world. */
int aegis_physics_try_move_character(AegisPhysicsWorld *world, uint64_t character,
                                     AegisPhysicsVector horizontal_velocity, float heading_radians,
                                     float jump_speed, float seconds);
typedef struct {
    uint64_t character;
    AegisPhysicsVector horizontal_velocity;
    float heading_radians, jump_speed;
} AegisCharacterMove;
/* Moves only. All starting queries precede movement. Never retry WORLD_FAILED. */
int aegis_physics_try_move_characters(AegisPhysicsWorld *world, const AegisCharacterMove *moves,
                                      uint32_t count, float seconds);
/* Public controller creation keys survive native capsule replacement. */
int aegis_physics_try_move_characters_with_order(AegisPhysicsWorld *world, const AegisCharacterMove *moves,
    const uint64_t *creation_keys, uint32_t count, float seconds);
int aegis_physics_character_state(AegisPhysicsWorld *world, uint64_t character,
                                  AegisPhysicsCharacterState *out);
int aegis_physics_character_floor_snap(AegisPhysicsWorld *world, uint64_t character, float distance);
int aegis_physics_remove_character(AegisPhysicsWorld *world, uint64_t character);
int aegis_physics_remove(AegisPhysicsWorld *world, uint64_t body);
int aegis_physics_impulse(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector impulse);
int aegis_physics_impulse_at(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector impulse, AegisPhysicsVector point);
#define AEGIS_PHYSICS_MAX_VEHICLE_BATCH 32
typedef struct { uint64_t body; uint32_t count; } AegisPhysicsImpulseGroup;
/* Groups select consecutive slices of the parallel impulse and point arrays. */
int aegis_physics_impulse_groups(AegisPhysicsWorld *world, const AegisPhysicsImpulseGroup *groups,
    uint32_t group_count, const AegisPhysicsVector *impulses, const AegisPhysicsVector *points, uint32_t count);
int aegis_physics_impulses_at(AegisPhysicsWorld *world, uint64_t body,
    const AegisPhysicsVector *impulses, const AegisPhysicsVector *points, uint32_t count);
int aegis_physics_point_velocity(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsVector point, AegisPhysicsVector *out);
int aegis_physics_transform(AegisPhysicsWorld *world, uint64_t body, AegisPhysicsTransform *out);
uint32_t aegis_physics_reserved_workers(AegisPhysicsWorld *world);
uint32_t aegis_physics_configure_workers(AegisPhysicsWorld *world, uint32_t requested);
uint32_t aegis_physics_step_adaptive(AegisPhysicsWorld *world, float seconds,
    uint32_t worker_limit, uint32_t threshold, uint32_t *workers_used);
uint32_t aegis_physics_step_measured(AegisPhysicsWorld *world, float seconds,
    uint32_t worker_limit, uint32_t threshold, uint32_t *workers_used);
uint32_t aegis_physics_step(AegisPhysicsWorld *world, float seconds);
int aegis_physics_cast_ray(AegisPhysicsWorld *world, AegisPhysicsVector start,
                           AegisPhysicsVector displacement, uint32_t mask, AegisPhysicsHit *out);
int aegis_physics_cast_ray_excluding(AegisPhysicsWorld *world, AegisPhysicsVector start,
                           AegisPhysicsVector displacement, uint32_t mask, uint64_t excluded, AegisPhysicsHit *out);
uint64_t aegis_physics_add_joint(AegisPhysicsWorld *, uint64_t, uint64_t, AegisPhysicsVector,
                                 AegisPhysicsVector, AegisPhysicsVector, float, float, float);
// Optional capacity flag is cleared on entry. Provide separate writable storage.
uint64_t aegis_physics_try_add_joint(AegisPhysicsWorld *, uint64_t, uint64_t, AegisPhysicsVector,
                                     AegisPhysicsVector, AegisPhysicsVector, float, float, float, int32_t *out_capacity);
int aegis_physics_remove_joint(AegisPhysicsWorld *, uint64_t);
uint32_t aegis_physics_make_chain(AegisPhysicsWorld *, const uint64_t *, uint32_t);
// Optional separate status output: 1 capacity refusal, -1 failed world, 0 otherwise.
uint32_t aegis_physics_try_make_chain(AegisPhysicsWorld *, const uint64_t *, uint32_t, int32_t *out_status);
// Returns 1 on success, 0 on refusal and -1 on terminal cache failure.
int aegis_physics_try_release_chain(AegisPhysicsWorld *, uint32_t);
int aegis_physics_release_chain(AegisPhysicsWorld *, uint32_t);
#ifdef __cplusplus
}
#endif
#endif
