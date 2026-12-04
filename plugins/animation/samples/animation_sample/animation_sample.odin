package animation_sample

// Sample helper script for the Animation component (AnimationDemo).
// Drives named states ("Idle", "Locomotion", "Jump", "Death") and Blend1D speed
// parameters on a sibling `Animation` component using existing Control Rig /
// sample character assets (e.g. UAL1_Standard, UAL2_Standard, Mannequin_F).
//
// The sequencer and TimelineAnimator samples live in the sibling `timeline_sample`
// package.

// Load-bearing: prebuild discovers packages by scanned DECLARATIONS — a file
// with only a package clause is invisible to it.
ANIMATION_SAMPLE :: true
