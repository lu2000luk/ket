// The icon sets icon-sets.ts serves (owner item 3n).
declare module "virtual:lucide-icons" {
  const set: { nodes: Record<string, unknown>; aliases: Record<string, string> };
  export default set;
}
declare module "virtual:emoji/*" {
  const svgs: Record<string, string>;
  export default svgs;
}
