extends RefCounted

# One home for the physics-space plumbing that contact_probe.gd, space_query.gd and space_scan.gd
# each used to carry a copy of: reaching the space state, turning request arrays into vectors,
# naming a collider, resolving a request's direction and exclude list.
#
# Static, like everything here: no capability keeps an instance and no state can go stale between
# frames. The conventions live once so the three capabilities cannot drift apart (a ray that
# looks elsewhere than a scan would make "blocked" mean two different things).

# --- Public Functions ---

static func space_3d(p_context) -> PhysicsDirectSpaceState3D:
	var world: World3D = p_context.viewport().find_world_3d()
	return world.direct_space_state if world != null else null


static func space_2d(p_context) -> PhysicsDirectSpaceState2D:
	var world: World2D = p_context.viewport().find_world_2d()
	return world.direct_space_state if world != null else null


# The body a query starts inside must not block it: the origin node is excluded by default, and
# the request's extra "exclude" node paths are resolved from the tree root.
static func exclude(p_context, p_node: Variant, p_request: Dictionary) -> Array[RID]:
	var out: Array[RID] = []
	if p_node is CollisionObject3D:
		out.append((p_node as CollisionObject3D).get_rid())
	elif p_node is CollisionObject2D:
		out.append((p_node as CollisionObject2D).get_rid())
	for raw: Variant in p_request.get("exclude", []):
		var excluded: Node = p_context.tree().root.get_node_or_null(str(raw))
		if excluded is CollisionObject3D:
			out.append((excluded as CollisionObject3D).get_rid())
		elif excluded is CollisionObject2D:
			out.append((excluded as CollisionObject2D).get_rid())
	return out


# A missing direction means "where the origin node is looking": -Z in 3D, +X in 2D — the same
# convention every query kind uses, so a query does not change meaning with its kind. A point-only
# origin has no facing: ask for a downward probe explicitly with "direction": [0,-1,0].
static func direction_3d(p_node: Variant, p_request: Dictionary) -> Vector3:
	if p_request.has("direction"):
		var named: Vector3 = vec3(p_request.direction)
		if not named.is_zero_approx():
			return named
	if p_node is Node3D:
		return -(p_node as Node3D).global_transform.basis.z
	return Vector3(0.0, 0.0, -1.0)


static func direction_2d(p_node: Variant, p_request: Dictionary) -> Vector2:
	if p_request.has("direction"):
		var named: Vector2 = vec2(p_request.direction)
		if not named.is_zero_approx():
			return named
	if p_node is Node2D:
		return (p_node as Node2D).global_transform.x
	return Vector2(1.0, 0.0)


# A 3-number (2-number) JSON array as a vector; anything shorter reads as zero, the same way a
# missing one does.
static func vec3(p_value: Variant) -> Vector3:
	if typeof(p_value) == TYPE_ARRAY and (p_value as Array).size() >= 3:
		var arr: Array = p_value
		return Vector3(float(arr[0]), float(arr[1]), float(arr[2]))
	return Vector3.ZERO


static func vec2(p_value: Variant) -> Vector2:
	if typeof(p_value) == TYPE_ARRAY and (p_value as Array).size() >= 2:
		var arr: Array = p_value
		return Vector2(float(arr[0]), float(arr[1]))
	return Vector2.ZERO


# A collider as a report names it: the node path, or the object's class and instance id for a
# collider that is not a node.
static func path_of(p_object: Object) -> String:
	if p_object == null:
		return "<null>"
	if p_object is Node:
		return str((p_object as Node).get_path())
	return "%s#%d" % [p_object.get_class(), p_object.get_instance_id()]
