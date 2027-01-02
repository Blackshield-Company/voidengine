package voidengine

// ============================================================================
// humanoid3d: neutral names for the on-foot humanoid controller in king3d.odin
// (named after the first rig it drove). It blends idle / walk / run by speed
// with stride-matched playback, strafes (a 2D blend space over local velocity
// with the rig's back / left / right clips while the body keeps a facing),
// turns in place, jumps, emits footstep events, plants feet with ground IK and
// seats a rider; R3D_Humanoid_Rig maps it onto any skeleton's bone and clip
// names.
//
//   rig := ve.R3D_HUMANOID_RIG_MIXAMO
//   rig.idle, rig.walk, rig.run = "Idle", "Walking", "Running"
//   ok := ve.r3d_humanoid3d_init(&hero, &model, &kcc, 0.01, rig)
//   ve.r3d_humanoid3d_set_strafe(&hero, locked_on, to_foe_xz) // optional
//   ve.r3d_humanoid3d_update(&hero, &model, &kcc, dt, yaw_rate)
//   ve.r3d_humanoid3d_evaluate(&hero, &pose, &model)
// ============================================================================

// Bone names (left, right) and clip names of a humanoid rig. An empty bone
// name means the rig has no such bone.
R3D_Humanoid_Rig :: struct {
    root, pelvis, spine, head: string,
    upper_leg, lower_leg, foot: [2]string,
    upper_arm, lower_arm:       [2]string,
    idle, walk, run:            string, // animation clip names
    back, left, right:          string, // optional strafe clips (in place): r3d_humanoid3d_set_strafe
}

// The engine's reference rig (the King model: Root, Hips, UpperLeg.L, ...).
R3D_HUMANOID_RIG_DEFAULT :: R3D_Humanoid_Rig{
    root = "Root", pelvis = "Hips", spine = "Spine", head = "Head",
    upper_leg = {"UpperLeg.L", "UpperLeg.R"}, lower_leg = {"LowerLeg.L", "LowerLeg.R"}, foot = {"Foot.L", "Foot.R"},
    upper_arm = {"UpperArm.L", "UpperArm.R"}, lower_arm = {"LowerArm.L", "LowerArm.R"},
    idle = "Idle", walk = "Walk", run = "Run",
    back = "Run_Back", left = "Run_Left", right = "Run_Right",
}

// Mixamo's skeleton naming (no separate root bone; rename the clips to yours).
R3D_HUMANOID_RIG_MIXAMO :: R3D_Humanoid_Rig{
    pelvis = "mixamorig:Hips", spine = "mixamorig:Spine", head = "mixamorig:Head",
    upper_leg = {"mixamorig:LeftUpLeg", "mixamorig:RightUpLeg"}, lower_leg = {"mixamorig:LeftLeg", "mixamorig:RightLeg"},
    foot = {"mixamorig:LeftFoot", "mixamorig:RightFoot"},
    upper_arm = {"mixamorig:LeftArm", "mixamorig:RightArm"}, lower_arm = {"mixamorig:LeftForeArm", "mixamorig:RightForeArm"},
    idle = "Idle", walk = "Walk", run = "Run",
    back = "Run_Back", left = "Run_Left", right = "Run_Right", // rename to your clips, as above
}

R3D_Humanoid3d                :: R3D_King3d
R3D_Humanoid3d_State          :: R3D_King3d_State
R3D_Humanoid3d_Jump_Phase     :: R3D_King3d_Jump_Phase
R3D_Humanoid3d_Event_Kind     :: R3D_King3d_Event_Kind
R3D_Humanoid3d_Event          :: R3D_King3d_Event
R3D_Humanoid3d_Bones          :: R3D_King3d_Bones
R3D_Humanoid3d_Config         :: R3D_King3d_Config
R3D_Humanoid3d_Ground_Options :: R3D_King3d_Ground_Options
R3D_Humanoid3d_Ground_Result  :: R3D_King3d_Ground_Result
R3D_Humanoid3d_Leg_Metrics    :: R3D_King3d_Leg_Metrics

r3d_humanoid3d_init              :: r3d_king3d_init
r3d_humanoid3d_destroy           :: r3d_king3d_destroy
r3d_humanoid3d_default_config    :: r3d_king3d_default_config
r3d_humanoid3d_ground_options    :: r3d_king3d_ground_options
r3d_humanoid3d_classify          :: r3d_king3d_classify
r3d_humanoid3d_events_clear      :: r3d_king3d_events_clear
r3d_humanoid3d_set_mounted       :: r3d_king3d_set_mounted
r3d_humanoid3d_update            :: r3d_king3d_update
r3d_humanoid3d_evaluate          :: r3d_king3d_evaluate
r3d_humanoid3d_ground_ik         :: r3d_king3d_ground_ik
r3d_humanoid3d_release_feet      :: r3d_king3d_release_feet
r3d_humanoid3d_leg_metrics       :: r3d_king3d_leg_metrics
r3d_humanoid3d_clip_ground_speed :: r3d_king3d_clip_ground_speed
r3d_humanoid3d_clip_ground_velocity :: r3d_king3d_clip_ground_velocity
r3d_humanoid3d_clip_ground_speed_median :: r3d_king3d_clip_ground_speed_median
r3d_humanoid3d_use_median_strides :: r3d_king3d_use_median_strides
r3d_humanoid3d_set_strafe        :: r3d_king3d_set_strafe
