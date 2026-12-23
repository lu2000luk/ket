// The drawing area's geometry (22 §14.3), without the page: points in units of a 600 wide area, so a signature is the
// same on every screen, and drawn through the middle of every two points like `ink` of runtime/render/src/stamp.ts.

export type Point = [number, number];
export const SIZE = [600, 190] as const;
/** most points one stroke keeps; the server takes 8000 in all */
const MAX = 400;

const r1 = (n: number) => Math.round(n * 10) / 10;

/** The stored form of a stroke: points closer than a unit say nothing, and a very long one is thinned out. */
export function toStroke(points: Point[]): Point[] {
  const out: Point[] = [];
  for (const [i, [x, y]] of points.entries()) {
    const p: Point = [r1(Math.min(SIZE[0], Math.max(0, x))), r1(Math.min(SIZE[1], Math.max(0, y)))];
    const last = out.at(-1);
    if (
      !last ||
      Math.hypot(p[0] - last[0], p[1] - last[1]) >= 1 ||
      (i === points.length - 1 && i > 0)
    )
      out.push(p);
  }
  const step = Math.ceil(out.length / MAX);
  return step > 1 ? out.filter((_, i) => i % step === 0 || i === out.length - 1) : out;
}

export function length(points: Point[]): number {
  let sum = 0;
  for (let i = 1; i < points.length; i++)
    sum += Math.hypot(points[i][0] - points[i - 1][0], points[i][1] - points[i - 1][1]);
  return sum;
}

/** The strokes as one SVG path. */
export function path(strokes: Point[][]): string {
  return strokes
    .filter((s) => s.length)
    .map((s) => {
      let d = `M${s[0]}`;
      for (let i = 1; i < s.length - 1; i++) {
        const to = [r1((s[i][0] + s[i + 1][0]) / 2), r1((s[i][1] + s[i + 1][1]) / 2)];
        d += `Q${s[i]} ${to}`;
      }
      return `${d}L${s.at(-1)}`;
    })
    .join("");
}
