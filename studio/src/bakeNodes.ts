// Bake placement nodes (engine: src/core/bake_scene.odin, L2). Created from the
// Edit menu / palette with the props the bake tool reads; SceneView draws the
// "bounds" box. Bake them with the engine's tools/bake (a game's `make bake`).
import type { Prop } from "./protocol";

export interface BakeNodePreset {
  id: string;
  label: string;
  name: string;
  props: Prop[];
}

export const BAKE_NODE_PRESETS: BakeNodePreset[] = [
  {
    id: "node.create_bake_volume",
    label: "Create bake volume (sky visibility + bounce light)",
    name: "Bake volume",
    props: [
      { key: "kind", type: "string", value: "bake_volume" },
      { key: "bounds", type: "vec3", value: [4, 3, 4] },
      { key: "voxel", type: "float", value: 0.5 },
    ],
  },
  {
    id: "node.create_reflection_probe",
    label: "Create reflection probe",
    name: "Reflection probe",
    props: [
      { key: "kind", type: "string", value: "reflection_probe" },
      { key: "bounds", type: "vec3", value: [4, 2.5, 4] },
      { key: "size", type: "int", value: 64 },
    ],
  },
  {
    id: "node.create_bake_lighting",
    label: "Create bake lighting (sun and sky of a look)",
    name: "Bake lighting",
    props: [
      { key: "kind", type: "string", value: "bake_lighting" },
      { key: "look", type: "string", value: "neutral_day" },
      { key: "ground_y", type: "float", value: 0 },
    ],
  },
  {
    id: "node.create_bake_light",
    label: "Create bake light",
    name: "Bake light",
    props: [
      { key: "kind", type: "string", value: "bake_light" },
      { key: "color", type: "vec3", value: [1, 0.75, 0.5] },
      { key: "radius", type: "float", value: 4 },
    ],
  },
];
