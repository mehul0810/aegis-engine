"""Semantic checks shared by the clean-room consumer and generated packages."""


def crossing_tick(distance):
    # Both routes accelerate from rest at 6 m/s² before reaching the speed cap.
    return next(n for n in range(1, 160) if n * (n + 1) > distance * 1200)


def validate_driving_route(report: dict, goal=-20) -> None:
    # At 60 Hz, 45 steps at 3.3 m/s leave the walker at z=4.525.
    # After 12 interaction steps, drive n advances n(n+1)/1200 metres
    # until speed caps. Step 151 first exceeds 19 m. The car then stops
    # at the footprint edge inset by its 2.35 m radius.
    if (type(report) is not dict or type(report.get("schemaVersion")) is not int
            or report["schemaVersion"] != 1 or report.get("status") != "completed"
            or type(report.get("steps")) is not int or report["steps"] != 417
            or report.get("driving") is not True or report.get("goalReached") is not True
            or report.get("goalZMeters") != goal or type(report.get("arrivalStep")) is not int
            or report["arrivalStep"] != 45 + 12 + crossing_tick(-goal - 1)):
        raise ValueError("inconsistent driving objective")
    for key, z in (("finalPlayerPosition", 4.525), ("finalVehiclePosition", -23.65)):
        point = report.get(key)
        if (type(point) is not list or len(point) != 2
                or any(type(value) not in (int, float) for value in point)
                or not -0.001 <= point[0] <= 0.001 or not z - 0.001 <= point[1] <= z + 0.001):
            raise ValueError("invalid final route position")


def unique_fields(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate report field")
    return result
