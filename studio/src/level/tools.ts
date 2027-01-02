// The Level tab's tools. This list is the one place a tool is added: the panel's
// buttons, the shortcuts, the command palette and the scene view's behaviour all
// come from it. Tools that only run a command (a project plugin's) need no entry
// here: the panel lists them under "More tools".
import type { Brush } from "../protocol.ts";

export type Shape = "box" | "wall" | "floor" | "ramp" | "stairs";

export interface LevelTool {
  id: string;
  label: string;
  key: string; // shortcut while the Level tab is open
  group: "Blocking" | "Sculpting";
  hint: string;
  /** What a left drag in the scene view does. */
  drag: { do: "edit" } | { do: "draw"; shape: Shape } | { do: "sculpt"; brush: Brush };
}

export const LEVEL_TOOLS: LevelTool[] = [
  { id: "select", label: "Select", key: "V", group: "Blocking", drag: { do: "edit" }, hint: "Click selects (Shift adds). Drag the selection to move it, Shift+drag to lift it, drag a square handle to resize." },
  { id: "box", label: "Box", key: "B", group: "Blocking", drag: { do: "draw", shape: "box" }, hint: "Drag out the footprint. A click places a 2 m box." },
  { id: "wall", label: "Wall", key: "W", group: "Blocking", drag: { do: "draw", shape: "wall" }, hint: "Drag from end to end. Hold Shift for any angle." },
  { id: "floor", label: "Floor", key: "F", group: "Blocking", drag: { do: "draw", shape: "floor" }, hint: "Drag out the area. Its top is at the base height." },
  { id: "ramp", label: "Ramp", key: "R", group: "Blocking", drag: { do: "draw", shape: "ramp" }, hint: "Drag from the low end to the high end." },
  { id: "stairs", label: "Stairs", key: "T", group: "Blocking", drag: { do: "draw", shape: "stairs" }, hint: "Drag from the bottom step to the top step." },
  { id: "raise", label: "Raise", key: "1", group: "Sculpting", drag: { do: "sculpt", brush: "raise" }, hint: "Paint to raise the ground. One stroke raises it by the strength." },
  { id: "lower", label: "Lower", key: "2", group: "Sculpting", drag: { do: "sculpt", brush: "lower" }, hint: "Paint to lower the ground. One stroke lowers it by the strength." },
  { id: "smooth", label: "Smooth", key: "3", group: "Sculpting", drag: { do: "sculpt", brush: "smooth" }, hint: "Paint to soften bumps and edges." },
  { id: "flatten", label: "Flatten", key: "4", group: "Sculpting", drag: { do: "sculpt", brush: "flatten" }, hint: "Paint to level the ground to the height where the stroke began." },
];

export interface LevelState {
  tool: string;
  snap: boolean;
  grid: number; // metres
  base: number; // height new pieces stand on, metres
  height: Record<Shape, number>; // of new pieces (a floor's and a wall's other sizes: thickness)
  thickness: number; // walls
  radius: number; // brush, metres
  rise: number; // raise and lower: metres a stroke
  blend: number; // smooth and flatten: 0..1
}

export const LEVEL_START: LevelState = {
  tool: "select",
  snap: true,
  grid: 0.5,
  base: 0,
  height: { box: 2, wall: 3, floor: 0.5, ramp: 2, stairs: 2 },
  thickness: 0.5,
  radius: 6,
  rise: 2,
  blend: 0.5,
};

export const levelTool = (s: LevelState): LevelTool => LEVEL_TOOLS.find((t) => t.id === s.tool) ?? LEVEL_TOOLS[0];
