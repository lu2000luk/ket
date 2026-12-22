// esbuild's `binary` loader (build.ts): a font file as bytes in the bundle
declare module "*.ttf" {
  const data: Uint8Array;
  export default data;
}
