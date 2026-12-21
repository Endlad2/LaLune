// SPDX-License-Identifier: Apache-2.0
import 'dart:ffi' show Abi;

// 32-bit Android builds have a smaller address space and often run on
// older GPUs. Choose the animation budget once per process.
final compactEffects = Abi.current() == Abi.androidArm;
